use std::num::NonZeroU32;
use std::path::{Path, PathBuf};
use std::time::Instant;

use futures_util::StreamExt;
use llama_cpp_2::context::params::LlamaContextParams;
use llama_cpp_2::llama_backend::LlamaBackend;
use llama_cpp_2::llama_batch::LlamaBatch;
use llama_cpp_2::model::params::LlamaModelParams;
use llama_cpp_2::model::LlamaModel;
use llama_cpp_2::sampling::LlamaSampler;
use llama_cpp_2::token::LlamaToken;
use thiserror::Error;
use tokio::io::AsyncWriteExt;

use crate::llm::{build_system_prompt, LlmOutcome};
use crate::protocol::LlmConfig;

const LOCAL_CTX_SIZE: u32 = 2048;
const MAX_GENERATED_TOKENS: i32 = 512;

#[derive(Debug, Error)]
pub enum LocalLlmError {
    #[error("model file not found: {0}")]
    ModelNotFound(PathBuf),
    #[error("llama backend init failed: {0}")]
    BackendInit(String),
    #[error("failed to load GGUF model: {0}")]
    ModelLoad(String),
    #[error("failed to create llama context: {0}")]
    ContextCreate(String),
    #[error("tokenization failed: {0}")]
    Tokenize(String),
    #[error("decode failed: {0}")]
    Decode(String),
    #[error("download failed: {0}")]
    Download(String),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
}

pub fn format_qwen3_no_think_prompt(system_prompt: &str, raw_text: &str) -> String {
    format!(
        "<|im_start|>system\n{system_prompt}\n/no_think<|im_end|>\n<|im_start|>user\n{raw_text}<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n"
    )
}

pub fn strip_thinking_block(text: &str) -> String {
    let mut result = text.to_string();
    while let Some(start) = result.find("<think>") {
        if let Some(rel_end) = result[start..].find("</think>") {
            let end = start + rel_end + "</think>".len();
            result.replace_range(start..end, "");
        } else {
            result.truncate(start);
            break;
        }
    }
    result.trim().to_string()
}

pub struct LocalLlmEngine {
    backend: LlamaBackend,
    model: LlamaModel,
    model_path: PathBuf,
}

impl LocalLlmEngine {
    pub fn load(path: &Path) -> Result<Self, LocalLlmError> {
        if !path.is_file() {
            return Err(LocalLlmError::ModelNotFound(path.to_path_buf()));
        }

        let mut backend =
            LlamaBackend::init().map_err(|e| LocalLlmError::BackendInit(e.to_string()))?;
        backend.void_logs();

        let model_params = LlamaModelParams::default().with_n_gpu_layers(99);
        let model = LlamaModel::load_from_file(&backend, path, &model_params)
            .map_err(|e| LocalLlmError::ModelLoad(e.to_string()))?;

        Ok(Self {
            backend,
            model,
            model_path: path.to_path_buf(),
        })
    }

    pub fn model_path(&self) -> &Path {
        &self.model_path
    }

    pub fn polish(&self, raw_text: &str, cfg: &LlmConfig) -> Result<LlmOutcome, LocalLlmError> {
        let started = Instant::now();
        let system_content = build_system_prompt(&cfg.system_prompt, &cfg.glossary);
        let prompt = format_qwen3_no_think_prompt(&system_content, raw_text);

        let ctx_params = LlamaContextParams::default()
            .with_n_ctx(NonZeroU32::new(LOCAL_CTX_SIZE))
            .with_n_batch(LOCAL_CTX_SIZE);
        let mut ctx = self
            .model
            .new_context(&self.backend, ctx_params)
            .map_err(|e| LocalLlmError::ContextCreate(e.to_string()))?;

        let vocab = self.model.vocab();
        let tokens = vocab.tokenize(prompt.as_bytes(), false, true);

        if tokens.is_empty() || tokens.len() as u32 >= LOCAL_CTX_SIZE - 32 {
            return Err(LocalLlmError::Tokenize(
                "prompt too long for local context window".to_string(),
            ));
        }

        let mut batch = LlamaBatch::new(LOCAL_CTX_SIZE as usize, 1);
        let last_idx = (tokens.len() - 1) as i32;
        for (i, token) in tokens.into_iter().enumerate() {
            let pos = i as i32;
            batch
                .add(token, pos, &[0], pos == last_idx)
                .map_err(|e| LocalLlmError::Decode(e.to_string()))?;
        }

        ctx.decode(&mut batch)
            .map_err(|e| LocalLlmError::Decode(e.to_string()))?;

        let mut sampler = LlamaSampler::greedy();
        let mut n_cur = batch.n_tokens();
        let max_pos = (n_cur + MAX_GENERATED_TOKENS).min(LOCAL_CTX_SIZE as i32 - 1);
        let mut generated_tokens: Vec<LlamaToken> = Vec::with_capacity(128);

        while n_cur < max_pos {
            let token = sampler.sample(&ctx, batch.n_tokens() - 1);
            sampler.accept(token);

            if vocab.is_eog(token) {
                break;
            }

            generated_tokens.push(token);

            batch.clear();
            batch
                .add(token, n_cur, &[0], true)
                .map_err(|e| LocalLlmError::Decode(e.to_string()))?;
            ctx.decode(&mut batch)
                .map_err(|e| LocalLlmError::Decode(e.to_string()))?;
            n_cur += 1;
        }

        let out_bytes = vocab.detokenize(&generated_tokens, true, false);
        let raw_output = String::from_utf8_lossy(&out_bytes);
        let cleaned = strip_thinking_block(&raw_output);
        let final_text = if cleaned.eq_ignore_ascii_case("<EMPTY>") {
            String::new()
        } else if cleaned.is_empty() {
            raw_text.to_string()
        } else {
            cleaned
        };

        Ok(LlmOutcome {
            final_text,
            llm_ms: Some(started.elapsed().as_millis() as u64),
            fallback_reason: None,
        })
    }
}

pub async fn download_local_llm_file<F>(
    client: &reqwest::Client,
    url: &str,
    dest_path: &Path,
    mut on_progress: F,
) -> Result<(), LocalLlmError>
where
    F: FnMut(u64, Option<u64>) + Send,
{
    if let Some(parent) = dest_path.parent() {
        tokio::fs::create_dir_all(parent).await?;
    }

    let response = client
        .get(url)
        .send()
        .await
        .map_err(|e| LocalLlmError::Download(e.to_string()))?;

    if !response.status().is_success() {
        return Err(LocalLlmError::Download(format!(
            "HTTP {}",
            response.status().as_u16()
        )));
    }

    let total_bytes = response.content_length();
    let part_path = dest_path.with_extension("gguf.part");
    let mut file = tokio::fs::File::create(&part_path).await?;
    let mut stream = response.bytes_stream();
    let mut downloaded: u64 = 0;
    let mut last_reported: u64 = 0;

    on_progress(0, total_bytes);

    while let Some(chunk_res) = stream.next().await {
        let chunk = chunk_res.map_err(|e| LocalLlmError::Download(e.to_string()))?;
        file.write_all(&chunk).await?;
        downloaded += chunk.len() as u64;
        if downloaded - last_reported >= 512 * 1024 {
            on_progress(downloaded, total_bytes);
            last_reported = downloaded;
        }
    }

    file.flush().await?;
    drop(file);

    if downloaded == 0 {
        let _ = tokio::fs::remove_file(&part_path).await;
        return Err(LocalLlmError::Download("downloaded empty file".to_string()));
    }

    tokio::fs::rename(&part_path, dest_path).await?;
    on_progress(downloaded, total_bytes.or(Some(downloaded)));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_qwen3_no_think_prompt_contains_prefilled_empty_think() {
        let prompt = format_qwen3_no_think_prompt("Clean text", "привет мир");
        assert!(prompt.contains("/no_think<|im_end|>"));
        assert!(prompt.ends_with("<|im_start|>assistant\n<think>\n\n</think>\n"));
    }

    #[test]
    fn test_strip_thinking_block_removes_think_tags() {
        assert_eq!(
            strip_thinking_block("<think>some reasoning</think>\nПривет, мир!"),
            "Привет, мир!"
        );
        assert_eq!(strip_thinking_block("Чистый текст."), "Чистый текст.");
        assert_eq!(strip_thinking_block("<think>unclosed"), "");
    }
}
