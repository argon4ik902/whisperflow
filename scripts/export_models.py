#!/usr/bin/env python3
# /// script
# requires-python = ">=3.11,<3.14"
# dependencies = [
#   "gigaam @ git+https://github.com/salute-developers/GigaAM.git",
#   "torch>=2.6",
#   "torchaudio>=2.6",
#   "onnx==1.19.*",
#   "onnxruntime==1.23.*",
#   "numpy==2.*",
#   "soundfile",
#   "sentencepiece",
#   "omegaconf==2.3.*",
#   "hydra-core==1.3.*",
#   "tqdm",
# ]
# ///
"""Export GigaAM models to ONNX bundles with manifest.json and mel parity fixture."""

from __future__ import annotations

import argparse
import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

import gigaam
import numpy as np
import onnx
import onnxruntime as ort
from onnx.external_data_helper import _get_all_tensors
from onnxruntime.quantization import QuantType, quantize_dynamic
import soundfile as sf
import torch
from gigaam.onnx_utils import infer_onnx, load_onnx
from omegaconf import OmegaConf

MODEL_MAP: dict[str, str] = {
    "gigaam-v4": "v4_rnnt",
    "gigaam-multilingual-v2": "multilingual_v2_rnnt",
}

DEFAULT_OUT_DIR = Path.home() / "Library" / "Application Support" / "WhisperFlow" / "models"


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def consolidate_external_data(onnx_path: Path) -> None:
    """If an ONNX graph references scattered external tensor files, pack them into one .onnx.data file."""
    meta = onnx.load(str(onnx_path), load_external_data=False)
    old_locations: set[str] = set()
    for tensor in _get_all_tensors(meta):
        for entry in tensor.external_data:
            if entry.key == "location":
                old_locations.add(entry.value)
    if not old_locations:
        return

    data_filename = f"{onnx_path.name}.data"
    if old_locations == {data_filename}:
        return

    full_model = onnx.load(str(onnx_path), load_external_data=True)
    tmp_path = onnx_path.with_suffix(".onnx.tmp")
    tmp_data = onnx_path.parent / data_filename
    if tmp_data.exists():
        tmp_data.unlink()
    onnx.save_model(
        full_model,
        str(tmp_path),
        save_as_external_data=True,
        all_tensors_to_one_file=True,
        location=data_filename,
        size_threshold=1024,
    )
    del full_model
    for rel in old_locations:
        old_file = onnx_path.parent / rel
        if old_file.is_file() and old_file.name != data_filename:
            old_file.unlink()
    tmp_path.replace(onnx_path)
    print(f"  [onnx] Consolidated {len(old_locations)} external files -> {data_filename}")


def quantize_encoder_int8(onnx_path: Path) -> None:
    """Dynamically quantize MatMul/Gemm weights of an encoder ONNX graph to QUInt8."""
    before_mb = (
        onnx_path.stat().st_size
        + (
            (onnx_path.parent / f"{onnx_path.name}.data").stat().st_size
            if (onnx_path.parent / f"{onnx_path.name}.data").is_file()
            else 0
        )
    ) / (1024 * 1024)
    tmp_out = onnx_path.with_suffix(".int8.onnx")
    quantize_dynamic(
        model_input=str(onnx_path),
        model_output=str(tmp_out),
        weight_type=QuantType.QUInt8,
        op_types_to_quantize=["MatMul", "Gemm"],
        use_external_data_format=False,
    )
    data_sidecar = onnx_path.parent / f"{onnx_path.name}.data"
    if data_sidecar.is_file():
        data_sidecar.unlink()
    tmp_out.replace(onnx_path)
    after_mb = onnx_path.stat().st_size / (1024 * 1024)
    print(f"  [quant] {onnx_path.name}: {before_mb:.1f} MB -> {after_mb:.1f} MB (INT8 MatMul/Gemm)")


def quantize_existing_bundle(model_id: str, out_dir: Path) -> None:
    """Quantize an already-exported bundle's encoder in-place and refresh manifest.json hashes."""
    bundle_dir = out_dir / model_id
    manifest_path = bundle_dir / "manifest.json"
    if not manifest_path.is_file():
        raise FileNotFoundError(f"Missing manifest: {manifest_path}")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    encoder_file = manifest["encoder_file"]
    encoder_path = bundle_dir / encoder_file
    if not encoder_path.is_file():
        raise FileNotFoundError(f"Missing encoder: {encoder_path}")

    print(f"\n=== Quantizing existing {model_id} in {bundle_dir} ===")
    quantize_encoder_int8(encoder_path)
    manifest["quantization"] = "int8"
    manifest["files_sha256"] = {
        p.name: sha256_file(p)
        for p in sorted(bundle_dir.iterdir())
        if p.is_file() and p.name != "manifest.json"
    }
    manifest_path.write_text(
        json.dumps(manifest, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    print(f"  [manifest] Updated {manifest_path} ({len(manifest['files_sha256'])} files)")


def introspect_onnx(path: Path) -> dict[str, Any]:
    opts = ort.SessionOptions()
    opts.log_severity_level = 3
    sess = ort.InferenceSession(
        str(path),
        providers=["CPUExecutionProvider"],
        sess_options=opts,
    )
    return {
        "inputs": [
            {"name": inp.name, "shape": list(inp.shape), "type": inp.type}
            for inp in sess.get_inputs()
        ],
        "outputs": [
            {"name": out.name, "shape": list(out.shape), "type": out.type}
            for out in sess.get_outputs()
        ],
    }


def extract_mel_config(model: Any) -> dict[str, Any]:
    prep = model.preprocessor
    mel_transform = prep.featurizer[0]
    cfg_prep = OmegaConf.to_container(model.cfg.preprocessor, resolve=True)
    f_min = float(mel_transform.f_min)
    f_max = (
        float(mel_transform.f_max)
        if mel_transform.f_max is not None
        else float(mel_transform.sample_rate) / 2.0
    )
    return {
        "sample_rate": int(mel_transform.sample_rate),
        "n_fft": int(mel_transform.n_fft),
        "win_length": int(mel_transform.win_length),
        "hop_length": int(mel_transform.hop_length),
        "n_mels": int(mel_transform.n_mels),
        "f_min": f_min,
        "f_max": f_max,
        "center": bool(prep.center),
        "mel_scale": str(mel_transform.mel_scale.mel_scale),
        "mel_norm": mel_transform.mel_scale.norm,
        "power": float(mel_transform.spectrogram.power),
        "pad_mode": str(mel_transform.spectrogram.pad_mode),
        "window": "hann",
        "log_clamp_min": 1e-9,
        "log_clamp_max": 1e9,
        "raw_cfg": cfg_prep,
    }


def generate_smoke_wav(out_path: Path) -> Path:
    """Synthesize a short 16 kHz mono Russian speech WAV using macOS `say`."""
    if shutil.which("say") is None:
        raise RuntimeError("macOS `say` utility not found for smoke test audio generation")
    cmd = [
        "say",
        "-v",
        "Milena",
        "Привет, это проверка распознавания речи.",
        "-o",
        str(out_path),
        "--data-format=LEI16@16000",
    ]
    subprocess.run(cmd, check=True, capture_output=True)
    return out_path


def emit_mel_fixture(model: Any, fixture_path: Path) -> dict[str, Any]:
    mel_cfg = extract_mel_config(model)
    sr = mel_cfg["sample_rate"]
    t = np.arange(sr, dtype=np.float32) / float(sr)
    samples = (0.5 * np.sin(2.0 * np.pi * 440.0 * t)).astype(np.float32)

    wav = torch.from_numpy(samples).unsqueeze(0)
    length = torch.tensor([len(samples)], dtype=torch.long)
    with torch.inference_mode():
        mel_tensor, out_len = model.preprocessor(wav, length)
    mel_np = mel_tensor[0].cpu().numpy().astype(np.float32)

    fixture = {
        "signal": "1s 440Hz sine wave, amplitude 0.5, float32",
        "mel_config": {k: v for k, v in mel_cfg.items() if k != "raw_cfg"},
        "out_len": int(out_len[0].item()),
        "mel_shape": list(mel_np.shape),
        "samples": [float(x) for x in samples.tolist()],
        "mel": [[float(x) for x in row] for row in mel_np.tolist()],
    }
    fixture_path.parent.mkdir(parents=True, exist_ok=True)
    fixture_path.write_text(json.dumps(fixture, indent=2) + "\n", encoding="utf-8")
    print(f"[mel-fixture] Wrote {fixture_path} (mel_shape={fixture['mel_shape']}, out_len={fixture['out_len']})")
    return fixture


def export_one_model(
    model_id: str,
    gigaam_name: str,
    out_dir: Path,
    smoke_wav: Path | None,
    quantize: str = "int8",
) -> tuple[Any, dict[str, Any]]:
    bundle_dir = out_dir / model_id
    if bundle_dir.exists():
        shutil.rmtree(bundle_dir)
    bundle_dir.mkdir(parents=True, exist_ok=True)

    print(f"\n=== Exporting {model_id} ({gigaam_name}) -> {bundle_dir} ===")
    model = gigaam.load_model(gigaam_name, device="cpu", fp16_encoder=False)
    model.eval()

    mel_cfg = extract_mel_config(model)
    model.to_onnx(str(bundle_dir))

    onnx_files = sorted(bundle_dir.glob("*.onnx"))
    if not onnx_files:
        raise RuntimeError(f"No .onnx files exported for {model_id} in {bundle_dir}")

    tensors: dict[str, Any] = {}
    for onnx_path in onnx_files:
        consolidate_external_data(onnx_path)
        if quantize == "int8" and onnx_path.name.endswith("_encoder.onnx"):
            quantize_encoder_int8(onnx_path)
        info = introspect_onnx(onnx_path)
        tensors[onnx_path.name] = info
        print(f"  [onnx] {onnx_path.name}")
        for inp in info["inputs"]:
            print(f"    in : {inp['name']} {inp['shape']} ({inp['type']})")
        for out in info["outputs"]:
            print(f"    out: {out['name']} {out['shape']} ({out['type']})")

    encoder_file = f"{gigaam_name}_encoder.onnx"
    advance_path = bundle_dir / f"{gigaam_name}_advance.onnx"
    decoder_path = bundle_dir / f"{gigaam_name}_decoder.onnx"
    joint_path = bundle_dir / f"{gigaam_name}_joint.onnx"

    is_dual = hasattr(model, "heads")
    if is_dual and advance_path.is_file():
        architecture = "rnnt_dual_advance"
        advance_file: str | None = advance_path.name
        decoder_file: str | None = None
        joint_file: str | None = None
        head_names = list(model.heads.keys())
        default_head = "e2e" if "e2e" in head_names else head_names[0]
        heads_meta: dict[str, Any] = {}
        tokenizers_meta: dict[str, str] = {}
        for h_idx, h_name in enumerate(head_names):
            h_cfg = model.cfg.heads[h_name]
            dec_obj = model.decodings[h_name]
            tok_name = f"{gigaam_name}_{h_name}_tokenizer.model"
            tokenizers_meta[h_name] = tok_name
            heads_meta[h_name] = {
                "index": h_idx,
                "blank_idx": int(dec_obj.blank_id),
                "vocab_size": int(len(dec_obj.tokenizer)),
                "pred_rnn_layers": int(h_cfg.decoder.pred_rnn_layers),
                "pred_hidden": int(h_cfg.decoder.pred_hidden),
                "joint_hidden": int(h_cfg.joint.joint_hidden),
                "tokenizer_file": tok_name,
            }
        primary = heads_meta[default_head]
        blank_idx = primary["blank_idx"]
        pred_rnn_layers = primary["pred_rnn_layers"]
        pred_hidden = primary["pred_hidden"]
        tokenizer_file = primary["tokenizer_file"]
    elif decoder_path.is_file() and joint_path.is_file():
        architecture = "rnnt"
        advance_file = None
        decoder_file = decoder_path.name
        joint_file = joint_path.name
        head_names = ["head"]
        default_head = "head"
        blank_idx = int(model.decoding.blank_id)
        pred_rnn_layers = int(model.cfg.head.decoder.pred_rnn_layers)
        pred_hidden = int(model.cfg.head.decoder.pred_hidden)
        tok_files = sorted(bundle_dir.glob("*.model"))
        tokenizer_file = tok_files[0].name if tok_files else ""
        heads_meta = {
            "head": {
                "index": 0,
                "blank_idx": blank_idx,
                "pred_rnn_layers": pred_rnn_layers,
                "pred_hidden": pred_hidden,
                "tokenizer_file": tokenizer_file,
            }
        }
        tokenizers_meta = {"head": tokenizer_file}
    else:
        raise RuntimeError(
            f"Unexpected ONNX export layout for {model_id}: {[p.name for p in onnx_files]}"
        )

    lang_cond_cfg = model.cfg.get("language_conditioning")
    lang_conditioning: dict[str, Any] | None = None
    if lang_cond_cfg is not None:
        lang_conditioning = OmegaConf.to_container(lang_cond_cfg, resolve=True)  # type: ignore[assignment]
        if isinstance(lang_conditioning, dict):
            lang_conditioning["default_slot"] = 0
            lang_conditioning["auto_slot"] = 0

    smoke_result: Any = None
    if smoke_wav is not None:
        sessions, onnx_cfg = load_onnx(
            str(bundle_dir),
            model_version=gigaam_name,
            provider="CPUExecutionProvider",
        )
        wav_data, wav_sr = sf.read(str(smoke_wav), dtype="float32")
        if wav_sr != mel_cfg["sample_rate"]:
            raise RuntimeError(f"Smoke WAV sample rate {wav_sr} != {mel_cfg['sample_rate']}")
        if wav_data.ndim > 1:
            wav_data = wav_data.mean(axis=1)
        out = infer_onnx(
            [wav_data],
            onnx_cfg,
            sessions,
            progress=False,
        )
        print(f"  [smoke] ONNX E2E output: {out!r}")
        if isinstance(out, dict):
            e2e_text = out.get(default_head, [""])[0]
        else:
            e2e_text = out[0] if out else ""
        if not str(e2e_text).strip():
            raise RuntimeError(f"Smoke transcription for {model_id} produced empty output: {out!r}")
        smoke_result = out

    files_sha256: dict[str, str] = {}
    for p in sorted(bundle_dir.iterdir()):
        if p.is_file() and p.name != "manifest.json":
            files_sha256[p.name] = sha256_file(p)

    manifest: dict[str, Any] = {
        "model_id": model_id,
        "gigaam_name": gigaam_name,
        "architecture": architecture,
        "encoder_file": encoder_file,
        "advance_file": advance_file,
        "decoder_file": decoder_file,
        "joint_file": joint_file,
        "tokenizer_file": tokenizer_file,
        "default_head": default_head,
        "heads": heads_meta,
        "tokenizers": tokenizers_meta,
        "blank_idx": blank_idx,
        "pred_rnn_layers": pred_rnn_layers,
        "pred_hidden": pred_hidden,
        "language_conditioning": lang_conditioning,
        "mel_config": {k: v for k, v in mel_cfg.items() if k != "raw_cfg"},
        "tensors": tensors,
        "smoke_transcription": smoke_result,
        "files_sha256": files_sha256,
    }

    manifest_path = bundle_dir / "manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"  [manifest] Wrote {manifest_path} ({len(files_sha256)} files hashed)")
    return model, manifest


def compare_schemas(manifests: dict[str, dict[str, Any]]) -> list[str]:
    if len(manifests) < 2:
        return []
    ids = list(manifests.keys())
    base_id = ids[0]
    base = manifests[base_id]
    diffs: list[str] = []

    def norm_tensors(m: dict[str, Any]) -> dict[str, Any]:
        gname = m["gigaam_name"]
        return {
            fname.replace(gname, "<model>"): spec
            for fname, spec in m["tensors"].items()
        }

    base_tensors = norm_tensors(base)
    for other_id in ids[1:]:
        other = manifests[other_id]
        if other["architecture"] != base["architecture"]:
            diffs.append(
                f"architecture: {base_id}={base['architecture']} vs {other_id}={other['architecture']}"
            )
        if other["mel_config"] != base["mel_config"]:
            diffs.append(
                f"mel_config: {base_id}={base['mel_config']} vs {other_id}={other['mel_config']}"
            )
        other_tensors = norm_tensors(other)
        if set(other_tensors.keys()) != set(base_tensors.keys()):
            diffs.append(
                f"onnx files: {base_id}={sorted(base_tensors)} vs {other_id}={sorted(other_tensors)}"
            )
        for key in sorted(set(base_tensors) & set(other_tensors)):
            b_in = [(x["name"], x["type"], len(x["shape"])) for x in base_tensors[key]["inputs"]]
            o_in = [(x["name"], x["type"], len(x["shape"])) for x in other_tensors[key]["inputs"]]
            if b_in != o_in:
                diffs.append(f"{key} inputs: {base_id}={b_in} vs {other_id}={o_in}")
            b_out = [(x["name"], x["type"], len(x["shape"])) for x in base_tensors[key]["outputs"]]
            o_out = [(x["name"], x["type"], len(x["shape"])) for x in other_tensors[key]["outputs"]]
            if b_out != o_out:
                diffs.append(f"{key} outputs: {base_id}={b_out} vs {other_id}={o_out}")
    return diffs


def main() -> int:
    parser = argparse.ArgumentParser(description="Export GigaAM models to ONNX bundles.")
    parser.add_argument(
        "--models",
        nargs="+",
        default=list(MODEL_MAP.keys()),
        choices=list(MODEL_MAP.keys()),
        help="Models to export.",
    )
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=DEFAULT_OUT_DIR,
        help="Output directory for model bundles.",
    )
    parser.add_argument(
        "--emit-mel-fixture",
        type=Path,
        default=None,
        help="Optional path to write mel_reference.json parity fixture.",
    )
    parser.add_argument(
        "--skip-smoke",
        action="store_true",
        help="Skip ONNX E2E smoke transcription.",
    )
    parser.add_argument(
        "--quantize",
        choices=["none", "int8"],
        default="int8",
        help="Weight quantization for encoder ONNX graphs (default: int8).",
    )
    parser.add_argument(
        "--quantize-existing",
        action="store_true",
        help="Quantize already-exported bundles in --out-dir to INT8 without re-exporting from PyTorch.",
    )
    args = parser.parse_args()
    out_dir = args.out_dir.expanduser()

    if args.quantize_existing:
        for model_id in args.models:
            quantize_existing_bundle(model_id, out_dir)
        return 0

    manifests: dict[str, dict[str, Any]] = {}
    first_model: Any = None

    with tempfile.TemporaryDirectory(prefix="whisperflow_smoke_") as tmpdir:
        smoke_wav: Path | None = None
        if not args.skip_smoke:
            smoke_wav = generate_smoke_wav(Path(tmpdir) / "smoke_ru.wav")
            print(f"[smoke] Generated test audio: {smoke_wav}")

        for model_id in args.models:
            gigaam_name = MODEL_MAP[model_id]
            model, manifest = export_one_model(
                model_id,
                gigaam_name,
                out_dir,
                smoke_wav,
                quantize=args.quantize,
            )
            manifests[model_id] = manifest
            if first_model is None:
                first_model = model

    if args.emit_mel_fixture is not None and first_model is not None:
        emit_mel_fixture(first_model, args.emit_mel_fixture)

    diffs = compare_schemas(manifests)
    if diffs:
        print("\n[SCHEMA DIFFS DETECTED]")
        for d in diffs:
            print(f"  - {d}")
    else:
        print("\n[OK] All exported models share an identical ONNX tensor & mel schema.")

    return 0


if __name__ == "__main__":
    sys.exit(main())
