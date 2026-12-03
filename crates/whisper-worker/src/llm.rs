use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::protocol::LlmConfig;

pub const DEFAULT_LLM_TIMEOUT: Duration = Duration::from_secs(8);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LlmOutcome {
    pub final_text: String,
    pub llm_ms: Option<u64>,
    pub fallback_reason: Option<String>,
}

#[derive(Serialize)]
struct ChatRequest<'a> {
    model: &'a str,
    temperature: f64,
    messages: [ChatMessage<'a>; 2],
}

#[derive(Serialize)]
struct ChatMessage<'a> {
    role: &'a str,
    content: &'a str,
}

#[derive(Deserialize)]
struct ChatResponse {
    choices: Vec<ChatChoice>,
}

#[derive(Deserialize)]
struct ChatChoice {
    message: ChatChoiceMessage,
}

#[derive(Deserialize)]
struct ChatChoiceMessage {
    content: Option<String>,
}

fn fail_open(raw_text: &str, reason: impl Into<String>) -> LlmOutcome {
    let reason = reason.into();
    tracing::warn!(reason = %reason, "LLM post-processing failed open");
    LlmOutcome {
        final_text: raw_text.to_string(),
        llm_ms: None,
        fallback_reason: Some(reason),
    }
}

const SILENCE_HALLUCINATION_FILLERS: &[&str] = &[
    "угу", "ага", "мм", "ммм", "эм", "ээ", "эээ", "хм", "гм", "кхм", "кх", "пфф",
    "uh", "um", "hmm", "mhm", "ahem", "khm",
];

fn has_vowel_or_digit(word: &str) -> bool {
    const VOWELS: &str = "аеёиоуыэюяaeiouy";
    word.chars().any(|c| c.is_ascii_digit() || VOWELS.contains(c))
}

fn has_triple_repeat(word: &str) -> bool {
    let mut prev: Option<char> = None;
    let mut run = 0usize;
    for c in word.chars() {
        if Some(c) == prev {
            run += 1;
            if run >= 3 {
                return true;
            }
        } else {
            prev = Some(c);
            run = 1;
        }
    }
    false
}

pub fn is_meaningful_transcript(raw_text: &str, glossary: &[String]) -> bool {
    let cleaned: String = raw_text
        .chars()
        .filter(|c| c.is_alphanumeric() || c.is_whitespace())
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase();

    let char_count = cleaned.chars().filter(|c| c.is_alphanumeric()).count();
    if char_count < 2 {
        return false;
    }

    if glossary
        .iter()
        .any(|term| term.trim().to_lowercase() == cleaned)
    {
        return true;
    }

    let words: Vec<&str> = cleaned.split_whitespace().collect();
    if words.len() == 1 {
        let word = words[0];
        if SILENCE_HALLUCINATION_FILLERS.contains(&word) {
            return false;
        }
        if has_triple_repeat(word) {
            return false;
        }
        if !has_vowel_or_digit(word) {
            return false;
        }
    }

    true
}

pub fn build_system_prompt(system_prompt: &str, glossary: &[String]) -> String {
    let guard = "Return ONLY the cleaned transcript text. Never reply conversationally, never ask for input, and never invent words from coughs or gibberish. If the input has no meaningful speech (only noise, coughs, or gibberish), return exactly <EMPTY>.";
    let terms: Vec<&str> = glossary
        .iter()
        .map(String::as_str)
        .map(str::trim)
        .filter(|term| !term.is_empty())
        .collect();

    let base = system_prompt.trim_end();
    let mut out = if base.is_empty() {
        guard.to_string()
    } else {
        format!("{base}\n\n{guard}")
    };

    if !terms.is_empty() {
        out.push_str(&format!("\n\nGlossary (preserve exact spelling): {}", terms.join(", ")));
    }
    out
}

async fn send_chat_completion(
    client: &reqwest::Client,
    raw_text: &str,
    cfg: &LlmConfig,
    api_key: &str,
    timeout: Duration,
) -> Result<String, String> {
    let url = format!("{}/chat/completions", cfg.base_url.trim_end_matches('/'));
    let system_content = build_system_prompt(&cfg.system_prompt, &cfg.glossary);
    let payload = ChatRequest {
        model: &cfg.model,
        temperature: 0.1,
        messages: [
            ChatMessage {
                role: "system",
                content: &system_content,
            },
            ChatMessage {
                role: "user",
                content: raw_text,
            },
        ],
    };

    let response = client
        .post(&url)
        .bearer_auth(api_key)
        .timeout(timeout)
        .json(&payload)
        .send()
        .await
        .map_err(|err| {
            if err.is_timeout() {
                "timeout".to_string()
            } else {
                format!("request_error: {err}")
            }
        })?;

    let status = response.status();
    if !status.is_success() {
        return Err(format!("http_{}", status.as_u16()));
    }

    let parsed: ChatResponse = response
        .json()
        .await
        .map_err(|_| "invalid_response".to_string())?;

    let content = parsed
        .choices
        .into_iter()
        .next()
        .and_then(|choice| choice.message.content)
        .map(|text| text.trim().to_string())
        .filter(|text| !text.is_empty())
        .ok_or_else(|| "empty_response".to_string())?;

    if content.eq_ignore_ascii_case("<EMPTY>") {
        return Ok(String::new());
    }

    Ok(content)
}

pub async fn polish(
    client: &reqwest::Client,
    raw_text: &str,
    cfg: &LlmConfig,
    timeout: Duration,
) -> LlmOutcome {
    if !cfg.enabled {
        return LlmOutcome {
            final_text: raw_text.to_string(),
            llm_ms: None,
            fallback_reason: None,
        };
    }

    let Some(api_key) = cfg
        .api_key
        .as_deref()
        .map(str::trim)
        .filter(|key| !key.is_empty())
    else {
        return fail_open(raw_text, "missing_api_key");
    };

    if raw_text.trim().is_empty() {
        return LlmOutcome {
            final_text: raw_text.to_string(),
            llm_ms: None,
            fallback_reason: None,
        };
    }

    let started = Instant::now();
    match tokio::time::timeout(
        timeout,
        send_chat_completion(client, raw_text, cfg, api_key, timeout),
    )
    .await
    {
        Ok(Ok(final_text)) => LlmOutcome {
            final_text,
            llm_ms: Some(started.elapsed().as_millis() as u64),
            fallback_reason: None,
        },
        Ok(Err(reason)) => fail_open(raw_text, reason),
        Err(_) => fail_open(raw_text, "timeout"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;
    use std::sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    };
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream};

    struct CapturedRequest {
        request_line: String,
        headers: Vec<(String, String)>,
        body: String,
    }

    async fn read_http_request(stream: &mut TcpStream) -> CapturedRequest {
        let mut buf = Vec::new();
        let mut temp = [0u8; 1024];
        let header_end = loop {
            let n = stream.read(&mut temp).await.unwrap();
            assert!(n > 0, "unexpected EOF reading HTTP headers");
            buf.extend_from_slice(&temp[..n]);
            if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                break pos + 4;
            }
        };

        let header_str = String::from_utf8_lossy(&buf[..header_end]).to_string();
        let mut lines = header_str.split("\r\n");
        let request_line = lines.next().unwrap_or_default().to_string();
        let mut headers = Vec::new();
        let mut content_length = 0usize;
        for line in lines {
            if let Some((name, val)) = line.split_once(':') {
                let name_lower = name.trim().to_ascii_lowercase();
                let val_trimmed = val.trim().to_string();
                if name_lower == "content-length" {
                    content_length = val_trimmed.parse().unwrap_or(0);
                }
                headers.push((name_lower, val_trimmed));
            }
        }

        while buf.len() < header_end + content_length {
            let n = stream.read(&mut temp).await.unwrap();
            if n == 0 {
                break;
            }
            buf.extend_from_slice(&temp[..n]);
        }

        let body =
            String::from_utf8_lossy(&buf[header_end..header_end + content_length]).to_string();
        CapturedRequest {
            request_line,
            headers,
            body,
        }
    }

    async fn write_http_response(stream: &mut TcpStream, status: &str, body: &str) {
        let response = format!(
            "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(response.as_bytes()).await.unwrap();
        stream.flush().await.unwrap();
    }

    fn base_cfg(base_url: String) -> LlmConfig {
        LlmConfig {
            enabled: true,
            provider: crate::protocol::LlmProvider::Cloud,
            base_url,
            model: "deepseek-chat".to_string(),
            api_key: Some("sk-secret-key".to_string()),
            local_model_filename: None,
            system_prompt: "Fix punctuation and technical terms.".to_string(),
            glossary: vec!["ClickHouse".to_string(), "Airflow".to_string()],
        }
    }

    #[tokio::test]
    async fn test_disabled_skips_network() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let hit = Arc::new(AtomicBool::new(false));
        let hit_clone = hit.clone();

        let server = tokio::spawn(async move {
            if let Ok((_stream, _)) = listener.accept().await {
                hit_clone.store(true, Ordering::SeqCst);
            }
        });

        let mut cfg = base_cfg(format!("http://{addr}/v1"));
        cfg.enabled = false;
        let client = reqwest::Client::new();
        let outcome = polish(&client, "сырой текст", &cfg, Duration::from_secs(2)).await;

        assert_eq!(outcome.final_text, "сырой текст");
        assert_eq!(outcome.llm_ms, None);
        assert_eq!(outcome.fallback_reason, None);
        assert!(!hit.load(Ordering::SeqCst));
        server.abort();
    }

    #[tokio::test]
    async fn test_missing_api_key_fails_open() {
        let mut cfg = base_cfg("http://127.0.0.1:1/v1".to_string());
        cfg.api_key = None;
        let client = reqwest::Client::new();
        let outcome = polish(&client, "raw text", &cfg, Duration::from_secs(2)).await;

        assert_eq!(outcome.final_text, "raw text");
        assert_eq!(outcome.llm_ms, None);
        assert_eq!(outcome.fallback_reason.as_deref(), Some("missing_api_key"));
    }

    #[tokio::test]
    async fn test_deepseek_success_appends_glossary() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let req = read_http_request(&mut stream).await;

            assert!(req.request_line.starts_with("POST /v1/chat/completions "));
            let auth = req
                .headers
                .iter()
                .find(|(k, _)| k == "authorization")
                .map(|(_, v)| v.as_str());
            assert_eq!(auth, Some("Bearer sk-secret-key"));

            let json: Value = serde_json::from_str(&req.body).unwrap();
            assert_eq!(json["model"], "deepseek-chat");
            let temp = json["temperature"].as_f64().unwrap();
            assert!((temp - 0.1).abs() < 1e-6);

            let messages = json["messages"].as_array().unwrap();
            assert_eq!(messages[0]["role"], "system");
            let system_content = messages[0]["content"].as_str().unwrap();
            assert!(system_content.contains("Fix punctuation and technical terms."));
            assert!(system_content.contains("ClickHouse"));
            assert!(system_content.contains("Airflow"));
            assert_eq!(messages[1]["role"], "user");
            assert_eq!(
                messages[1]["content"],
                "нужно залить в кликхаус через эйрфлоу"
            );

            let resp = serde_json::json!({
                "choices": [{
                    "message": {
                        "role": "assistant",
                        "content": "  Нужно залить в ClickHouse через Airflow. \n"
                    }
                }]
            })
            .to_string();
            write_http_response(&mut stream, "200 OK", &resp).await;
        });

        let cfg = base_cfg(format!("http://{addr}/v1"));
        let client = reqwest::Client::new();
        let outcome = polish(
            &client,
            "нужно залить в кликхаус через эйрфлоу",
            &cfg,
            Duration::from_secs(2),
        )
        .await;

        server.await.unwrap();
        assert_eq!(
            outcome.final_text,
            "Нужно залить в ClickHouse через Airflow."
        );
        assert!(outcome.llm_ms.is_some());
        assert_eq!(outcome.fallback_reason, None);
    }

    #[tokio::test]
    async fn test_http_500_fails_open() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let _ = read_http_request(&mut stream).await;
            write_http_response(
                &mut stream,
                "500 Internal Server Error",
                "{\"error\":\"boom\"}",
            )
            .await;
        });

        let cfg = base_cfg(format!("http://{addr}/v1"));
        let client = reqwest::Client::new();
        let outcome = polish(&client, "исходный текст", &cfg, Duration::from_secs(2)).await;

        server.await.unwrap();
        assert_eq!(outcome.final_text, "исходный текст");
        assert_eq!(outcome.llm_ms, None);
        assert!(outcome.fallback_reason.is_some());
    }

    #[tokio::test]
    async fn test_malformed_json_fails_open() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let _ = read_http_request(&mut stream).await;
            write_http_response(&mut stream, "200 OK", "{not valid json").await;
        });

        let cfg = base_cfg(format!("http://{addr}/v1"));
        let client = reqwest::Client::new();
        let outcome = polish(&client, "исходный текст", &cfg, Duration::from_secs(2)).await;

        server.await.unwrap();
        assert_eq!(outcome.final_text, "исходный текст");
        assert_eq!(outcome.llm_ms, None);
        assert!(outcome.fallback_reason.is_some());
    }

    #[tokio::test]
    async fn test_timeout_fails_open() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let _ = read_http_request(&mut stream).await;
            tokio::time::sleep(Duration::from_millis(500)).await;
            let _ = write_http_response(
                &mut stream,
                "200 OK",
                "{\"choices\":[{\"message\":{\"content\":\"late\"}}]}",
            )
            .await;
        });

        let cfg = base_cfg(format!("http://{addr}/v1"));
        let client = reqwest::Client::new();
        let outcome = polish(&client, "быстрый фолбэк", &cfg, Duration::from_millis(100)).await;

        assert_eq!(outcome.final_text, "быстрый фолбэк");
        assert_eq!(outcome.llm_ms, None);
        assert!(outcome.fallback_reason.is_some());
        server.abort();
    }

    #[test]
    fn test_is_meaningful_transcript_filters_cough_and_noise() {
        let glossary = vec!["SQL".to_string(), "ClickHouse".to_string()];
        assert!(!is_meaningful_transcript("", &glossary));
        assert!(!is_meaningful_transcript("   ...", &glossary));
        assert!(!is_meaningful_transcript("Угу.", &glossary));
        assert!(!is_meaningful_transcript("kmhhhh", &glossary));
        assert!(!is_meaningful_transcript("кхм", &glossary));
        assert!(!is_meaningful_transcript("кххх", &glossary));
        assert!(is_meaningful_transcript("да", &glossary));
        assert!(is_meaningful_transcript("SQL", &glossary));
        assert!(is_meaningful_transcript("привет мир", &glossary));
    }
}
