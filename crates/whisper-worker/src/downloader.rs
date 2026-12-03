use std::collections::BTreeMap;
use std::path::{Component, Path};

use futures_util::StreamExt;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use thiserror::Error;
use tokio::io::AsyncWriteExt;

use crate::protocol::ModelId;

#[derive(Debug, Error)]
pub enum DownloadError {
    #[error("HTTP request failed: {0}")]
    Http(#[from] reqwest::Error),
    #[error("HTTP status {status} for {url}")]
    HttpStatus { status: u16, url: String },
    #[error("invalid manifest JSON: {0}")]
    InvalidManifest(#[from] serde_json::Error),
    #[error("manifest model_id mismatch: expected {expected}, got {actual}")]
    ModelIdMismatch { expected: String, actual: String },
    #[error("invalid manifest URL: {0}")]
    InvalidUrl(String),
    #[error("unsafe file path in manifest: {0}")]
    UnsafePath(String),
    #[error("SHA-256 mismatch for {file}: expected {expected}, got {actual}")]
    ChecksumMismatch {
        file: String,
        expected: String,
        actual: String,
    },
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
}

pub type Result<T> = std::result::Result<T, DownloadError>;

#[derive(Debug, Deserialize)]
struct BundleManifestFiles {
    #[serde(default)]
    model_id: Option<String>,
    files_sha256: BTreeMap<String, String>,
}

fn validate_bundle_filename(name: &str) -> Result<()> {
    let path = Path::new(name);
    let mut components = path.components();
    match (components.next(), components.next()) {
        (Some(Component::Normal(_)), None) if !name.is_empty() && !name.contains('\\') => Ok(()),
        _ => Err(DownloadError::UnsafePath(name.to_string())),
    }
}

async fn sha256_existing_file(path: &Path) -> Result<Option<(String, u64)>> {
    match tokio::fs::File::open(path).await {
        Ok(mut file) => {
            use tokio::io::AsyncReadExt;
            let mut hasher = Sha256::new();
            let mut buf = vec![0u8; 256 * 1024];
            let mut total = 0u64;
            loop {
                let n = file.read(&mut buf).await?;
                if n == 0 {
                    break;
                }
                hasher.update(&buf[..n]);
                total += n as u64;
            }
            Ok(Some((hex::encode(hasher.finalize()), total)))
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(err) => Err(DownloadError::Io(err)),
    }
}

pub async fn download_model_bundle(
    client: &reqwest::Client,
    expected_model: ModelId,
    manifest_url: &str,
    dest_dir: &Path,
    on_progress: impl Fn(u64, Option<u64>),
) -> Result<()> {
    let parsed_manifest_url = reqwest::Url::parse(manifest_url)
        .map_err(|err| DownloadError::InvalidUrl(err.to_string()))?;

    let manifest_resp = client.get(parsed_manifest_url.clone()).send().await?;
    if !manifest_resp.status().is_success() {
        return Err(DownloadError::HttpStatus {
            status: manifest_resp.status().as_u16(),
            url: manifest_url.to_string(),
        });
    }
    let manifest_bytes = manifest_resp.bytes().await?;
    let manifest: BundleManifestFiles = serde_json::from_slice(&manifest_bytes)?;

    let expected_id = expected_model.as_str();
    match manifest.model_id.as_deref() {
        Some(actual) if actual == expected_id => {}
        Some(actual) => {
            return Err(DownloadError::ModelIdMismatch {
                expected: expected_id.to_string(),
                actual: actual.to_string(),
            });
        }
        None => {
            return Err(DownloadError::ModelIdMismatch {
                expected: expected_id.to_string(),
                actual: "<missing>".to_string(),
            });
        }
    }

    for filename in manifest.files_sha256.keys() {
        validate_bundle_filename(filename)?;
    }

    tokio::fs::create_dir_all(dest_dir).await?;

    enum FileState {
        Verified(u64),
        Pending(reqwest::Url),
    }

    let mut plan: Vec<(&String, &String, FileState)> =
        Vec::with_capacity(manifest.files_sha256.len());
    let mut total_bytes_acc = 0u64;
    let mut all_lengths_known = true;

    for (filename, expected_sha) in &manifest.files_sha256 {
        let final_path = dest_dir.join(filename);
        let expected_lower = expected_sha.to_ascii_lowercase();

        if let Some((existing_sha, existing_len)) = sha256_existing_file(&final_path).await? {
            if existing_sha == expected_lower {
                total_bytes_acc += existing_len;
                plan.push((filename, expected_sha, FileState::Verified(existing_len)));
                continue;
            }
        }

        let file_url = parsed_manifest_url
            .join(filename)
            .map_err(|err| DownloadError::InvalidUrl(err.to_string()))?;

        match client.head(file_url.clone()).send().await {
            Ok(resp) if resp.status().is_success() => {
                let header_len = resp
                    .headers()
                    .get(reqwest::header::CONTENT_LENGTH)
                    .and_then(|v| v.to_str().ok())
                    .and_then(|s| s.parse::<u64>().ok());
                if let Some(len) = header_len {
                    total_bytes_acc += len;
                } else {
                    all_lengths_known = false;
                }
            }
            _ => {
                all_lengths_known = false;
            }
        }

        plan.push((filename, expected_sha, FileState::Pending(file_url)));
    }

    let bundle_total_bytes = if all_lengths_known {
        Some(total_bytes_acc)
    } else {
        None
    };

    let emit_intermediate = |downloaded: u64| {
        let reported = match bundle_total_bytes {
            Some(t) if t > 0 => downloaded.min(t.saturating_sub(1)),
            _ => downloaded,
        };
        on_progress(reported, bundle_total_bytes);
    };

    let mut cumulative_downloaded = 0u64;

    for (filename, expected_sha, state) in plan {
        let final_path = dest_dir.join(filename);
        let expected_lower = expected_sha.to_ascii_lowercase();

        let file_url = match state {
            FileState::Verified(existing_len) => {
                cumulative_downloaded += existing_len;
                emit_intermediate(cumulative_downloaded);
                continue;
            }
            FileState::Pending(url) => url,
        };

        let resp = client.get(file_url.clone()).send().await?;
        if !resp.status().is_success() {
            return Err(DownloadError::HttpStatus {
                status: resp.status().as_u16(),
                url: file_url.to_string(),
            });
        }

        let part_path = dest_dir.join(format!("{filename}.part"));
        let download_result = async {
            let mut file = tokio::fs::File::create(&part_path).await?;
            let mut hasher = Sha256::new();
            let mut stream = resp.bytes_stream();
            let mut since_last_progress = 0u64;

            while let Some(chunk) = stream.next().await {
                let chunk = chunk?;
                file.write_all(&chunk).await?;
                hasher.update(&chunk);
                let len = chunk.len() as u64;
                cumulative_downloaded += len;
                since_last_progress += len;
                if since_last_progress >= 256 * 1024 {
                    emit_intermediate(cumulative_downloaded);
                    since_last_progress = 0;
                }
            }

            file.flush().await?;
            drop(file);

            if since_last_progress > 0 {
                emit_intermediate(cumulative_downloaded);
            }

            let actual_sha = hex::encode(hasher.finalize());
            if actual_sha != expected_lower {
                return Err(DownloadError::ChecksumMismatch {
                    file: filename.clone(),
                    expected: expected_lower,
                    actual: actual_sha,
                });
            }

            tokio::fs::rename(&part_path, &final_path).await?;
            Ok(())
        }
        .await;

        if let Err(err) = download_result {
            let _ = tokio::fs::remove_file(&part_path).await;
            return Err(err);
        }
    }

    let manifest_part = dest_dir.join("manifest.json.part");
    let manifest_final = dest_dir.join("manifest.json");
    tokio::fs::write(&manifest_part, &manifest_bytes).await?;
    tokio::fs::rename(&manifest_part, &manifest_final).await?;

    on_progress(cumulative_downloaded, Some(cumulative_downloaded));

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;
    use std::sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    };
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    fn sha256_hex(bytes: &[u8]) -> String {
        let mut hasher = Sha256::new();
        hasher.update(bytes);
        hex::encode(hasher.finalize())
    }

    fn unique_temp_dir(label: &str) -> std::path::PathBuf {
        static COUNTER: AtomicU64 = AtomicU64::new(0);
        let n = COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "whisperflow_dl_test_{}_{}_{}",
            label,
            std::process::id(),
            n
        ));
        let _ = std::fs::remove_dir_all(&dir);
        dir
    }

    async fn spawn_static_server(
        routes: HashMap<String, Vec<u8>>,
    ) -> (String, tokio::task::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let routes = Arc::new(routes);

        let handle = tokio::spawn(async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else {
                    break;
                };
                let routes = Arc::clone(&routes);
                tokio::spawn(async move {
                    let mut buf = [0u8; 4096];
                    let Ok(n) = stream.read(&mut buf).await else {
                        return;
                    };
                    if n == 0 {
                        return;
                    }
                    let req_str = String::from_utf8_lossy(&buf[..n]);
                    let mut parts = req_str
                        .lines()
                        .next()
                        .unwrap_or_default()
                        .split_whitespace();
                    let method = parts.next().unwrap_or("GET");
                    let path = parts.next().unwrap_or("/");

                    if let Some(body) = routes.get(path) {
                        let header = format!(
                            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            body.len()
                        );
                        let _ = stream.write_all(header.as_bytes()).await;
                        if method != "HEAD" {
                            let _ = stream.write_all(body).await;
                        }
                    } else {
                        let header =
                            "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                        let _ = stream.write_all(header.as_bytes()).await;
                    }
                    let _ = stream.flush().await;
                });
            }
        });

        (format!("http://{addr}"), handle)
    }

    #[tokio::test]
    async fn test_download_verifies_sha256_and_rejects_corrupt() {
        let encoder_bytes = b"fake-encoder-onnx-payload-0123456789".to_vec();
        let tokenizer_bytes = b"fake-tokenizer-payload".to_vec();
        let manifest_json = serde_json::json!({
            "model_id": "gigaam-v4",
            "files_sha256": {
                "encoder.onnx": sha256_hex(&encoder_bytes),
                "tokenizer.model": sha256_hex(&tokenizer_bytes)
            }
        })
        .to_string()
        .into_bytes();

        // 1. Valid bundle succeeds and writes verified files + manifest.json
        let mut valid_routes = HashMap::new();
        valid_routes.insert("/bundle/manifest.json".to_string(), manifest_json.clone());
        valid_routes.insert("/bundle/encoder.onnx".to_string(), encoder_bytes.clone());
        valid_routes.insert(
            "/bundle/tokenizer.model".to_string(),
            tokenizer_bytes.clone(),
        );

        let (base_url, server_ok) = spawn_static_server(valid_routes).await;
        let dest_ok = unique_temp_dir("ok");
        let client = reqwest::Client::new();
        let progress_events =
            Arc::new(std::sync::Mutex::new(Vec::<(u64, Option<u64>, bool)>::new()));
        let progress_clone = Arc::clone(&progress_events);
        let manifest_path_for_cb = dest_ok.join("manifest.json");

        download_model_bundle(
            &client,
            ModelId::GigaAmV4,
            &format!("{base_url}/bundle/manifest.json"),
            &dest_ok,
            move |downloaded, total| {
                let manifest_exists = manifest_path_for_cb.is_file();
                progress_clone
                    .lock()
                    .unwrap()
                    .push((downloaded, total, manifest_exists));
            },
        )
        .await
        .expect("valid bundle should download and pass SHA-256");

        assert_eq!(
            std::fs::read(dest_ok.join("encoder.onnx")).unwrap(),
            encoder_bytes
        );
        assert_eq!(
            std::fs::read(dest_ok.join("tokenizer.model")).unwrap(),
            tokenizer_bytes
        );
        assert!(dest_ok.join("manifest.json").is_file());
        let expected_total = (encoder_bytes.len() + tokenizer_bytes.len()) as u64;
        let events = progress_events.lock().unwrap().clone();
        assert!(events.len() >= 2);
        // Every progress event must report the full bundle total, and intermediate events
        // must stay strictly below total so completion only fires after manifest.json exists.
        for &(downloaded, total, _) in &events[..events.len() - 1] {
            assert_eq!(total, Some(expected_total));
            assert!(downloaded < expected_total);
        }
        assert_eq!(events.first().unwrap().0, encoder_bytes.len() as u64);
        assert!(events.first().unwrap().0 < expected_total);
        assert_eq!(
            events.last().copied(),
            Some((expected_total, Some(expected_total), true))
        );
        server_ok.abort();
        let _ = std::fs::remove_dir_all(&dest_ok);

        // 2. Tampered byte fails with ChecksumMismatch and cleans up partial file
        let mut corrupt_encoder = encoder_bytes.clone();
        corrupt_encoder[0] ^= 0xFF;

        let mut bad_routes = HashMap::new();
        bad_routes.insert("/bundle/manifest.json".to_string(), manifest_json);
        bad_routes.insert("/bundle/encoder.onnx".to_string(), corrupt_encoder);
        bad_routes.insert("/bundle/tokenizer.model".to_string(), tokenizer_bytes);

        let (bad_base_url, server_bad) = spawn_static_server(bad_routes).await;
        let dest_bad = unique_temp_dir("corrupt");

        let err = download_model_bundle(
            &client,
            ModelId::GigaAmV4,
            &format!("{bad_base_url}/bundle/manifest.json"),
            &dest_bad,
            |_, _| {},
        )
        .await
        .expect_err("corrupt bundle must fail checksum verification");

        assert!(
            matches!(err, DownloadError::ChecksumMismatch { ref file, .. } if file == "encoder.onnx"),
            "expected ChecksumMismatch for encoder.onnx, got: {err:?}"
        );
        assert!(
            !dest_bad.join("encoder.onnx").exists(),
            "corrupt file must not remain at final path"
        );
        assert!(
            !dest_bad.join("encoder.onnx.part").exists(),
            "partial file must be cleaned up on checksum failure"
        );

        server_bad.abort();
        let _ = std::fs::remove_dir_all(&dest_bad);
    }

    #[tokio::test]
    async fn test_download_rejects_mismatched_or_missing_model_id() {
        let encoder_bytes = b"fake-encoder-payload".to_vec();
        let wrong_manifest = serde_json::json!({
            "model_id": "gigaam-v4",
            "files_sha256": {
                "encoder.onnx": sha256_hex(&encoder_bytes)
            }
        })
        .to_string()
        .into_bytes();

        let missing_id_manifest = serde_json::json!({
            "files_sha256": {
                "encoder.onnx": sha256_hex(&encoder_bytes)
            }
        })
        .to_string()
        .into_bytes();

        let mut routes = HashMap::new();
        routes.insert("/wrong/manifest.json".to_string(), wrong_manifest);
        routes.insert("/missing/manifest.json".to_string(), missing_id_manifest);
        routes.insert("/wrong/encoder.onnx".to_string(), encoder_bytes.clone());
        routes.insert("/missing/encoder.onnx".to_string(), encoder_bytes);

        let (base_url, server) = spawn_static_server(routes).await;
        let client = reqwest::Client::new();

        let dest_wrong = unique_temp_dir("wrong_model_id");
        let err = download_model_bundle(
            &client,
            ModelId::GigaAmMultilingualV2,
            &format!("{base_url}/wrong/manifest.json"),
            &dest_wrong,
            |_, _| {},
        )
        .await
        .expect_err("mismatched model_id must be rejected");
        assert!(
            matches!(
                err,
                DownloadError::ModelIdMismatch { ref expected, ref actual }
                if expected == "gigaam-multilingual-v2" && actual == "gigaam-v4"
            ),
            "unexpected error: {err:?}"
        );
        assert!(
            !dest_wrong.exists(),
            "no files or directory should be written on model_id mismatch"
        );

        let dest_missing = unique_temp_dir("missing_model_id");
        let err = download_model_bundle(
            &client,
            ModelId::GigaAmV4,
            &format!("{base_url}/missing/manifest.json"),
            &dest_missing,
            |_, _| {},
        )
        .await
        .expect_err("missing model_id must be rejected");
        assert!(
            matches!(
                err,
                DownloadError::ModelIdMismatch { ref expected, ref actual }
                if expected == "gigaam-v4" && actual == "<missing>"
            ),
            "unexpected error: {err:?}"
        );
        assert!(
            !dest_missing.exists(),
            "no files or directory should be written on missing model_id"
        );

        server.abort();
    }
}
