use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use ort::environment::Environment;
use ort::session::builder::GraphOptimizationLevel;
use ort::session::Session;
use ort::value::Tensor;
use serde::Deserialize;
use thiserror::Error;

use crate::mel::{compute_log_mel, MelConfig};
use crate::protocol::ModelId;

pub const MIN_AUDIO_SAMPLES: usize = 3_200; // 0.2 s at 16 kHz
const DEFAULT_INTRA_THREADS: usize = 8;

#[derive(Debug, Error)]
pub enum AsrError {
    #[error("failed to read manifest at {path}: {source}")]
    ManifestIo {
        path: String,
        #[source]
        source: std::io::Error,
    },
    #[error("failed to parse manifest: {0}")]
    ManifestParse(#[from] serde_json::Error),
    #[error("manifest model_id mismatch: expected {expected}, got {actual}")]
    ModelIdMismatch { expected: String, actual: String },
    #[error("unsupported model architecture: {0}")]
    UnsupportedArchitecture(String),
    #[error("missing required field in manifest: {0}")]
    MissingManifestField(String),
    #[error("failed to load tokenizer: {0}")]
    Tokenizer(String),
    #[error("ONNX runtime error: {0}")]
    Ort(#[from] ort::Error),
    #[error("unexpected ONNX output: {0}")]
    UnexpectedOutput(String),
}

pub type Result<T> = std::result::Result<T, AsrError>;

#[derive(Debug, Clone, Deserialize)]
pub struct ModelManifest {
    pub model_id: String,
    pub architecture: String,
    pub encoder_file: String,
    #[serde(default)]
    pub advance_file: Option<String>,
    pub tokenizer_file: String,
    #[serde(default)]
    pub default_head: Option<String>,
    #[serde(default)]
    pub heads: HashMap<String, HeadManifest>,
    #[serde(default)]
    pub blank_idx: Option<i64>,
    #[serde(default)]
    pub language_conditioning: Option<LanguageConditioning>,
    #[serde(default)]
    pub mel_config: Option<ManifestMelConfig>,
    #[serde(default)]
    pub files_sha256: HashMap<String, String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct HeadManifest {
    pub index: usize,
    pub blank_idx: i64,
    pub vocab_size: usize,
    pub tokenizer_file: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct LanguageConditioning {
    pub num_slots: usize,
    #[serde(default)]
    pub auto_slot: usize,
    #[serde(default)]
    pub default_slot: usize,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ManifestMelConfig {
    pub sample_rate: usize,
    pub n_fft: usize,
    pub hop_length: usize,
    pub n_mels: usize,
    pub f_min: f32,
    pub f_max: f32,
}

impl From<&ManifestMelConfig> for MelConfig {
    fn from(value: &ManifestMelConfig) -> Self {
        Self {
            sample_rate: value.sample_rate,
            n_fft: value.n_fft,
            hop_length: value.hop_length,
            n_mels: value.n_mels,
            f_min: value.f_min,
            f_max: value.f_max,
        }
    }
}

pub fn model_subdir(model: ModelId) -> &'static str {
    match model {
        ModelId::GigaAmV4 => "gigaam-v4",
        ModelId::GigaAmMultilingualV2 => "gigaam-multilingual-v2",
    }
}

#[derive(Debug, Clone)]
struct SentencePieceEntry {
    piece: String,
    piece_type: u64,
}

#[derive(Debug, Clone, Default)]
struct SentencePieceTokenizer {
    pieces: Vec<SentencePieceEntry>,
}

impl SentencePieceTokenizer {
    fn from_file(path: &Path) -> Result<Self> {
        let bytes = std::fs::read(path)
            .map_err(|err| AsrError::Tokenizer(format!("cannot read {}: {err}", path.display())))?;
        Self::from_proto_bytes(&bytes)
    }

    fn from_proto_bytes(bytes: &[u8]) -> Result<Self> {
        let mut pieces = Vec::new();
        let mut pos = 0usize;

        while pos < bytes.len() {
            let tag = read_varint(bytes, &mut pos)?;
            let field_num = tag >> 3;
            let wire_type = tag & 0x7;

            if field_num == 1 && wire_type == 2 {
                let len = read_varint(bytes, &mut pos)? as usize;
                let end = pos
                    .checked_add(len)
                    .filter(|&e| e <= bytes.len())
                    .ok_or_else(|| AsrError::Tokenizer("truncated SentencePiece entry".into()))?;
                let entry = parse_sentence_piece_entry(&bytes[pos..end])?;
                pieces.push(entry);
                pos = end;
            } else {
                skip_proto_field(bytes, &mut pos, wire_type)?;
            }
        }

        if pieces.is_empty() {
            return Err(AsrError::Tokenizer(
                "tokenizer model contained no vocabulary pieces".into(),
            ));
        }

        Ok(Self { pieces })
    }

    fn decode(&self, ids: &[i64]) -> String {
        let mut out = String::new();
        let mut pending_bytes: Vec<u8> = Vec::new();

        for &id in ids {
            if id < 0 {
                continue;
            }
            let Some(entry) = self.pieces.get(id as usize) else {
                continue;
            };

            match entry.piece_type {
                // CONTROL (3) or UNUSED (5): skip
                3 | 5 => {
                    flush_pending_bytes(&mut pending_bytes, &mut out);
                }
                // BYTE (6): <0xNN>
                6 => {
                    if let Some(byte) = parse_byte_piece(&entry.piece) {
                        pending_bytes.push(byte);
                    }
                }
                // NORMAL (1), UNKNOWN (2), USER_DEFINED (4)
                _ => {
                    flush_pending_bytes(&mut pending_bytes, &mut out);
                    out.push_str(&entry.piece);
                }
            }
        }

        flush_pending_bytes(&mut pending_bytes, &mut out);
        out.replace('\u{2581}', " ").trim().to_string()
    }
}

fn flush_pending_bytes(pending: &mut Vec<u8>, out: &mut String) {
    if !pending.is_empty() {
        out.push_str(&String::from_utf8_lossy(pending));
        pending.clear();
    }
}

fn parse_byte_piece(piece: &str) -> Option<u8> {
    let inner = piece.strip_prefix("<0x")?.strip_suffix('>')?;
    u8::from_str_radix(inner, 16).ok()
}

fn read_varint(bytes: &[u8], pos: &mut usize) -> Result<u64> {
    let mut result = 0u64;
    let mut shift = 0u32;
    loop {
        if *pos >= bytes.len() {
            return Err(AsrError::Tokenizer("unexpected EOF reading varint".into()));
        }
        let b = bytes[*pos];
        *pos += 1;
        result |= ((b & 0x7F) as u64) << shift;
        if b & 0x80 == 0 {
            return Ok(result);
        }
        shift += 7;
        if shift >= 64 {
            return Err(AsrError::Tokenizer("varint overflow".into()));
        }
    }
}

fn skip_proto_field(bytes: &[u8], pos: &mut usize, wire_type: u64) -> Result<()> {
    match wire_type {
        0 => {
            let _ = read_varint(bytes, pos)?;
            Ok(())
        }
        1 => {
            *pos = pos
                .checked_add(8)
                .filter(|&e| e <= bytes.len())
                .ok_or_else(|| AsrError::Tokenizer("truncated fixed64 field".into()))?;
            Ok(())
        }
        2 => {
            let len = read_varint(bytes, pos)? as usize;
            *pos = pos
                .checked_add(len)
                .filter(|&e| e <= bytes.len())
                .ok_or_else(|| AsrError::Tokenizer("truncated length-delimited field".into()))?;
            Ok(())
        }
        5 => {
            *pos = pos
                .checked_add(4)
                .filter(|&e| e <= bytes.len())
                .ok_or_else(|| AsrError::Tokenizer("truncated fixed32 field".into()))?;
            Ok(())
        }
        other => Err(AsrError::Tokenizer(format!(
            "unsupported protobuf wire type {other}"
        ))),
    }
}

fn parse_sentence_piece_entry(bytes: &[u8]) -> Result<SentencePieceEntry> {
    let mut piece = String::new();
    let mut piece_type = 1u64; // NORMAL
    let mut pos = 0usize;

    while pos < bytes.len() {
        let tag = read_varint(bytes, &mut pos)?;
        let field_num = tag >> 3;
        let wire_type = tag & 0x7;

        match (field_num, wire_type) {
            (1, 2) => {
                let len = read_varint(bytes, &mut pos)? as usize;
                let end = pos
                    .checked_add(len)
                    .filter(|&e| e <= bytes.len())
                    .ok_or_else(|| AsrError::Tokenizer("truncated piece string".into()))?;
                piece = String::from_utf8_lossy(&bytes[pos..end]).into_owned();
                pos = end;
            }
            (3, 0) => {
                piece_type = read_varint(bytes, &mut pos)?;
            }
            _ => skip_proto_field(bytes, &mut pos, wire_type)?,
        }
    }

    Ok(SentencePieceEntry { piece, piece_type })
}

fn ort_environment() -> Result<&'static Environment> {
    static ENV: OnceLock<Environment> = OnceLock::new();
    if let Some(env) = ENV.get() {
        return Ok(env);
    }
    let created = ort::init()
        .with_name("whisper-worker")
        .build()
        .map_err(AsrError::Ort)?;
    let _ = ENV.set(created);
    Ok(ENV.get().expect("ORT environment should be initialized"))
}

fn map_builder_err(err: ort::Error<ort::session::builder::SessionBuilder>) -> ort::Error {
    err.into()
}

fn build_encoder_session(env: &Environment, path: &Path) -> Result<(Session, bool)> {
    // GigaAM Conformer encoders have dynamic `seq_len` inputs; ONNX Runtime's CoreML EP
    // accepts the graph at load time but fails at execution time (error code -1) on dynamic
    // shapes, which would double load latency on first utterance. Use CPU EP (8 threads)
    // by default and allow opting into CoreML+CPU fallback via WHISPERFLOW_COREML=1.
    let try_coreml = std::env::var("WHISPERFLOW_COREML")
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
        .unwrap_or(false);

    if try_coreml {
        let coreml_attempt = (|| -> ort::Result<Session> {
            let mut builder = Session::builder(env)?;
            builder = builder
                .with_optimization_level(GraphOptimizationLevel::Level3)
                .map_err(map_builder_err)?;
            builder = builder
                .with_intra_threads(DEFAULT_INTRA_THREADS)
                .map_err(map_builder_err)?;
            builder = builder
                .with_execution_providers([
                    ort::ep::CoreML::default()
                        .with_static_input_shapes(true)
                        .build(),
                    ort::ep::CPU::default().build(),
                ])
                .map_err(map_builder_err)?;
            builder.commit_from_file(path)
        })();

        match coreml_attempt {
            Ok(session) => {
                tracing::info!(
                    path = %path.display(),
                    "loaded encoder session with CoreML(static_shapes)+CPU EP"
                );
                return Ok((session, true));
            }
            Err(err) => {
                tracing::warn!(
                    path = %path.display(),
                    error = %err,
                    "CoreML EP unavailable for encoder, falling back to CPU EP"
                );
            }
        }
    }

    Ok((build_cpu_session(env, path)?, false))
}

fn build_cpu_session(env: &Environment, path: &Path) -> Result<Session> {
    let mut builder = Session::builder(env)?;
    builder = builder
        .with_optimization_level(GraphOptimizationLevel::Level3)
        .map_err(map_builder_err)?;
    builder = builder
        .with_intra_threads(DEFAULT_INTRA_THREADS)
        .map_err(map_builder_err)?;
    builder = builder
        .with_execution_providers([ort::ep::CPU::default().build()])
        .map_err(map_builder_err)?;
    let session = builder.commit_from_file(path)?;
    tracing::info!(path = %path.display(), "loaded ONNX session with CPU EP");
    Ok(session)
}

pub struct AsrEngine {
    model: ModelId,
    encoder_path: PathBuf,
    encoder_using_coreml: bool,
    encoder: Option<Session>,
    advance: Option<Session>,
    tokenizer: SentencePieceTokenizer,
    mel_config: MelConfig,
    head_index: usize,
    blank_idx: i64,
    language_conditioning: Option<LanguageConditioning>,
    encoder_uses_language_vector: bool,
}

impl AsrEngine {
    pub fn load(models_dir: &Path, model: ModelId) -> Result<Self> {
        let bundle_dir = models_dir.join(model_subdir(model));
        let manifest_path = bundle_dir.join("manifest.json");
        let manifest_raw =
            std::fs::read_to_string(&manifest_path).map_err(|source| AsrError::ManifestIo {
                path: manifest_path.display().to_string(),
                source,
            })?;
        let manifest: ModelManifest = serde_json::from_str(&manifest_raw)?;

        if manifest.model_id != model.as_str() {
            return Err(AsrError::ModelIdMismatch {
                expected: model.as_str().to_string(),
                actual: manifest.model_id,
            });
        }

        if manifest.architecture != "rnnt_dual_advance" {
            return Err(AsrError::UnsupportedArchitecture(manifest.architecture));
        }

        let advance_file = manifest
            .advance_file
            .as_deref()
            .ok_or_else(|| AsrError::MissingManifestField("advance_file".into()))?;

        let preferred_head = manifest.default_head.as_deref().unwrap_or("e2e");
        let (head_index, blank_idx, tokenizer_file) =
            if let Some(head) = manifest.heads.get(preferred_head) {
                (head.index, head.blank_idx, head.tokenizer_file.as_str())
            } else {
                (
                    0,
                    manifest.blank_idx.unwrap_or(1024),
                    manifest.tokenizer_file.as_str(),
                )
            };

        let tokenizer = SentencePieceTokenizer::from_file(&bundle_dir.join(tokenizer_file))?;
        let mel_config = manifest
            .mel_config
            .as_ref()
            .map(MelConfig::from)
            .unwrap_or_default();

        let encoder_path = bundle_dir.join(&manifest.encoder_file);
        let advance_path = bundle_dir.join(advance_file);

        let env = ort_environment()?;
        let (encoder, encoder_using_coreml) = build_encoder_session(env, &encoder_path)?;
        // advance.onnx contains an ONNX Loop op; run on CPU EP for stability and speed.
        let advance = build_cpu_session(env, &advance_path)?;

        let encoder_uses_language_vector = encoder
            .inputs()
            .iter()
            .any(|inp| inp.name() == "language_vector")
            || manifest.language_conditioning.is_some();

        Ok(Self {
            model,
            encoder_path,
            encoder_using_coreml,
            encoder: Some(encoder),
            advance: Some(advance),
            tokenizer,
            mel_config,
            head_index,
            blank_idx,
            language_conditioning: manifest.language_conditioning,
            encoder_uses_language_vector,
        })
    }

    pub fn active_model(&self) -> ModelId {
        self.model
    }

    fn run_encoder(
        &mut self,
        n_mels: usize,
        seq_len: usize,
        audio_data: &[f32],
    ) -> Result<(Vec<i64>, Vec<usize>, Vec<f32>)> {
        let audio_tensor = Tensor::from_array(([1usize, n_mels, seq_len], audio_data.to_vec()))?;
        let length_tensor = Tensor::from_array(([1usize], vec![seq_len as i64]))?;

        let encoder = self
            .encoder
            .as_mut()
            .ok_or_else(|| AsrError::UnexpectedOutput("encoder session not initialized".into()))?;

        if self.encoder_uses_language_vector {
            let (num_slots, auto_slot) = self
                .language_conditioning
                .as_ref()
                .map(|lc| (lc.num_slots, lc.auto_slot))
                .unwrap_or((32, 0));
            let mut lang_vec = vec![0.0_f32; num_slots];
            if auto_slot < num_slots {
                lang_vec[auto_slot] = 1.0;
            }
            let lang_tensor = Tensor::from_array(([1usize, num_slots], lang_vec))?;
            let outputs = encoder.run(ort::inputs![
                "audio_signal" => audio_tensor,
                "length" => length_tensor,
                "language_vector" => lang_tensor,
            ])?;
            extract_encoder_outputs(&outputs)
        } else {
            let outputs = encoder.run(ort::inputs![
                "audio_signal" => audio_tensor,
                "length" => length_tensor,
            ])?;
            extract_encoder_outputs(&outputs)
        }
    }

    pub fn transcribe(&mut self, samples_16k: &[f32]) -> Result<String> {
        if samples_16k.len() < MIN_AUDIO_SAMPLES {
            return Ok(String::new());
        }

        let mel = compute_log_mel(samples_16k, &self.mel_config);
        let n_mels = mel.nrows();
        let seq_len = mel.ncols();
        if n_mels == 0 || seq_len == 0 {
            return Ok(String::new());
        }

        let audio_data: Vec<f32> = mel.iter().copied().collect();
        let (encoded_len_vec, head_outputs_shape, head_outputs_data) =
            match self.run_encoder(n_mels, seq_len, &audio_data) {
                Ok(res) => res,
                Err(err) if self.encoder_using_coreml => {
                    tracing::warn!(
                        error = %err,
                        "CoreML encoder execution failed on dynamic input; switching to CPU EP"
                    );
                    self.encoder = None;
                    let env = ort_environment()?;
                    self.encoder = Some(build_cpu_session(env, &self.encoder_path)?);
                    self.encoder_using_coreml = false;
                    self.run_encoder(n_mels, seq_len, &audio_data)?
                }
                Err(err) => return Err(err),
            };

        let projected_tensor = Tensor::from_array((head_outputs_shape, head_outputs_data))?;
        let lengths_tensor = Tensor::from_array(([encoded_len_vec.len()], encoded_len_vec))?;

        let advance = self
            .advance
            .as_mut()
            .ok_or_else(|| AsrError::UnexpectedOutput("advance session not initialized".into()))?;

        let advance_outputs = advance.run(ort::inputs![
            "projected" => projected_tensor,
            "lengths" => lengths_tensor,
        ])?;

        let tokens_val = advance_outputs
            .get("tokens")
            .ok_or_else(|| AsrError::UnexpectedOutput("missing 'tokens' output".into()))?;
        let (tok_shape, tok_data) = tokens_val.try_extract_tensor::<i64>()?;
        if tok_shape.len() != 3 {
            return Err(AsrError::UnexpectedOutput(format!(
                "expected 3D tokens tensor [steps, heads, batch], got {:?}",
                tok_shape
            )));
        }

        let steps = tok_shape[0] as usize;
        let num_heads = tok_shape[1] as usize;
        let batch = tok_shape[2] as usize;
        if self.head_index >= num_heads || batch == 0 {
            return Err(AsrError::UnexpectedOutput(format!(
                "head_index {} out of bounds for tokens shape {:?}",
                self.head_index, tok_shape
            )));
        }

        let mut token_ids = Vec::with_capacity(steps);
        for step in 0..steps {
            let idx = (step * num_heads + self.head_index) * batch;
            let tok = tok_data[idx];
            if tok >= 0 && tok != self.blank_idx {
                token_ids.push(tok);
            }
        }

        Ok(self.tokenizer.decode(&token_ids))
    }

    #[cfg(test)]
    fn stub_for_guard_test(model: ModelId) -> Self {
        Self {
            model,
            encoder_path: PathBuf::new(),
            encoder_using_coreml: false,
            encoder: None,
            advance: None,
            tokenizer: SentencePieceTokenizer::default(),
            mel_config: MelConfig::default(),
            head_index: 0,
            blank_idx: 1024,
            language_conditioning: None,
            encoder_uses_language_vector: false,
        }
    }
}

fn extract_encoder_outputs(
    outputs: &ort::session::SessionOutputs<'_>,
) -> Result<(Vec<i64>, Vec<usize>, Vec<f32>)> {
    let encoded_len_val = outputs
        .get("encoded_len")
        .ok_or_else(|| AsrError::UnexpectedOutput("missing 'encoded_len' output".into()))?;
    let (_, encoded_len_slice) = encoded_len_val.try_extract_tensor::<i64>()?;

    let head_outputs_val = outputs
        .get("head_outputs")
        .ok_or_else(|| AsrError::UnexpectedOutput("missing 'head_outputs' output".into()))?;
    let (shape, data) = head_outputs_val.try_extract_tensor::<f32>()?;
    let shape_usize: Vec<usize> = shape.iter().map(|&d| d as usize).collect();

    Ok((encoded_len_slice.to_vec(), shape_usize, data.to_vec()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::process::Command;
    use std::time::Instant;

    fn push_varint(out: &mut Vec<u8>, mut val: u64) {
        loop {
            let mut byte = (val & 0x7F) as u8;
            val >>= 7;
            if val != 0 {
                byte |= 0x80;
            }
            out.push(byte);
            if val == 0 {
                break;
            }
        }
    }

    fn encode_sp_entry(piece: &str, piece_type: Option<u64>) -> Vec<u8> {
        let mut entry = Vec::new();
        // field 1 (piece), wire type 2 (length-delimited)
        push_varint(&mut entry, (1 << 3) | 2);
        push_varint(&mut entry, piece.len() as u64);
        entry.extend_from_slice(piece.as_bytes());
        // field 2 (score), wire type 5 (fixed32) — exercises skipping fixed32
        push_varint(&mut entry, (2 << 3) | 5);
        entry.extend_from_slice(&0.0_f32.to_le_bytes());
        if let Some(ty) = piece_type {
            // field 3 (type), wire type 0 (varint)
            push_varint(&mut entry, 3 << 3);
            push_varint(&mut entry, ty);
        }
        entry
    }

    fn encode_model_proto(entries: &[(&str, Option<u64>)]) -> Vec<u8> {
        let mut proto = Vec::new();
        for &(piece, ty) in entries {
            let entry = encode_sp_entry(piece, ty);
            // ModelProto field 1 (pieces), wire type 2
            push_varint(&mut proto, (1 << 3) | 2);
            push_varint(&mut proto, entry.len() as u64);
            proto.extend_from_slice(&entry);
        }
        proto
    }

    #[test]
    fn test_sentencepiece_decode_normal_control_unused_and_utf8_bytes() {
        // IDs: 0=CONTROL <s>, 1=NORMAL "▁Привет", 2=NORMAL ",", 3=UNUSED,
        // 4=NORMAL "▁мир", 5=BYTE <0xD0>, 6=BYTE <0xAF> (UTF-8 "Я"), 7=CONTROL </s>
        let proto = encode_model_proto(&[
            ("<s>", Some(3)),
            ("\u{2581}Привет", Some(1)),
            (",", None), // omitted type defaults to NORMAL (1)
            ("<unused>", Some(5)),
            ("\u{2581}мир", Some(1)),
            ("<0xD0>", Some(6)),
            ("<0xAF>", Some(6)),
            ("</s>", Some(3)),
        ]);

        let tok = SentencePieceTokenizer::from_proto_bytes(&proto)
            .expect("synthetic ModelProto should parse");
        assert_eq!(tok.pieces.len(), 8);

        let decoded = tok.decode(&[-1, 0, 1, 2, 3, 4, 5, 6, 7, 999]);
        assert_eq!(decoded, "Привет, мирЯ");
    }

    #[test]
    fn test_sentencepiece_rejects_malformed_or_truncated_proto() {
        // Empty proto -> no vocabulary pieces
        assert!(SentencePieceTokenizer::from_proto_bytes(&[]).is_err());

        // Truncated varint (MSB set with no following byte)
        assert!(SentencePieceTokenizer::from_proto_bytes(&[0x80]).is_err());

        // Varint overflow (10 continuation bytes)
        assert!(SentencePieceTokenizer::from_proto_bytes(&[0x80; 11]).is_err());

        // Truncated length-delimited entry (field 1, wire type 2, claims 50 bytes, only 2 follow)
        assert!(SentencePieceTokenizer::from_proto_bytes(&[0x0A, 50, 0x01, 0x02]).is_err());
    }

    #[test]
    fn test_model_manifest_parses_v4_and_multilingual_schemas() {
        let v4_json = r#"{
            "model_id": "gigaam-v4",
            "architecture": "rnnt_dual_advance",
            "encoder_file": "v4_rnnt_encoder.onnx",
            "advance_file": "v4_rnnt_advance.onnx",
            "tokenizer_file": "v4_rnnt_e2e_tokenizer.model",
            "default_head": "e2e",
            "heads": {
                "e2e": { "index": 0, "blank_idx": 1024, "vocab_size": 1024, "tokenizer_file": "v4_rnnt_e2e_tokenizer.model" },
                "raw": { "index": 1, "blank_idx": 1024, "vocab_size": 1024, "tokenizer_file": "v4_rnnt_raw_tokenizer.model" }
            },
            "blank_idx": 1024,
            "language_conditioning": null,
            "mel_config": { "sample_rate": 16000, "n_fft": 320, "hop_length": 160, "n_mels": 64, "f_min": 0.0, "f_max": 8000.0 }
        }"#;

        let v4: ModelManifest = serde_json::from_str(v4_json).expect("v4 manifest should parse");
        assert_eq!(v4.model_id, "gigaam-v4");
        assert_eq!(v4.architecture, "rnnt_dual_advance");
        assert!(v4.language_conditioning.is_none());
        assert_eq!(v4.heads["e2e"].blank_idx, 1024);

        let mv2_json = r#"{
            "model_id": "gigaam-multilingual-v2",
            "architecture": "rnnt_dual_advance",
            "encoder_file": "multilingual_v2_rnnt_encoder.onnx",
            "advance_file": "multilingual_v2_rnnt_advance.onnx",
            "tokenizer_file": "multilingual_v2_rnnt_e2e_tokenizer.model",
            "default_head": "e2e",
            "heads": {
                "e2e": { "index": 0, "blank_idx": 4026, "vocab_size": 4026, "tokenizer_file": "multilingual_v2_rnnt_e2e_tokenizer.model" }
            },
            "language_conditioning": { "num_slots": 32, "auto_slot": 0, "default_slot": 0 }
        }"#;

        let mv2: ModelManifest = serde_json::from_str(mv2_json).expect("mv2 manifest should parse");
        assert_eq!(mv2.model_id, "gigaam-multilingual-v2");
        let lc = mv2
            .language_conditioning
            .expect("mv2 should have language_conditioning");
        assert_eq!(lc.num_slots, 32);
        assert_eq!(lc.auto_slot, 0);
        assert_eq!(mv2.heads["e2e"].blank_idx, 4026);
    }

    #[test]
    fn test_load_rejects_mismatched_manifest_model_id() {
        let dir = std::env::temp_dir().join(format!(
            "whisperflow_asr_mismatch_test_{}",
            std::process::id()
        ));
        let bundle_dir = dir.join(model_subdir(ModelId::GigaAmMultilingualV2));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&bundle_dir).unwrap();
        let manifest_json = r#"{
            "model_id": "gigaam-v4",
            "architecture": "rnnt_dual_advance",
            "encoder_file": "encoder.onnx",
            "advance_file": "advance.onnx",
            "tokenizer_file": "tokenizer.model"
        }"#;
        std::fs::write(bundle_dir.join("manifest.json"), manifest_json).unwrap();

        let err = AsrEngine::load(&dir, ModelId::GigaAmMultilingualV2)
            .err()
            .expect("mismatched manifest model_id must fail");
        assert!(
            matches!(
                err,
                AsrError::ModelIdMismatch { ref expected, ref actual }
                if expected == "gigaam-multilingual-v2" && actual == "gigaam-v4"
            ),
            "unexpected error: {err:?}"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_transcribe_empty_or_short_audio_returns_empty() {
        let mut engine = AsrEngine::stub_for_guard_test(ModelId::GigaAmV4);
        assert_eq!(engine.transcribe(&[]).unwrap(), "");
        assert_eq!(engine.transcribe(&vec![0.1_f32; 319]).unwrap(), "");
        assert_eq!(
            engine
                .transcribe(&vec![0.1_f32; MIN_AUDIO_SAMPLES - 1])
                .unwrap(),
            ""
        );
    }

    fn read_pcm16_wav_mono(path: &Path) -> Vec<f32> {
        let bytes = std::fs::read(path).expect("wav file should be readable");
        assert!(bytes.len() > 44 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WAVE");
        let mut offset = 12usize;
        while offset + 8 <= bytes.len() {
            let chunk_id = &bytes[offset..offset + 4];
            let chunk_size =
                u32::from_le_bytes(bytes[offset + 4..offset + 8].try_into().unwrap()) as usize;
            let data_start = offset + 8;
            if chunk_id == b"data" {
                let data_end = (data_start + chunk_size).min(bytes.len());
                return bytes[data_start..data_end]
                    .chunks_exact(2)
                    .map(|c| i16::from_le_bytes([c[0], c[1]]) as f32 / 32768.0)
                    .collect();
            }
            offset = data_start + chunk_size + (chunk_size % 2);
        }
        panic!("no data chunk found in WAV file");
    }

    #[test]
    #[ignore]
    fn test_live_gigaam_v4_and_multilingual_v2_hotswap() {
        let home = std::env::var("HOME").expect("HOME env var must be set");
        let models_dir = PathBuf::from(home)
            .join("Library")
            .join("Application Support")
            .join("WhisperFlow")
            .join("models");

        let wav_path =
            std::env::temp_dir().join(format!("whisperflow_smoke_{}.wav", std::process::id()));
        let status = Command::new("say")
            .args([
                "-v",
                "Milena",
                "Привет, это проверка распознавания речи.",
                "-o",
            ])
            .arg(&wav_path)
            .arg("--data-format=LEI16@16000")
            .status()
            .expect("failed to invoke macOS say");
        assert!(status.success(), "macOS say exited with non-zero status");

        let samples = read_pcm16_wav_mono(&wav_path);
        let _ = std::fs::remove_file(&wav_path);
        assert!(
            samples.len() > 16_000,
            "synthesized WAV too short: {} samples",
            samples.len()
        );

        let load_v4_start = Instant::now();
        let mut engine = AsrEngine::load(&models_dir, ModelId::GigaAmV4).expect("load gigaam-v4");
        let load_v4_ms = load_v4_start.elapsed().as_millis();
        assert_eq!(engine.active_model(), ModelId::GigaAmV4);

        let asr_v4_start = Instant::now();
        let text_v4 = engine.transcribe(&samples).expect("transcribe gigaam-v4");
        let asr_v4_ms = asr_v4_start.elapsed().as_millis();
        eprintln!("[live] gigaam-v4 load={load_v4_ms}ms asr={asr_v4_ms}ms text={text_v4:?}");
        assert!(!text_v4.trim().is_empty(), "gigaam-v4 returned empty text");
        assert!(
            text_v4
                .chars()
                .any(|c| ('А'..='я').contains(&c) || c == 'ё' || c == 'Ё'),
            "gigaam-v4 text should contain Cyrillic: {text_v4:?}"
        );

        // Hot-swap: explicitly drop v4 before loading multilingual-v2
        drop(engine);

        let load_mv2_start = Instant::now();
        let mut engine = AsrEngine::load(&models_dir, ModelId::GigaAmMultilingualV2)
            .expect("load gigaam-multilingual-v2");
        let load_mv2_ms = load_mv2_start.elapsed().as_millis();
        assert_eq!(engine.active_model(), ModelId::GigaAmMultilingualV2);

        let asr_mv2_start = Instant::now();
        let text_mv2 = engine
            .transcribe(&samples)
            .expect("transcribe gigaam-multilingual-v2");
        let asr_mv2_ms = asr_mv2_start.elapsed().as_millis();
        eprintln!(
            "[live] gigaam-multilingual-v2 load={load_mv2_ms}ms asr={asr_mv2_ms}ms text={text_mv2:?}"
        );
        assert!(
            !text_mv2.trim().is_empty(),
            "gigaam-multilingual-v2 returned empty text"
        );
        assert!(
            text_mv2
                .chars()
                .any(|c| ('А'..='я').contains(&c) || c == 'ё' || c == 'Ё'),
            "gigaam-multilingual-v2 text should contain Cyrillic: {text_mv2:?}"
        );
    }
}
