use std::f64::consts::PI;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{FromSample, Sample, SampleFormat};
use rustfft::{num_complex::Complex, FftPlanner};
use thiserror::Error;
use tokio::sync::mpsc;

pub const TARGET_SAMPLE_RATE: u32 = 16_000;
pub const VOICE_BAND_COUNT: usize = 7;

const LEVEL_EMIT_INTERVAL: Duration = Duration::from_millis(33);
const SPECTRUM_FFT_SIZE: usize = 512;
const BAND_ATTACK: f32 = 0.42;
const BAND_RELEASE: f32 = 0.18;
const METER_SILENCE_RMS: f32 = 0.003;
const BAND_FLOOR_DB: f32 = -54.0;
const BAND_RANGE_DB: f32 = 26.0;
const BAND_DEADZONE: f32 = 0.04;
const VOICE_BAND_EDGES_HZ: [(f32, f32); VOICE_BAND_COUNT] = [
    (80.0, 180.0),
    (180.0, 350.0),
    (350.0, 650.0),
    (650.0, 1150.0),
    (1150.0, 2000.0),
    (2000.0, 3200.0),
    (3200.0, 5500.0),
];
const MIN_UTTERANCE_SECS: f32 = 0.2;
const SILENCE_RMS_THRESHOLD: f32 = 1e-4;
const SPEECH_WINDOW_RMS_THRESHOLD: f32 = 0.006;
const START_SOUND_LEAD_IGNORE_MS: usize = 150;
const SINC_RADIUS: f64 = 8.0;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AudioMeter {
    pub rms: f32,
    pub bands: [f32; VOICE_BAND_COUNT],
}

#[derive(Debug, Error)]
pub enum AudioError {
    #[error("no default audio input device available")]
    NoInputDevice,
    #[error("failed to query default input config: {0}")]
    DefaultConfig(#[from] cpal::DefaultStreamConfigError),
    #[error("unsupported input sample format: {0:?}")]
    UnsupportedSampleFormat(SampleFormat),
    #[error("failed to build input stream: {0}")]
    BuildStream(#[from] cpal::BuildStreamError),
    #[error("failed to start input stream: {0}")]
    PlayStream(#[from] cpal::PlayStreamError),
}

pub type Result<T> = std::result::Result<T, AudioError>;

fn downmix_to_mono(samples: &[f32], channels: usize) -> Vec<f32> {
    if channels == 1 {
        return samples.to_vec();
    }
    let inv_ch = 1.0_f32 / (channels as f32);
    samples
        .chunks_exact(channels)
        .map(|frame| frame.iter().copied().sum::<f32>() * inv_ch)
        .collect()
}

pub fn downmix_and_resample(
    samples: &[f32],
    channels: usize,
    src_rate: u32,
    dst_rate: u32,
) -> Vec<f32> {
    if samples.is_empty() || channels == 0 || src_rate == 0 || dst_rate == 0 {
        return Vec::new();
    }

    let mono = downmix_to_mono(samples, channels);
    if mono.is_empty() || src_rate == dst_rate {
        return mono;
    }

    let ratio = (dst_rate as f64) / (src_rate as f64);
    let out_len = ((mono.len() as f64) * ratio).round() as usize;
    if out_len == 0 {
        return Vec::new();
    }

    let cutoff = ratio.min(1.0);
    let half_width = (SINC_RADIUS / cutoff).ceil() as isize;
    let last_idx = (mono.len() - 1) as isize;

    let mut out = Vec::with_capacity(out_len);
    for i in 0..out_len {
        let src_pos = (i as f64) / ratio;
        let center = src_pos.floor() as isize;
        let start = (center - half_width).max(0);
        let end = (center + half_width).min(last_idx);

        let mut acc = 0.0_f64;
        let mut weight_sum = 0.0_f64;

        for j in start..=end {
            let delta = (j as f64) - src_pos;
            let x = delta * cutoff;
            let sinc = if x.abs() < 1e-12 {
                1.0
            } else {
                let px = PI * x;
                px.sin() / px
            };
            let u = delta / (half_width as f64);
            let window = 0.5 * (1.0 + (PI * u).cos());
            let weight = sinc * window;
            acc += (mono[j as usize] as f64) * weight;
            weight_sum += weight;
        }

        let value = if weight_sum.abs() > 1e-12 {
            (acc / weight_sum) as f32
        } else {
            0.0
        };
        out.push(value);
    }

    out
}

pub fn rms_level(samples: &[f32]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    let sum_sq: f64 = samples
        .iter()
        .map(|&s| {
            let v = s as f64;
            v * v
        })
        .sum();
    (sum_sq / (samples.len() as f64)).sqrt() as f32
}

pub fn has_speech(samples: &[f32], sample_rate: usize) -> bool {
    if samples.is_empty() || sample_rate == 0 {
        return false;
    }

    let min_samples = ((sample_rate as f32) * MIN_UTTERANCE_SECS) as usize;
    if samples.len() < min_samples {
        return false;
    }

    // Ignore the leading ~150 ms so the start-chime played from speakers does not trigger speech.
    let lead_skip = (sample_rate * START_SOUND_LEAD_IGNORE_MS) / 1000;
    let body = if samples.len() > lead_skip + (sample_rate / 10) {
        &samples[lead_skip..]
    } else {
        samples
    };

    let win = (sample_rate / 10).max(1);
    let step = (win / 2).max(1);
    let mut pos = 0;
    while pos < body.len() {
        let end = (pos + win).min(body.len());
        if rms_level(&body[pos..end]) >= SPEECH_WINDOW_RMS_THRESHOLD {
            return true;
        }
        if end == body.len() {
            break;
        }
        pos += step;
    }
    false
}

pub fn compute_voice_bands(samples: &[f32], sample_rate: u32) -> [f32; VOICE_BAND_COUNT] {
    if samples.is_empty() || sample_rate == 0 {
        return [0.0; VOICE_BAND_COUNT];
    }

    let n = SPECTRUM_FFT_SIZE;
    let slice = if samples.len() > n {
        &samples[samples.len() - n..]
    } else {
        samples
    };

    let mut buffer = vec![Complex::new(0.0_f32, 0.0_f32); n];
    for (i, &s) in slice.iter().enumerate() {
        let w = 0.5 - 0.5 * (2.0 * std::f32::consts::PI * (i as f32) / (n as f32)).cos();
        buffer[i].re = s * w;
    }

    let mut planner = FftPlanner::<f32>::new();
    let fft = planner.plan_fft_forward(n);
    fft.process(&mut buffer);

    let bin_hz = (sample_rate as f32) / (n as f32);
    let nyquist_bin = n / 2;
    let norm = 2.0 / (n as f32);
    let mut bands = [0.0_f32; VOICE_BAND_COUNT];

    for (idx, &(f_lo, f_hi)) in VOICE_BAND_EDGES_HZ.iter().enumerate() {
        let lo_bin = ((f_lo / bin_hz).floor() as usize).clamp(1, nyquist_bin);
        let hi_bin = ((f_hi / bin_hz).ceil() as usize).clamp(lo_bin, nyquist_bin);

        let mut energy = 0.0_f32;
        let mut count = 0usize;
        for c in &buffer[lo_bin..=hi_bin] {
            let mag = (c.re * c.re + c.im * c.im).sqrt() * norm;
            energy += mag * mag;
            count += 1;
        }
        let band_rms = if count > 0 {
            (energy / (count as f32)).sqrt()
        } else {
            0.0
        };
        let db = 20.0 * (band_rms + 1e-6_f32).log10();
        let raw_norm = ((db - BAND_FLOOR_DB) / BAND_RANGE_DB).clamp(0.0, 1.0);
        bands[idx] = if raw_norm < BAND_DEADZONE {
            0.0
        } else {
            ((raw_norm - BAND_DEADZONE) / (1.0 - BAND_DEADZONE)).powf(0.85)
        };
    }

    bands
}

fn find_quietest_split(
    samples: &[f32],
    search_start: usize,
    search_end: usize,
    sample_rate: usize,
) -> usize {
    let win_len = (sample_rate / 10).max(1);
    let step = (sample_rate / 50).max(1);

    if search_end <= search_start + win_len {
        return search_end;
    }

    let mut windows: Vec<(usize, f32)> = Vec::new();
    let mut pos = search_start;
    let mut min_rms = f32::INFINITY;

    while pos + win_len <= search_end {
        let rms = rms_level(&samples[pos..pos + win_len]);
        if rms < min_rms {
            min_rms = rms;
        }
        windows.push((pos + win_len / 2, rms));
        pos += step;
    }

    if windows.is_empty() {
        return search_end;
    }

    // Prefer the midpoint of the longest contiguous near-minimum run so splits
    // land cleanly in the center of a silence gap rather than on its leading edge.
    let tolerance = (min_rms * 1.1).max(min_rms + 1e-5);
    let mut best_run: (usize, usize) = (0, 0);
    let mut cur_start: Option<usize> = None;

    for (idx, &(_, rms)) in windows.iter().enumerate() {
        if rms <= tolerance {
            if cur_start.is_none() {
                cur_start = Some(idx);
            }
        } else if let Some(s) = cur_start.take() {
            if idx - s > best_run.1 - best_run.0 {
                best_run = (s, idx);
            }
        }
    }
    if let Some(s) = cur_start {
        if windows.len() - s > best_run.1 - best_run.0 {
            best_run = (s, windows.len());
        }
    }

    let mid_idx = (best_run.0 + best_run.1.saturating_sub(1)) / 2;
    windows[mid_idx].0
}

pub fn split_long_utterance(
    samples: &[f32],
    sample_rate: usize,
    max_chunk_secs: f32,
) -> Vec<Vec<f32>> {
    if samples.is_empty() || sample_rate == 0 || max_chunk_secs <= 0.0 {
        return Vec::new();
    }

    let min_samples = (MIN_UTTERANCE_SECS * (sample_rate as f32)).round() as usize;
    if samples.len() < min_samples || rms_level(samples) < SILENCE_RMS_THRESHOLD {
        return Vec::new();
    }

    let max_chunk_samples = ((max_chunk_secs * (sample_rate as f32)).round() as usize).max(1);
    if samples.len() <= max_chunk_samples {
        return vec![samples.to_vec()];
    }

    let mut chunks = Vec::new();
    let mut start = 0;

    while samples.len() - start > max_chunk_samples {
        let search_start = start + max_chunk_samples / 2;
        let search_end = start + max_chunk_samples;
        let split_idx = find_quietest_split(samples, search_start, search_end, sample_rate)
            .clamp(start + 1, search_end);
        chunks.push(samples[start..split_idx].to_vec());
        start = split_idx;
    }

    if start < samples.len() {
        chunks.push(samples[start..].to_vec());
    }

    chunks
}

pub struct AudioRecorder {
    stream: cpal::Stream,
    buffer: Arc<Mutex<Vec<f32>>>,
    src_rate: u32,
}

impl AudioRecorder {
    pub fn start(level_tx: mpsc::Sender<AudioMeter>) -> Result<Self> {
        let host = cpal::default_host();
        let device = host
            .default_input_device()
            .ok_or(AudioError::NoInputDevice)?;
        let supported = device.default_input_config()?;
        let sample_format = supported.sample_format();
        let config: cpal::StreamConfig = supported.into();
        let channels = config.channels as usize;
        let src_rate = config.sample_rate.0;

        let buffer = Arc::new(Mutex::new(Vec::<f32>::with_capacity(
            (src_rate as usize) * 10,
        )));

        let stream = match sample_format {
            SampleFormat::F32 => build_input_stream::<f32>(
                &device,
                &config,
                channels,
                Arc::clone(&buffer),
                level_tx,
            )?,
            SampleFormat::I16 => build_input_stream::<i16>(
                &device,
                &config,
                channels,
                Arc::clone(&buffer),
                level_tx,
            )?,
            SampleFormat::U16 => build_input_stream::<u16>(
                &device,
                &config,
                channels,
                Arc::clone(&buffer),
                level_tx,
            )?,
            SampleFormat::I32 => build_input_stream::<i32>(
                &device,
                &config,
                channels,
                Arc::clone(&buffer),
                level_tx,
            )?,
            other => return Err(AudioError::UnsupportedSampleFormat(other)),
        };

        stream.play()?;

        Ok(Self {
            stream,
            buffer,
            src_rate,
        })
    }

    pub fn stop(self) -> Vec<f32> {
        drop(self.stream);
        let mono = {
            let mut guard = self
                .buffer
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            std::mem::take(&mut *guard)
        };
        downmix_and_resample(&mono, 1, self.src_rate, TARGET_SAMPLE_RATE)
    }

    pub fn cancel(self) {
        drop(self.stream);
        let mut guard = self
            .buffer
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        guard.clear();
    }
}

fn build_input_stream<T>(
    device: &cpal::Device,
    config: &cpal::StreamConfig,
    channels: usize,
    buffer: Arc<Mutex<Vec<f32>>>,
    level_tx: mpsc::Sender<AudioMeter>,
) -> Result<cpal::Stream>
where
    T: Sample + cpal::SizedSample,
    f32: FromSample<T>,
{
    let channels = channels.max(1);
    let sample_rate = config.sample_rate.0;
    let inv_ch = 1.0_f32 / (channels as f32);
    let mut last_emit = Instant::now()
        .checked_sub(LEVEL_EMIT_INTERVAL)
        .unwrap_or_else(Instant::now);
    let mut smoothed_bands = [0.0_f32; VOICE_BAND_COUNT];
    let mut ring = Vec::<f32>::with_capacity(SPECTRUM_FFT_SIZE * 2);

    let err_fn = |err| {
        tracing::error!(error = %err, "audio input stream error");
    };

    let stream = device.build_input_stream(
        config,
        move |data: &[T], _: &cpal::InputCallbackInfo| {
            let frame_count = data.len() / channels;
            if frame_count == 0 {
                return;
            }

            let mut mono_chunk = Vec::with_capacity(frame_count);
            for frame in data.chunks_exact(channels) {
                let sum: f32 = frame.iter().map(|&s| f32::from_sample(s)).sum();
                mono_chunk.push(sum * inv_ch);
            }

            ring.extend_from_slice(&mono_chunk);
            if ring.len() > SPECTRUM_FFT_SIZE {
                let drop_n = ring.len() - SPECTRUM_FFT_SIZE;
                ring.drain(0..drop_n);
            }

            if last_emit.elapsed() >= LEVEL_EMIT_INTERVAL {
                let rms = rms_level(&mono_chunk);
                let raw_bands = if rms < METER_SILENCE_RMS {
                    [0.0_f32; VOICE_BAND_COUNT]
                } else {
                    compute_voice_bands(&ring, sample_rate)
                };
                for (smooth, &raw) in smoothed_bands.iter_mut().zip(raw_bands.iter()) {
                    let alpha = if raw > *smooth {
                        BAND_ATTACK
                    } else {
                        BAND_RELEASE
                    };
                    *smooth += alpha * (raw - *smooth);
                    if *smooth < 0.01 {
                        *smooth = 0.0;
                    }
                }
                let _ = level_tx.try_send(AudioMeter {
                    rms: if rms < METER_SILENCE_RMS { 0.0 } else { rms },
                    bands: smoothed_bands,
                });
                last_emit = Instant::now();
            }

            let mut guard = buffer
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            guard.extend_from_slice(&mono_chunk);
        },
        err_fn,
        None,
    )?;

    Ok(stream)
}

#[cfg(test)]
mod tests {
    use std::f32::consts::PI;

    use super::*;

    #[test]
    fn test_downmix_stereo_48k_to_mono_16k() {
        let src_rate = 48_000_u32;
        let dst_rate = 16_000_u32;
        let frames = src_rate as usize; // 1.0 s
        let freq = 440.0_f32;
        let left_amp = 0.6_f32;
        let right_amp = 0.2_f32;
        let expected_amp = (left_amp + right_amp) * 0.5;

        let mut stereo = Vec::with_capacity(frames * 2);
        for i in 0..frames {
            let phase = 2.0 * PI * freq * (i as f32) / (src_rate as f32);
            let s = phase.sin();
            stereo.push(left_amp * s);
            stereo.push(right_amp * s);
        }

        let mono_16k = downmix_and_resample(&stereo, 2, src_rate, dst_rate);
        assert_eq!(mono_16k.len(), dst_rate as usize);

        let interior = &mono_16k[64..mono_16k.len() - 64];
        let peak = interior.iter().fold(0.0_f32, |acc, &x| acc.max(x.abs()));
        assert!(
            (peak - expected_amp).abs() < 0.02,
            "expected peak ~{expected_amp}, got {peak}"
        );

        let rms = rms_level(interior);
        let expected_rms = expected_amp / 2.0_f32.sqrt();
        assert!(
            (rms - expected_rms).abs() < 0.02,
            "expected rms ~{expected_rms}, got {rms}"
        );
    }

    #[test]
    fn test_short_or_silent_utterance_returns_single_or_empty() {
        let sample_rate = 16_000_usize;

        assert!(split_long_utterance(&[], sample_rate, 25.0).is_empty());

        let short_samples = vec![0.3_f32; 1_600]; // 0.1 s
        assert!(split_long_utterance(&short_samples, sample_rate, 25.0).is_empty());

        let silent = vec![0.0_f32; sample_rate * 2];
        assert!(split_long_utterance(&silent, sample_rate, 25.0).is_empty());

        let speech: Vec<f32> = (0..sample_rate)
            .map(|i| 0.4 * (2.0 * PI * 300.0 * i as f32 / sample_rate as f32).sin())
            .collect();
        let chunks = split_long_utterance(&speech, sample_rate, 25.0);
        assert_eq!(chunks.len(), 1);
        assert_eq!(chunks[0].len(), speech.len());
    }

    #[test]
    fn test_split_long_utterance_splits_at_silence() {
        let sample_rate = 16_000_usize;
        let total_secs = 40_usize;
        let total_samples = sample_rate * total_secs;

        let mut samples = Vec::with_capacity(total_samples);
        let silence_start = 20 * sample_rate;
        let silence_end = silence_start + sample_rate / 2; // 0.5 s gap at 20.0..20.5 s

        for i in 0..total_samples {
            if (silence_start..silence_end).contains(&i) {
                samples.push(0.0);
            } else {
                let s = 0.5 * (2.0 * PI * 300.0 * i as f32 / sample_rate as f32).sin();
                samples.push(s);
            }
        }

        let max_chunk_secs = 25.0_f32;
        let max_chunk_samples = (max_chunk_secs * sample_rate as f32) as usize;
        let chunks = split_long_utterance(&samples, sample_rate, max_chunk_secs);

        assert_eq!(chunks.len(), 2, "expected 2 chunks, got {}", chunks.len());
        for chunk in &chunks {
            assert!(
                chunk.len() <= max_chunk_samples,
                "chunk length {} exceeded max {}",
                chunk.len(),
                max_chunk_samples
            );
        }

        let split_point = chunks[0].len();
        assert!(
            split_point >= silence_start && split_point <= silence_end,
            "expected split point in silence gap [{silence_start}..{silence_end}], got {split_point}"
        );
        assert_eq!(chunks[0].len() + chunks[1].len(), total_samples);
    }

    #[test]
    fn test_downmix_44100_to_16000_and_rms_edges() {
        assert_eq!(rms_level(&[]), 0.0);
        assert!((rms_level(&[0.5, -0.5, 0.5, -0.5]) - 0.5).abs() < 1e-6);

        let src_rate = 44_100_u32;
        let dst_rate = 16_000_u32;
        let frames = src_rate as usize;
        let mut stereo = Vec::with_capacity(frames * 2);
        for i in 0..frames {
            let s = 0.5 * (2.0 * PI * 440.0 * (i as f32) / (src_rate as f32)).sin();
            stereo.push(s);
            stereo.push(s);
        }

        let mono_16k = downmix_and_resample(&stereo, 2, src_rate, dst_rate);
        assert_eq!(mono_16k.len(), dst_rate as usize);
        let interior = &mono_16k[64..mono_16k.len() - 64];
        let peak = interior.iter().fold(0.0_f32, |acc, &x| acc.max(x.abs()));
        assert!((peak - 0.5).abs() < 0.02, "expected peak ~0.5, got {peak}");
    }
}
