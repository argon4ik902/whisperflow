use std::path::PathBuf;
use std::time::Instant;

use tokio::io::{self, AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::mpsc;
use tokio::task::JoinHandle;

use whisper_worker::asr::{model_subdir, AsrEngine};
use whisper_worker::audio::{
    has_speech, split_long_utterance, AudioMeter, AudioRecorder, TARGET_SAMPLE_RATE,
};
use whisper_worker::downloader::download_model_bundle;
use whisper_worker::llm::{is_meaningful_transcript, polish, DEFAULT_LLM_TIMEOUT};
use whisper_worker::local_llm::{download_local_llm_file, LocalLlmEngine};
use whisper_worker::protocol::{Event, LlmProvider, Request, WorkerState};

const MAX_CHUNK_SECS: f32 = 25.0;

fn resolve_models_dir() -> PathBuf {
    if let Ok(dir) = std::env::var("WHISPERFLOW_MODELS_DIR") {
        if !dir.trim().is_empty() {
            return PathBuf::from(dir);
        }
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".to_string());
    PathBuf::from(home)
        .join("Library")
        .join("Application Support")
        .join("WhisperFlow")
        .join("models")
}

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_writer(std::io::stderr)
        .with_ansi(false)
        .init();

    let (event_tx, mut event_rx) = mpsc::unbounded_channel::<Event>();

    let writer_handle = tokio::spawn(async move {
        let mut stdout = io::stdout();
        while let Some(event) = event_rx.recv().await {
            match serde_json::to_string(&event) {
                Ok(mut line) => {
                    line.push('\n');
                    if let Err(err) = stdout.write_all(line.as_bytes()).await {
                        tracing::error!(error = %err, "failed to write event to stdout");
                        break;
                    }
                    if let Err(err) = stdout.flush().await {
                        tracing::error!(error = %err, "failed to flush stdout");
                        break;
                    }
                }
                Err(err) => {
                    tracing::error!(error = %err, "failed to serialize event");
                }
            }
        }
    });

    let emit = |event: Event| {
        let _ = event_tx.send(event);
    };

    let models_dir = resolve_models_dir();
    let llm_models_dir = models_dir.join("llm");
    let http_client = reqwest::Client::new();
    let mut engine: Option<AsrEngine> = None;
    let mut local_llm_engine: Option<LocalLlmEngine> = None;
    let mut recorder: Option<AudioRecorder> = None;
    let mut level_forwarder: Option<JoinHandle<()>> = None;
    let mut download_task: Option<JoinHandle<()>> = None;
    let mut local_llm_download_task: Option<JoinHandle<()>> = None;

    emit(Event::Ready);

    let stdin = io::stdin();
    let mut lines = BufReader::new(stdin).lines();

    while let Ok(Some(line)) = lines.next_line().await {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }

        let request: Request = match serde_json::from_str(trimmed) {
            Ok(req) => req,
            Err(err) => {
                emit(Event::Error {
                    message: format!("invalid request JSON: {err}"),
                });
                continue;
            }
        };

        match request {
            Request::Ping => {
                emit(Event::Pong);
            }
            Request::LoadModel { model } => {
                // Drop previous engine first to minimize peak RAM during hot-swap.
                drop(engine.take());

                let dir = models_dir.clone();
                let started = Instant::now();
                match tokio::task::spawn_blocking(move || AsrEngine::load(&dir, model)).await {
                    Ok(Ok(loaded)) => {
                        let load_ms = started.elapsed().as_millis() as u64;
                        engine = Some(loaded);
                        emit(Event::ModelLoaded { model, load_ms });
                    }
                    Ok(Err(err)) => {
                        emit(Event::Error {
                            message: format!("failed to load model: {err}"),
                        });
                    }
                    Err(err) => {
                        emit(Event::Error {
                            message: format!("model loader task panicked: {err}"),
                        });
                    }
                }
            }
            Request::DownloadModel {
                model,
                manifest_url,
            } => {
                if download_task.as_ref().is_some_and(|h| !h.is_finished()) {
                    emit(Event::Error {
                        message: "a model download is already in progress".to_string(),
                    });
                    continue;
                }

                let dest_dir = models_dir.join(model_subdir(model));
                let client = http_client.clone();
                let tx = event_tx.clone();
                download_task = Some(tokio::spawn(async move {
                    let progress_tx = tx.clone();
                    let result = download_model_bundle(
                        &client,
                        model,
                        &manifest_url,
                        &dest_dir,
                        move |downloaded_bytes, total_bytes| {
                            let _ = progress_tx.send(Event::DownloadProgress {
                                model,
                                downloaded_bytes,
                                total_bytes,
                            });
                        },
                    )
                    .await;

                    if let Err(err) = result {
                        let _ = tx.send(Event::Error {
                            message: format!("failed to download model: {err}"),
                        });
                    }
                }));
            }
            Request::DownloadLocalLlm { url, filename } => {
                if local_llm_download_task
                    .as_ref()
                    .is_some_and(|h| !h.is_finished())
                {
                    emit(Event::Error {
                        message: "a local LLM download is already in progress".to_string(),
                    });
                    continue;
                }

                let Some(safe_name) = PathBuf::from(&filename)
                    .file_name()
                    .map(|n| n.to_string_lossy().to_string())
                else {
                    emit(Event::Error {
                        message: "invalid local LLM filename".to_string(),
                    });
                    continue;
                };

                let dest_path = llm_models_dir.join(&safe_name);
                let client = http_client.clone();
                let tx = event_tx.clone();
                local_llm_download_task = Some(tokio::spawn(async move {
                    let progress_tx = tx.clone();
                    let result = download_local_llm_file(
                        &client,
                        &url,
                        &dest_path,
                        move |downloaded_bytes, total_bytes| {
                            let _ = progress_tx.send(Event::LocalLlmDownloadProgress {
                                downloaded_bytes,
                                total_bytes,
                            });
                        },
                    )
                    .await;

                    match result {
                        Ok(()) => {
                            let _ = tx.send(Event::LocalLlmReady {
                                filename: safe_name,
                            });
                        }
                        Err(err) => {
                            let _ = tx.send(Event::Error {
                                message: format!("failed to download local LLM: {err}"),
                            });
                        }
                    }
                }));
            }
            Request::DeleteLocalLlm { filename } => {
                drop(local_llm_engine.take());
                if let Some(safe_name) = PathBuf::from(&filename).file_name() {
                    let target = llm_models_dir.join(safe_name);
                    let _ = tokio::fs::remove_file(&target).await;
                    let _ = tokio::fs::remove_file(target.with_extension("gguf.part")).await;
                }
                emit(Event::LocalLlmDeleted);
            }
            Request::UnloadLocalLlm => {
                drop(local_llm_engine.take());
            }
            Request::StartRecording => {
                if let Some(prev) = recorder.take() {
                    prev.cancel();
                }
                if let Some(handle) = level_forwarder.take() {
                    handle.abort();
                }

                let (level_tx, mut level_rx) = mpsc::channel::<AudioMeter>(32);
                match AudioRecorder::start(level_tx) {
                    Ok(rec) => {
                        recorder = Some(rec);
                        let tx = event_tx.clone();
                        level_forwarder = Some(tokio::spawn(async move {
                            while let Some(meter) = level_rx.recv().await {
                                let _ = tx.send(Event::AudioLevel {
                                    rms: meter.rms,
                                    bands: meter.bands.to_vec(),
                                });
                            }
                        }));
                    }
                    Err(err) => {
                        emit(Event::Error {
                            message: format!("failed to start recording: {err}"),
                        });
                    }
                }
            }
            Request::CancelRecording => {
                if let Some(rec) = recorder.take() {
                    rec.cancel();
                }
                if let Some(handle) = level_forwarder.take() {
                    handle.abort();
                }
            }
            Request::StopRecording { llm } => {
                let Some(rec) = recorder.take() else {
                    emit(Event::Error {
                        message: "not currently recording".to_string(),
                    });
                    continue;
                };
                if let Some(handle) = level_forwarder.take() {
                    handle.abort();
                }

                let samples = rec.stop();
                let Some(mut active_engine) = engine.take() else {
                    emit(Event::Error {
                        message: "no ASR model loaded".to_string(),
                    });
                    continue;
                };

                let active_model = active_engine.active_model();

                if !has_speech(&samples, TARGET_SAMPLE_RATE as usize) {
                    engine = Some(active_engine);
                    emit(Event::Result {
                        raw_text: String::new(),
                        final_text: String::new(),
                        model: active_model,
                        asr_ms: 0,
                        llm_ms: None,
                        llm_fallback_reason: None,
                    });
                    continue;
                }

                emit(Event::StateChanged {
                    state: WorkerState::Transcribing,
                });

                let chunks =
                    split_long_utterance(&samples, TARGET_SAMPLE_RATE as usize, MAX_CHUNK_SECS);
                let asr_started = Instant::now();
                let asr_result = tokio::task::spawn_blocking(move || {
                    let mut parts = Vec::with_capacity(chunks.len());
                    for chunk in &chunks {
                        match active_engine.transcribe(chunk) {
                            Ok(text) => {
                                let trimmed = text.trim();
                                if !trimmed.is_empty() {
                                    parts.push(trimmed.to_string());
                                }
                            }
                            Err(err) => return (active_engine, Err(err)),
                        }
                    }
                    (active_engine, Ok(parts.join(" ")))
                })
                .await;

                let raw_text = match asr_result {
                    Ok((returned_engine, Ok(text))) => {
                        engine = Some(returned_engine);
                        text
                    }
                    Ok((returned_engine, Err(err))) => {
                        engine = Some(returned_engine);
                        emit(Event::Error {
                            message: format!("transcription failed: {err}"),
                        });
                        continue;
                    }
                    Err(err) => {
                        emit(Event::Error {
                            message: format!("transcription task panicked: {err}"),
                        });
                        continue;
                    }
                };
                let asr_ms = asr_started.elapsed().as_millis() as u64;

                let raw_text = if is_meaningful_transcript(&raw_text, &llm.glossary) {
                    raw_text
                } else {
                    String::new()
                };

                let (final_text, llm_ms, llm_fallback_reason) = if llm.enabled
                    && !raw_text.trim().is_empty()
                {
                    emit(Event::StateChanged {
                        state: WorkerState::Polishing,
                    });

                    match llm.provider {
                        LlmProvider::Cloud => {
                            let outcome =
                                polish(&http_client, &raw_text, &llm, DEFAULT_LLM_TIMEOUT).await;
                            (outcome.final_text, outcome.llm_ms, outcome.fallback_reason)
                        }
                        LlmProvider::Local => {
                            let filename = llm
                                .local_model_filename
                                .as_deref()
                                .unwrap_or("Qwen3-1.7B-Q4_K_M.gguf");
                            let model_path = PathBuf::from(filename)
                                .file_name()
                                .map(|n| llm_models_dir.join(n))
                                .unwrap_or_else(|| llm_models_dir.join("Qwen3-1.7B-Q4_K_M.gguf"));

                            let needs_load = local_llm_engine
                                .as_ref()
                                .map(|e| e.model_path() != model_path.as_path())
                                .unwrap_or(true);

                            let loaded_engine = if needs_load {
                                drop(local_llm_engine.take());
                                let load_path = model_path.clone();
                                match tokio::task::spawn_blocking(move || {
                                    LocalLlmEngine::load(&load_path)
                                })
                                .await
                                {
                                    Ok(Ok(e)) => Some(e),
                                    Ok(Err(err)) => {
                                        tracing::warn!(error = %err, "local LLM load failed");
                                        None
                                    }
                                    Err(err) => {
                                        tracing::warn!(error = %err, "local LLM load task panicked");
                                        None
                                    }
                                }
                            } else {
                                local_llm_engine.take()
                            };

                            if let Some(active_llm) = loaded_engine {
                                let raw_owned = raw_text.clone();
                                let llm_cfg = llm.clone();
                                match tokio::task::spawn_blocking(move || {
                                    let res = active_llm.polish(&raw_owned, &llm_cfg);
                                    (active_llm, res)
                                })
                                .await
                                {
                                    Ok((returned_llm, Ok(outcome))) => {
                                        local_llm_engine = Some(returned_llm);
                                        (
                                            outcome.final_text,
                                            outcome.llm_ms,
                                            outcome.fallback_reason,
                                        )
                                    }
                                    Ok((returned_llm, Err(err))) => {
                                        local_llm_engine = Some(returned_llm);
                                        (
                                            raw_text.clone(),
                                            None,
                                            Some(format!("local_llm_error: {err}")),
                                        )
                                    }
                                    Err(_) => (
                                        raw_text.clone(),
                                        None,
                                        Some("local_llm_panicked".to_string()),
                                    ),
                                }
                            } else {
                                (
                                    raw_text.clone(),
                                    None,
                                    Some("local_model_not_installed".to_string()),
                                )
                            }
                        }
                    }
                } else {
                    (raw_text.clone(), None, None)
                };

                emit(Event::Result {
                    raw_text,
                    final_text,
                    model: active_model,
                    asr_ms,
                    llm_ms,
                    llm_fallback_reason,
                });
            }
        }
    }

    if let Some(rec) = recorder.take() {
        rec.cancel();
    }
    if let Some(handle) = level_forwarder.take() {
        handle.abort();
    }
    if let Some(handle) = download_task.take() {
        handle.abort();
    }
    drop(event_tx);
    let _ = writer_handle.await;
}
