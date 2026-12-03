use std::f64::consts::PI;

use ndarray::Array2;
use rustfft::{num_complex::Complex, FftPlanner};

const LOG_CLAMP_MIN: f64 = 1e-9;
const LOG_CLAMP_MAX: f64 = 1e9;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MelConfig {
    pub sample_rate: usize,
    pub n_fft: usize,
    pub hop_length: usize,
    pub n_mels: usize,
    pub f_min: f32,
    pub f_max: f32,
}

impl Default for MelConfig {
    fn default() -> Self {
        Self {
            sample_rate: 16_000,
            n_fft: 320,
            hop_length: 160,
            n_mels: 64,
            f_min: 0.0,
            f_max: 8_000.0,
        }
    }
}

fn hz_to_mel_htk(hz: f64) -> f64 {
    2595.0 * (1.0 + hz / 700.0).log10()
}

fn mel_to_hz_htk(mel: f64) -> f64 {
    700.0 * (10.0_f64.powf(mel / 2595.0) - 1.0)
}

fn periodic_hann_window(n_fft: usize) -> Vec<f64> {
    (0..n_fft)
        .map(|n| {
            let phase = 2.0 * PI * (n as f64) / (n_fft as f64);
            0.5 - 0.5 * phase.cos()
        })
        .collect()
}

fn build_htk_mel_filterbank(cfg: &MelConfig) -> Vec<Vec<f64>> {
    let n_freqs = cfg.n_fft / 2 + 1;
    let nyquist = cfg.sample_rate as f64 / 2.0;

    let all_freqs: Vec<f64> = (0..n_freqs)
        .map(|k| {
            if n_freqs > 1 {
                (k as f64) * nyquist / ((n_freqs - 1) as f64)
            } else {
                0.0
            }
        })
        .collect();

    let m_min = hz_to_mel_htk(cfg.f_min as f64);
    let m_max = hz_to_mel_htk(cfg.f_max as f64);
    let n_pts = cfg.n_mels + 2;

    let f_pts: Vec<f64> = (0..n_pts)
        .map(|i| {
            let m = m_min + (m_max - m_min) * (i as f64) / ((n_pts - 1) as f64);
            mel_to_hz_htk(m)
        })
        .collect();

    let f_diff: Vec<f64> = f_pts.windows(2).map(|w| w[1] - w[0]).collect();

    let mut fb = vec![vec![0.0_f64; n_freqs]; cfg.n_mels];
    for m in 0..cfg.n_mels {
        let lower_diff = f_diff[m];
        let upper_diff = f_diff[m + 1];
        for (k, &freq) in all_freqs.iter().enumerate() {
            let down_slope = (freq - f_pts[m]) / lower_diff;
            let up_slope = (f_pts[m + 2] - freq) / upper_diff;
            fb[m][k] = down_slope.min(up_slope).max(0.0);
        }
    }

    fb
}

pub fn compute_log_mel(samples: &[f32], cfg: &MelConfig) -> Array2<f32> {
    if cfg.n_fft == 0 || cfg.hop_length == 0 || cfg.n_mels == 0 || samples.len() < cfg.n_fft {
        return Array2::zeros((cfg.n_mels, 0));
    }

    let num_frames = 1 + (samples.len() - cfg.n_fft) / cfg.hop_length;
    let n_freqs = cfg.n_fft / 2 + 1;
    let window = periodic_hann_window(cfg.n_fft);
    let filterbank = build_htk_mel_filterbank(cfg);

    let mut planner = FftPlanner::<f64>::new();
    let fft = planner.plan_fft_forward(cfg.n_fft);
    let mut buffer = vec![Complex::new(0.0_f64, 0.0_f64); cfg.n_fft];
    let mut scratch = vec![Complex::new(0.0_f64, 0.0_f64); fft.get_inplace_scratch_len()];
    let mut power = vec![0.0_f64; n_freqs];

    let mut mel = Array2::zeros((cfg.n_mels, num_frames));

    for frame_idx in 0..num_frames {
        let start = frame_idx * cfg.hop_length;
        let frame = &samples[start..start + cfg.n_fft];

        for i in 0..cfg.n_fft {
            buffer[i] = Complex::new((frame[i] as f64) * window[i], 0.0);
        }

        fft.process_with_scratch(&mut buffer, &mut scratch);

        for k in 0..n_freqs {
            power[k] = buffer[k].norm_sqr();
        }

        for (m, weights) in filterbank.iter().enumerate() {
            let energy: f64 = weights.iter().zip(&power).map(|(&w, &p)| w * p).sum();
            mel[[m, frame_idx]] = energy.clamp(LOG_CLAMP_MIN, LOG_CLAMP_MAX).ln() as f32;
        }
    }

    mel
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use serde::Deserialize;

    use super::*;

    #[derive(Deserialize)]
    struct ReferenceMelConfig {
        sample_rate: usize,
        n_fft: usize,
        hop_length: usize,
        n_mels: usize,
        f_min: f32,
        f_max: f32,
    }

    #[derive(Deserialize)]
    struct MelReferenceFixture {
        mel_config: ReferenceMelConfig,
        mel_shape: [usize; 2],
        samples: Vec<f32>,
        mel: Vec<Vec<f32>>,
    }

    #[test]
    fn test_mel_matches_gigaam_reference() {
        let fixture_path =
            PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/mel_reference.json");
        let raw = std::fs::read_to_string(&fixture_path)
            .expect("mel_reference.json fixture should be readable");
        let fixture: MelReferenceFixture =
            serde_json::from_str(&raw).expect("mel_reference.json should parse");

        let cfg = MelConfig {
            sample_rate: fixture.mel_config.sample_rate,
            n_fft: fixture.mel_config.n_fft,
            hop_length: fixture.mel_config.hop_length,
            n_mels: fixture.mel_config.n_mels,
            f_min: fixture.mel_config.f_min,
            f_max: fixture.mel_config.f_max,
        };

        let got = compute_log_mel(&fixture.samples, &cfg);
        assert_eq!(got.shape(), &fixture.mel_shape);
        assert_eq!(got.shape(), &[64, 99]);

        let mut max_all_diff = 0.0_f32;
        let mut max_active_diff = 0.0_f32;
        let mut sum_diff = 0.0_f64;
        let mut count = 0_usize;
        let mut active_count = 0_usize;

        for (m, row) in fixture.mel.iter().enumerate() {
            for (t, &expected) in row.iter().enumerate() {
                let diff = (got[[m, t]] - expected).abs();
                if diff > max_all_diff {
                    max_all_diff = diff;
                }
                if expected > -13.0 {
                    active_count += 1;
                    if diff > max_active_diff {
                        max_active_diff = diff;
                    }
                }
                sum_diff += diff as f64;
                count += 1;
            }
        }

        let mean_diff = sum_diff / (count as f64);
        assert!(
            active_count > 2_000,
            "unexpectedly few active bins: {active_count}"
        );
        // Active bins (> -13.0, i.e. > 87 dB below the 440 Hz carrier peak) match to < 1e-3.
        assert!(
            max_active_diff < 1e-3,
            "max active-bin abs diff {max_active_diff} exceeded 1e-3"
        );
        assert!(mean_diff < 1e-3, "mean abs diff {mean_diff} exceeded 1e-3");
        // Pure-sine float32 STFT noise floor (~1e-9, -120 dB below peak) in PyTorch differs
        // from exact f64 FFT by ~0.051 in log space (identical to numpy f64 rfft).
        assert!(
            max_all_diff < 0.06,
            "global max abs diff {max_all_diff} exceeded 0.06"
        );
    }

    #[test]
    fn test_mel_short_input_returns_zero_frames() {
        let cfg = MelConfig::default();
        let got = compute_log_mel(&[0.0_f32; 100], &cfg);
        assert_eq!(got.shape(), &[cfg.n_mels, 0]);
    }
}
