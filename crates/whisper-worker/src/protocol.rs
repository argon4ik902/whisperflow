use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ModelId {
    #[serde(rename = "gigaam-v4")]
    GigaAmV4,
    #[serde(rename = "gigaam-multilingual-v2")]
    GigaAmMultilingualV2,
}

impl ModelId {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::GigaAmV4 => "gigaam-v4",
            Self::GigaAmMultilingualV2 => "gigaam-multilingual-v2",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkerState {
    Transcribing,
    Polishing,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LlmProvider {
    #[default]
    Cloud,
    Local,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LlmConfig {
    pub enabled: bool,
    #[serde(default)]
    pub provider: LlmProvider,
    pub base_url: String,
    pub model: String,
    #[serde(default)]
    pub api_key: Option<String>,
    #[serde(default)]
    pub local_model_filename: Option<String>,
    pub system_prompt: String,
    #[serde(default)]
    pub glossary: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Request {
    Ping,
    LoadModel {
        model: ModelId,
    },
    DownloadModel {
        model: ModelId,
        manifest_url: String,
    },
    DownloadLocalLlm {
        url: String,
        filename: String,
    },
    DeleteLocalLlm {
        filename: String,
    },
    UnloadLocalLlm,
    StartRecording,
    StopRecording {
        llm: LlmConfig,
    },
    CancelRecording,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Event {
    Ready,
    Pong,
    ModelLoaded {
        model: ModelId,
        load_ms: u64,
    },
    DownloadProgress {
        model: ModelId,
        downloaded_bytes: u64,
        total_bytes: Option<u64>,
    },
    LocalLlmDownloadProgress {
        downloaded_bytes: u64,
        total_bytes: Option<u64>,
    },
    LocalLlmReady {
        filename: String,
    },
    LocalLlmDeleted,
    AudioLevel {
        rms: f32,
        #[serde(default)]
        bands: Vec<f32>,
    },
    StateChanged {
        state: WorkerState,
    },
    Result {
        raw_text: String,
        final_text: String,
        model: ModelId,
        asr_ms: u64,
        llm_ms: Option<u64>,
        llm_fallback_reason: Option<String>,
    },
    Error {
        message: String,
    },
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    fn sample_llm_config() -> LlmConfig {
        LlmConfig {
            enabled: true,
            provider: LlmProvider::Cloud,
            base_url: "https://api.deepseek.com/v1".to_string(),
            model: "deepseek-chat".to_string(),
            api_key: Some("sk-test".to_string()),
            local_model_filename: None,
            system_prompt: "Clean up transcript.".to_string(),
            glossary: vec!["ClickHouse".to_string(), "Airflow".to_string()],
        }
    }

    #[test]
    fn test_model_id_kebab_case_serialization() {
        assert_eq!(
            serde_json::to_string(&ModelId::GigaAmV4).unwrap(),
            "\"gigaam-v4\""
        );
        assert_eq!(
            serde_json::to_string(&ModelId::GigaAmMultilingualV2).unwrap(),
            "\"gigaam-multilingual-v2\""
        );

        let v4: ModelId = serde_json::from_str("\"gigaam-v4\"").unwrap();
        let multi: ModelId = serde_json::from_str("\"gigaam-multilingual-v2\"").unwrap();
        assert_eq!(v4, ModelId::GigaAmV4);
        assert_eq!(multi, ModelId::GigaAmMultilingualV2);
    }

    #[test]
    fn test_request_roundtrip_and_exact_tags() {
        let cases = vec![
            (Request::Ping, "ping"),
            (
                Request::LoadModel {
                    model: ModelId::GigaAmV4,
                },
                "load_model",
            ),
            (
                Request::DownloadModel {
                    model: ModelId::GigaAmMultilingualV2,
                    manifest_url: "https://example.com/manifest.json".to_string(),
                },
                "download_model",
            ),
            (Request::StartRecording, "start_recording"),
            (
                Request::StopRecording {
                    llm: sample_llm_config(),
                },
                "stop_recording",
            ),
            (Request::CancelRecording, "cancel_recording"),
        ];

        for (req, expected_tag) in cases {
            let json = serde_json::to_string(&req).unwrap();
            let value: Value = serde_json::from_str(&json).unwrap();
            assert_eq!(value["type"], expected_tag, "json was: {json}");
            let decoded: Request = serde_json::from_str(&json).unwrap();
            assert_eq!(decoded, req);
        }
    }

    #[test]
    fn test_event_roundtrip_and_exact_tags() {
        let cases = vec![
            (Event::Ready, "ready"),
            (Event::Pong, "pong"),
            (
                Event::ModelLoaded {
                    model: ModelId::GigaAmV4,
                    load_ms: 420,
                },
                "model_loaded",
            ),
            (
                Event::DownloadProgress {
                    model: ModelId::GigaAmMultilingualV2,
                    downloaded_bytes: 512,
                    total_bytes: Some(1024),
                },
                "download_progress",
            ),
            (
                Event::AudioLevel {
                    rms: 0.25,
                    bands: vec![0.1, 0.3, 0.6, 0.8, 0.5, 0.2, 0.1],
                },
                "audio_level",
            ),
            (
                Event::StateChanged {
                    state: WorkerState::Transcribing,
                },
                "state_changed",
            ),
            (
                Event::StateChanged {
                    state: WorkerState::Polishing,
                },
                "state_changed",
            ),
            (
                Event::Result {
                    raw_text: "тест".to_string(),
                    final_text: "Тест.".to_string(),
                    model: ModelId::GigaAmV4,
                    asr_ms: 120,
                    llm_ms: Some(340),
                    llm_fallback_reason: None,
                },
                "result",
            ),
            (
                Event::Error {
                    message: "boom".to_string(),
                },
                "error",
            ),
        ];

        for (event, expected_tag) in cases {
            let json = serde_json::to_string(&event).unwrap();
            let value: Value = serde_json::from_str(&json).unwrap();
            assert_eq!(value["type"], expected_tag, "json was: {json}");
            let decoded: Event = serde_json::from_str(&json).unwrap();
            assert_eq!(decoded, event);
        }

        let polishing_json = serde_json::to_string(&Event::StateChanged {
            state: WorkerState::Polishing,
        })
        .unwrap();
        let polishing_value: Value = serde_json::from_str(&polishing_json).unwrap();
        assert_eq!(polishing_value["state"], "polishing");
    }
}
