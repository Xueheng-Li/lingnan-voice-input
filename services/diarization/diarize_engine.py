"""Speaker diarization engine with Nemotron 3 gray rollout & Hybrid fallback.

Supported engines (configured via `DIARIZATION_ENGINE` env var or per-request
`engine` form field):

- `nemotron` (default, gray-enabled):
    NVIDIA Nemotron 3 Diarization (MLX, `mlx-community/Nemotron-3-Diarization`,
    via `mlx-audio 0.6.9`) + solo-segment CAM++ complete-linkage cross-slot
    merge (`cos >= 0.70`, configurable via `DIARIZATION_MERGE_COS_THR`).
    Automatically falls back to `campp` when `num_speakers > 8` (model has an
    8-speaker slot ceiling).
- `hybrid` (one-click rollback to production Hybrid):
    FSMN-VAD + 5-minute MOSS-Transcribe-Diarize blocks (MLX) + CAM++ cross-block
    Hungarian & mutually-exclusive stitching (`cos >= 0.55`, `margin >= 0.05`).
- `campp` (legacy / >8-speaker fallback):
    FSMN-VAD (`funasr`) + `sherpa-onnx` CAM++ embeddings + isolated subprocess
    `ClusterBackend` (spectral / UMAP+HDBSCAN, zero `pkg_resources` dependency).

All MLX model loads and inferences are pinned to a single dedicated worker
thread (`mlx-diar`) so MLX thread-local streams remain consistent. Model loading
is strictly offline / local-cache or ModelScope (never HuggingFace).
"""

from __future__ import annotations

import gc
import importlib.metadata
import logging
import os
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

import numpy as np

from merge import (
    DEFAULT_MERGE_COS_THR,
    HYBRID_HOP_S,
    HYBRID_WIN_S,
    complete_linkage_merge,
    extract_solo_centroids,
    parse_moss_output,
    plan_moss_blocks,
    stitch_hybrid_blocks,
)

logger = logging.getLogger("diarization.engine")

HERE = Path(__file__).resolve().parent

VALID_ENGINES = ("nemotron", "hybrid", "campp")
_ENGINE_ALIASES = {
    "nemotron": "nemotron",
    "nemotron3": "nemotron",
    "nemotron-3": "nemotron",
    "nemotron-3-diarization": "nemotron",
    "hybrid": "hybrid",
    "moss": "hybrid",
    "moss-campp": "hybrid",
    "campp": "campp",
    "campplus": "campp",
    "cluster": "campp",
    "modelscope": "campp",
}

NEMOTRON_MODEL_ID = "mlx-community/Nemotron-3-Diarization"
HYBRID_MODEL_ID = "OpenMOSS/MOSS-Transcribe-Diarize+CAM++"
CAMPP_MODEL_ID = "3dspeaker-campp-onnx"

NEMOTRON_MAX_SPEAKERS = 8
MIN_AUDIO_SECONDS = 0.5
CAMPP_MIN_AUDIO_SECONDS = 5.0

MOSS_PROMPT = (
    "请将音频转写为文本，每一段需以起始时间戳和说话人编号（[S01]、[S02]、[S03]…）开头，"
    "正文为对应的语音内容，并在段末标注结束时间戳，以清晰标明该段语音范围。"
)
_MOSS_TOKENS_PER_S = 24
_MOSS_MIN_TOKENS = 1024
_MOSS_AUDIO_TOKENS_PER_S = 12.5
_MOSS_CONTEXT_TOKENS = 16384
_MOSS_PROMPT_RESERVE = 400

_ENGINE_DISPLAY = {
    "nemotron": ("nemotron3-campp-merge", NEMOTRON_MODEL_ID),
    "hybrid": ("hybrid-moss-campp", HYBRID_MODEL_ID),
    "campp": ("campp-cluster", CAMPP_MODEL_ID),
}

# Module-level defaults (updated dynamically by health_info; preserved for legacy readers)
ENGINE_NAME = _ENGINE_DISPLAY["nemotron"][0]
MODEL_ID = _ENGINE_DISPLAY["nemotron"][1]

# Dedicated single thread for all MLX loads and inferences (matches local-asr-service).
_mlx_executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="mlx-diar")

_load_lock = threading.Lock()
_infer_lock = threading.Lock()

_nemotron_model: Any = None
_moss_model: Any = None
_campp_extractor: Any = None
_fsmn_vad_model: Any = None
_load_error: str | None = None
_default_ready: bool = False


# ---------------------------------------------------------------------------
# Configuration helpers
# ---------------------------------------------------------------------------

def parse_engine(raw: str | None) -> str | None:
    """Normalize an engine name/alias to canonical {nemotron, hybrid, campp}.

    Returns None if raw is None/blank. Raises ValueError on unknown values.
    """
    if raw is None:
        return None
    cleaned = str(raw).strip().lower()
    if not cleaned:
        return None
    if cleaned in _ENGINE_ALIASES:
        return _ENGINE_ALIASES[cleaned]
    raise ValueError(
        f"Unsupported diarization engine {raw!r}; expected one of: {', '.join(VALID_ENGINES)}."
    )


def configured_default_engine() -> str:
    raw = os.environ.get("DIARIZATION_ENGINE", "nemotron")
    try:
        parsed = parse_engine(raw)
        return parsed or "nemotron"
    except ValueError:
        logger.warning("Invalid DIARIZATION_ENGINE=%r; falling back to 'nemotron'.", raw)
        return "nemotron"


def configured_fallback_engine() -> str:
    raw = os.environ.get("DIARIZATION_FALLBACK_ENGINE", "hybrid")
    try:
        parsed = parse_engine(raw)
        return parsed or "hybrid"
    except ValueError:
        return "hybrid"


def configured_auto_fallback() -> bool:
    raw = str(os.environ.get("DIARIZATION_AUTO_FALLBACK", "1")).strip().lower()
    return raw not in ("0", "false", "no", "off")


def configured_merge_cos_thr() -> float:
    raw = os.environ.get("DIARIZATION_MERGE_COS_THR", "").strip()
    if not raw:
        return DEFAULT_MERGE_COS_THR
    try:
        val = float(raw)
        return max(0.50, min(0.95, val))
    except ValueError:
        return DEFAULT_MERGE_COS_THR


def configured_nemotron_threshold() -> float:
    raw = os.environ.get("DIARIZATION_NEMOTRON_THRESHOLD", "").strip()
    if not raw:
        return 0.5
    try:
        val = float(raw)
        return max(0.1, min(0.9, val))
    except ValueError:
        return 0.5


def _mlx_audio_version() -> str:
    try:
        return importlib.metadata.version("mlx-audio")
    except importlib.metadata.PackageNotFoundError:
        return "unknown"


def _set_offline_env() -> None:
    os.environ.setdefault("HF_HUB_OFFLINE", "1")
    os.environ.setdefault("MODELSCOPE_OFFLINE", "1")
    os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")
    os.environ.setdefault("CUDA_VISIBLE_DEVICES", "")


def _configure_cpu_threads() -> None:
    n = os.environ.get("OMP_NUM_THREADS")
    try:
        cap = int(n) if n else min(6, (os.cpu_count() or 6))
    except ValueError:
        cap = min(6, (os.cpu_count() or 6))
    os.environ.setdefault("OMP_NUM_THREADS", str(cap))
    os.environ.setdefault("MKL_NUM_THREADS", str(cap))


# ---------------------------------------------------------------------------
# Local model path resolution (strictly local / ModelScope — never HuggingFace)
# ---------------------------------------------------------------------------

def find_nemotron_model_dir() -> Path | None:
    candidates: list[Path] = []
    env_p = os.environ.get("DIARIZATION_NEMOTRON_MODEL", "").strip()
    if env_p:
        candidates.append(Path(env_p).expanduser())
    candidates.extend([
        HERE / "models" / "Nemotron-3-Diarization",
        Path.home() / "models" / "nemotron-3-diarization",
        Path.home() / ".cache" / "modelscope" / "hub" / "models" / "mlx-community" / "Nemotron-3-Diarization",
    ])
    for p in candidates:
        if (p / "config.json").is_file() and (p / "model.safetensors").is_file():
            return p
    return None


def find_campp_onnx_path() -> Path | None:
    candidates: list[Path] = []
    env_p = os.environ.get("DIARIZATION_CAMPP_ONNX", "").strip()
    if env_p:
        candidates.append(Path(env_p).expanduser())
    candidates.append(
        Path.home() / "models" / "speaker-id" / "3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx"
    )
    for p in candidates:
        if p.is_file():
            return p
    return None


def find_moss_model_dir() -> Path | None:
    candidates: list[Path] = []
    for key in ("DIARIZATION_MOSS_MODEL", "MEETING_MOSS_MODEL"):
        env_p = os.environ.get(key, "").strip()
        if env_p:
            candidates.append(Path(env_p).expanduser())
    candidates.extend([
        HERE / "models" / "moss-transcribe-diarize",
        Path.home() / "models" / "moss-transcribe-diarize",
    ])
    for p in candidates:
        if (p / "config.json").is_file() and any(p.glob("*.safetensors")):
            return p
    return None


def find_fsmn_vad_dir() -> Path | None:
    candidates: list[Path] = []
    env_p = os.environ.get("DIARIZATION_FSMN_VAD_MODEL", "").strip()
    if env_p:
        candidates.append(Path(env_p).expanduser())
    candidates.append(
        Path.home() / ".cache" / "modelscope" / "hub" / "models" / "damo" / "speech_fsmn_vad_zh-cn-16k-common-pytorch"
    )
    for p in candidates:
        if (p / "model.pt").is_file() or (p / "model.pb").is_file():
            return p
    return None


# ---------------------------------------------------------------------------
# Lazy thread-safe loaders
# ---------------------------------------------------------------------------

def _load_campp_extractor():
    global _campp_extractor
    if _campp_extractor is not None:
        return _campp_extractor
    with _load_lock:
        if _campp_extractor is not None:
            return _campp_extractor
        onnx_path = find_campp_onnx_path()
        if onnx_path is None:
            raise FileNotFoundError(
                "CAM++ ONNX model missing (expected ~/models/speaker-id/"
                "3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx)."
            )
        import sherpa_onnx

        cfg = sherpa_onnx.SpeakerEmbeddingExtractorConfig(
            model=str(onnx_path),
            num_threads=2,
            provider="cpu",
        )
        _campp_extractor = sherpa_onnx.SpeakerEmbeddingExtractor(cfg)
        logger.info("Loaded sherpa-onnx CAM++ extractor from %s", onnx_path)
    return _campp_extractor


def _load_fsmn_vad():
    global _fsmn_vad_model
    if _fsmn_vad_model is not None:
        return _fsmn_vad_model
    with _load_lock:
        if _fsmn_vad_model is not None:
            return _fsmn_vad_model
        vad_dir = find_fsmn_vad_dir()
        if vad_dir is None:
            raise FileNotFoundError(
                "FSMN-VAD local ModelScope cache missing "
                "(damo/speech_fsmn_vad_zh-cn-16k-common-pytorch)."
            )
        from funasr import AutoModel

        _fsmn_vad_model = AutoModel(
            model=str(vad_dir),
            disable_update=True,
            device="cpu",
            log_level="ERROR",
        )
        logger.info("Loaded FunASR FSMN-VAD from %s", vad_dir)
    return _fsmn_vad_model


def _load_nemotron_on_mlx():
    global _nemotron_model
    if _nemotron_model is not None:
        return _nemotron_model
    _set_offline_env()
    model_dir = find_nemotron_model_dir()
    if model_dir is None:
        raise FileNotFoundError(
            f"Nemotron 3 model missing locally (expected {HERE / 'models' / 'Nemotron-3-Diarization'} "
            "or ModelScope cache for mlx-community/Nemotron-3-Diarization)."
        )
    import mlx.core as mx
    from mlx_audio.vad.utils import load as vad_load

    t0 = time.perf_counter()
    m = vad_load(str(model_dir))
    # Warmup compile Metal kernels on 1s silence so first real job is fast.
    m.generate(np.zeros(16000, dtype=np.float32), sample_rate=16000, verbose=False)
    mx.clear_cache()
    _nemotron_model = m
    logger.info("Loaded Nemotron-3-Diarization from %s in %.2fs", model_dir, time.perf_counter() - t0)
    return _nemotron_model


def _load_moss_on_mlx():
    global _moss_model
    if _moss_model is not None:
        return _moss_model
    _set_offline_env()
    model_dir = find_moss_model_dir()
    if model_dir is None:
        raise FileNotFoundError(
            "MOSS-Transcribe-Diarize local model missing (set DIARIZATION_MOSS_MODEL "
            "or place at ~/models/moss-transcribe-diarize)."
        )
    from mlx_audio.stt.utils import load_model

    t0 = time.perf_counter()
    _moss_model = load_model(str(model_dir))
    logger.info("Loaded MOSS-Transcribe-Diarize from %s in %.2fs", model_dir, time.perf_counter() - t0)
    return _moss_model


def _ensure_engine_loaded(engine: str) -> None:
    if engine == "nemotron":
        _load_campp_extractor()
        _mlx_executor.submit(_load_nemotron_on_mlx).result()
    elif engine == "hybrid":
        _load_campp_extractor()
        _load_fsmn_vad()
        _mlx_executor.submit(_load_moss_on_mlx).result()
    elif engine == "campp":
        _load_campp_extractor()
        _load_fsmn_vad()
    else:
        raise ValueError(f"Unknown engine: {engine}")


def load_pipeline():
    """Warm up the configured default engine at service startup (idempotent)."""
    global _load_error, _default_ready, ENGINE_NAME, MODEL_ID
    default = configured_default_engine()
    ENGINE_NAME, MODEL_ID = _ENGINE_DISPLAY[default]
    _configure_cpu_threads()
    _set_offline_env()
    try:
        _ensure_engine_loaded(default)
        with _load_lock:
            _load_error = None
            _default_ready = True
        logger.info("Default diarization engine %r ready (%s).", default, MODEL_ID)
    except Exception as e:  # noqa: BLE001
        with _load_lock:
            _load_error = str(e)
            _default_ready = False
        logger.exception("Failed to load default diarization engine %r", default)
        raise
    return True


def is_loaded() -> bool:
    with _load_lock:
        return _default_ready


def load_error() -> str | None:
    with _load_lock:
        return _load_error


def health_info() -> dict[str, Any]:
    """Return engine/gray-release metadata for GET /health."""
    default = configured_default_engine()
    engine_name, model_id = _ENGINE_DISPLAY[default]
    loaded = is_loaded()
    err = load_error()
    return {
        "status": "ok" if loaded or err is None else "degraded",
        "engine": engine_name,
        "model": model_id,
        "model_loaded": loaded,
        "default_engine": default,
        "fallback_engine": configured_fallback_engine(),
        "available_engines": list(VALID_ENGINES),
        "merge_method": "solo_campp_complete_linkage",
        "merge_cos_thr": configured_merge_cos_thr(),
        "gray_enabled": default == "nemotron",
        "mlx_audio_version": _mlx_audio_version(),
        "nemotron_model_present": find_nemotron_model_dir() is not None,
        "hybrid_model_present": find_moss_model_dir() is not None,
        "campp_onnx_present": find_campp_onnx_path() is not None,
    }


# ---------------------------------------------------------------------------
# Normalization & duration helpers
# ---------------------------------------------------------------------------

def _audio_duration_seconds(wav_path: str) -> float:
    try:
        import soundfile as sf

        info = sf.info(wav_path)
        if info.samplerate:
            return float(info.frames) / float(info.samplerate)
    except Exception:  # noqa: BLE001
        pass
    return 0.0


def _mark_default_ready() -> None:
    global _load_error, _default_ready
    with _load_lock:
        _load_error = None
        _default_ready = True


def _normalize_timeline(turns: list[dict]) -> list[dict]:
    """Remap arbitrary speaker labels to 0-based `spk_<n>` ordered by first appearance."""
    rounded = []
    for t in turns:
        s0 = round(float(t["start"]), 3)
        s1 = round(float(t["end"]), 3)
        if s1 > s0:
            rounded.append({"start": s0, "end": s1, "speaker": str(t["speaker"])})
    ordered = sorted(rounded, key=lambda x: (x["start"], x["end"]))
    label_to_idx: dict[str, int] = {}
    out: list[dict] = []
    for t in ordered:
        lab = t["speaker"]
        if lab not in label_to_idx:
            label_to_idx[lab] = len(label_to_idx)
        out.append({
            "start": t["start"],
            "end": t["end"],
            "speaker": f"spk_{label_to_idx[lab]}",
        })
    return out


# ---------------------------------------------------------------------------
# Engine implementations
# ---------------------------------------------------------------------------

def _run_nemotron_infer_on_mlx(wav_path: str, threshold: float) -> tuple[list[dict], float, float]:
    import mlx.core as mx
    import soundfile as sf

    model = _load_nemotron_on_mlx()
    gc.collect()
    mx.clear_cache()
    mx.reset_peak_memory()

    audio = mono = out = None
    try:
        t0 = time.perf_counter()
        audio, sr = sf.read(str(wav_path), dtype="float32", always_2d=True)
        mono = audio.mean(axis=1)
        out = model.generate(
            mono,
            sample_rate=int(sr),
            threshold=threshold,
            min_duration=0.0,
            merge_gap=0.0,
            verbose=False,
        )
        wall_s = time.perf_counter() - t0
        mlx_peak_mb = round(mx.get_peak_memory() / (1024 * 1024), 1)
        raw_segs = [
            {"start": round(float(s.start), 3), "end": round(float(s.end), 3), "speaker": f"speaker_{s.speaker}"}
            for s in out.segments
            if round(float(s.end), 3) > round(float(s.start), 3)
        ]
        return raw_segs, wall_s, mlx_peak_mb
    finally:
        del out, mono, audio
        gc.collect()
        mx.clear_cache()


def _diarize_nemotron(wav_path: str) -> dict[str, Any]:
    threshold = configured_nemotron_threshold()
    cos_thr = configured_merge_cos_thr()

    raw_segs, diarize_s, mlx_peak_mb = _mlx_executor.submit(
        _run_nemotron_infer_on_mlx, wav_path, threshold
    ).result()

    raw_spks = {s["speaker"] for s in raw_segs}
    if len(raw_spks) <= 1:
        timeline = _normalize_timeline(raw_segs)
        return {
            "timeline": timeline,
            "engine": _ENGINE_DISPLAY["nemotron"][0],
            "model": _ENGINE_DISPLAY["nemotron"][1],
            "diarize_s": round(diarize_s, 3),
            "mlx_peak_mb": mlx_peak_mb,
            "merge_stats": {
                "method": "solo_campp_complete_linkage",
                "cos_thr": cos_thr,
                "raw_speakers": len(raw_spks),
                "merged_speakers": len({t["speaker"] for t in timeline}),
                "merges": [],
                "merge_s": 0.0,
            },
        }

    ext = _load_campp_extractor()
    centroids, dur_by_spk, merge_s = extract_solo_centroids(ext, wav_path, raw_segs)
    merged_segs, merges = complete_linkage_merge(
        raw_segs, centroids, dur_by_spk, cos_thr=cos_thr
    )
    timeline = _normalize_timeline(merged_segs)
    merged_spks = {t["speaker"] for t in timeline}

    logger.info(
        "Nemotron 3 diarization: %.2fs (MLX peak %.1f MB) + solo CAM++ merge %.2fs "
        "(cos>=%.2f): %d -> %d speakers, %d turns, merges=%s",
        diarize_s, mlx_peak_mb, merge_s, cos_thr,
        len(raw_spks), len(merged_spks), len(timeline), merges,
    )
    return {
        "timeline": timeline,
        "engine": _ENGINE_DISPLAY["nemotron"][0],
        "model": _ENGINE_DISPLAY["nemotron"][1],
        "diarize_s": round(diarize_s, 3),
        "mlx_peak_mb": mlx_peak_mb,
        "merge_stats": {
            "method": "solo_campp_complete_linkage",
            "cos_thr": cos_thr,
            "raw_speakers": len(raw_spks),
            "merged_speakers": len(merged_spks),
            "merges": merges,
            "merge_s": round(merge_s, 3),
        },
    }


def _moss_max_tokens(seconds: float) -> int:
    want = max(_MOSS_MIN_TOKENS, int(seconds * _MOSS_TOKENS_PER_S))
    room = int(_MOSS_CONTEXT_TOKENS - seconds * _MOSS_AUDIO_TOKENS_PER_S - _MOSS_PROMPT_RESERVE)
    return max(256, min(want, room))


def _run_fsmn_vad(wav_path: str) -> list[tuple[float, float]]:
    import soundfile as sf

    vad = _load_fsmn_vad()
    audio, sr = sf.read(str(wav_path), dtype="float32", always_2d=True)
    mono = audio.mean(axis=1)
    # Chunk by 600s for long recordings
    chunk_samples = int(600 * sr)
    spans: list[tuple[float, float]] = []
    for off in range(0, len(mono), chunk_samples):
        piece = mono[off: off + chunk_samples]
        if piece.size == 0:
            continue
        res = vad.generate(input=piece, fs=int(sr), disable_pbar=True)
        base_s = off / float(sr)
        for a_ms, b_ms in (res[0].get("value") or []):
            a_s = base_s + float(a_ms) / 1000.0
            b_s = base_s + float(b_ms) / 1000.0
            if b_s > a_s:
                spans.append((a_s, b_s))
    return spans


def _run_moss_blocks_on_mlx(wav_path: str, blocks: list[dict]) -> tuple[list[dict], float, float]:
    import mlx.core as mx
    import soundfile as sf

    model = _load_moss_on_mlx()
    gc.collect()
    mx.clear_cache()
    mx.reset_peak_memory()

    t0 = time.perf_counter()
    all_turns: list[dict] = []
    try:
        with sf.SoundFile(str(wav_path)) as f:
            sr = int(f.samplerate)
            for b in blocks:
                start_s, end_s = float(b["start"]), float(b["end"])
                dur_s = end_s - start_s
                f.seek(int(start_s * sr))
                x = f.read(int(dur_s * sr), dtype="float32", always_2d=True).mean(axis=1)
                if x.size == 0:
                    continue
                r = model.generate(
                    x,
                    max_tokens=_moss_max_tokens(dur_s),
                    temperature=0,
                    prompt=MOSS_PROMPT,
                )
                mx.synchronize()
                raw_text = str(getattr(r, "text", "") or "")
                parsed = parse_moss_output(raw_text, dur_s)
                for s in parsed:
                    all_turns.append({
                        "start": round(start_s + float(s["start"]), 3),
                        "end": round(start_s + float(s["end"]), 3),
                        "speaker": s["speaker"],
                        "block": b["id"],
                    })
                mx.clear_cache()

        wall_s = time.perf_counter() - t0
        mlx_peak_mb = round(mx.get_peak_memory() / (1024 * 1024), 1)
        return all_turns, wall_s, mlx_peak_mb
    finally:
        gc.collect()
        mx.clear_cache()


def _diarize_hybrid(wav_path: str, duration: float) -> dict[str, Any]:
    vad_spans = _run_fsmn_vad(wav_path)
    if not vad_spans:
        return {
            "timeline": [],
            "engine": _ENGINE_DISPLAY["hybrid"][0],
            "model": _ENGINE_DISPLAY["hybrid"][1],
            "diarize_s": 0.0,
            "mlx_peak_mb": 0.0,
            "merge_stats": {"method": "hybrid_moss_campp_stitch", "blocks": 0, "stitch_records": []},
        }

    blocks = plan_moss_blocks(duration, vad_spans)
    block_turns, diarize_s, mlx_peak_mb = _mlx_executor.submit(
        _run_moss_blocks_on_mlx, wav_path, blocks
    ).result()

    if not block_turns:
        return {
            "timeline": [],
            "engine": _ENGINE_DISPLAY["hybrid"][0],
            "model": _ENGINE_DISPLAY["hybrid"][1],
            "diarize_s": round(diarize_s, 3),
            "mlx_peak_mb": mlx_peak_mb,
            "merge_stats": {"method": "hybrid_moss_campp_stitch", "blocks": len(blocks), "stitch_records": []},
        }

    t_merge = time.perf_counter()
    ext = _load_campp_extractor()
    stitched, records = stitch_hybrid_blocks(block_turns, wav_path, ext)
    merge_s = time.perf_counter() - t_merge
    timeline = _normalize_timeline(stitched)
    logger.info(
        "Hybrid (MOSS+CAM++) diarization: %d blocks in %.2fs (MLX peak %.1f MB) + stitch %.2fs -> %d speakers, %d turns",
        len(blocks), diarize_s, mlx_peak_mb, merge_s,
        len({t["speaker"] for t in timeline}), len(timeline),
    )
    return {
        "timeline": timeline,
        "engine": _ENGINE_DISPLAY["hybrid"][0],
        "model": _ENGINE_DISPLAY["hybrid"][1],
        "diarize_s": round(diarize_s, 3),
        "mlx_peak_mb": mlx_peak_mb,
        "merge_stats": {
            "method": "hybrid_moss_campp_stitch",
            "blocks": len(blocks),
            "merged_speakers": len({t["speaker"] for t in timeline}),
            "merge_s": round(merge_s, 3),
            "stitch_records": records[:50],
        },
    }


def _diarize_campp(wav_path: str, duration: float, num_speakers: int | None) -> dict[str, Any]:
    import soundfile as sf

    if duration < CAMPP_MIN_AUDIO_SECONDS:
        logger.info("Audio too short for campp clustering (%.2fs < %.1fs); empty timeline.",
                    duration, CAMPP_MIN_AUDIO_SECONDS)
        return {
            "timeline": [],
            "engine": _ENGINE_DISPLAY["campp"][0],
            "model": _ENGINE_DISPLAY["campp"][1],
            "diarize_s": 0.0,
            "mlx_peak_mb": None,
            "merge_stats": None,
        }

    t0 = time.perf_counter()
    vad_spans = _run_fsmn_vad(wav_path)
    if not vad_spans:
        return {
            "timeline": [],
            "engine": _ENGINE_DISPLAY["campp"][0],
            "model": _ENGINE_DISPLAY["campp"][1],
            "diarize_s": round(time.perf_counter() - t0, 3),
            "mlx_peak_mb": None,
            "merge_stats": None,
        }

    ext = _load_campp_extractor()
    embs: list[np.ndarray] = []
    wins: list[tuple[float, float]] = []
    with sf.SoundFile(str(wav_path)) as f:
        sr = int(f.samplerate)
        total_frames = len(f)
        min_samples = int(HYBRID_WIN_S * sr)
        for s0, s1 in vad_spans:
            length = s1 - s0
            if length < 0.2:
                continue
            t = 0.0
            last = 0.0
            while t < length:
                ce = min(t + HYBRID_WIN_S, length)
                if ce <= last:
                    break
                last = ce
                cs = max(0.0, ce - HYBRID_WIN_S)
                a, b = s0 + cs, s0 + ce
                st_frame = max(0, min(total_frames, int(a * sr)))
                n_frames = max(0, min(total_frames - st_frame, int((b - a) * sr)))
                if n_frames > 0:
                    f.seek(st_frame)
                    wav = f.read(n_frames, dtype="float32", always_2d=True).mean(axis=1)
                    if wav.size < min_samples:
                        wav = np.pad(wav, (0, min_samples - wav.size))
                    st = ext.create_stream()
                    st.accept_waveform(sr, wav.tolist())
                    st.input_finished()
                    if ext.is_ready(st):
                        v = np.asarray(ext.compute(st), dtype=np.float32)
                        nrm = float(np.linalg.norm(v))
                        if nrm > 0.0:
                            embs.append(v / nrm)
                            wins.append((a, b))
                t += HYBRID_HOP_S

    if not embs:
        return {
            "timeline": [],
            "engine": _ENGINE_DISPLAY["campp"][0],
            "model": _ENGINE_DISPLAY["campp"][1],
            "diarize_s": round(time.perf_counter() - t0, 3),
            "mlx_peak_mb": None,
            "merge_stats": None,
        }

    arr = np.stack(embs).astype(np.float32)
    with tempfile.TemporaryDirectory(prefix="campp_cluster_") as td:
        emb_p = Path(td) / "emb.npy"
        lab_p = Path(td) / "labels.npy"
        np.save(emb_p, arr)
        oracle = str(num_speakers) if (num_speakers is not None and num_speakers >= 1) else "0"
        env = {**os.environ, "NUMBA_THREADING_LAYER": "workqueue", "OMP_NUM_THREADS": "1"}
        proc = subprocess.run(
            [sys.executable, str(HERE / "cluster_helper.py"), str(emb_p), str(lab_p), oracle],
            capture_output=True, text=True, env=env, timeout=300,
        )
        if proc.returncode != 0:
            raise RuntimeError(f"CAM++ cluster subprocess failed (rc={proc.returncode}): {proc.stderr[-300:]}")
        labels = np.load(lab_p).tolist()

    raw_turns = [
        {"start": round(a, 3), "end": round(b, 3), "speaker": f"c_{int(lab)}"}
        for (a, b), lab in zip(wins, labels)
        if int(lab) >= 0
    ]
    timeline = _normalize_timeline(raw_turns)
    diarize_s = round(time.perf_counter() - t0, 3)
    logger.info("CAM++ clustering produced %d turns, %d speakers in %.2fs.",
                len(timeline), len({t["speaker"] for t in timeline}), diarize_s)
    return {
        "timeline": timeline,
        "engine": _ENGINE_DISPLAY["campp"][0],
        "model": _ENGINE_DISPLAY["campp"][1],
        "diarize_s": diarize_s,
        "mlx_peak_mb": None,
        "merge_stats": {"method": "campp_cluster", "windows": len(wins), "oracle_num": num_speakers},
    }


# ---------------------------------------------------------------------------
# Public entry points
# ---------------------------------------------------------------------------

def diarize_detailed(
    wav_path: str,
    num_speakers: int | None = None,
    engine: str | None = None,
) -> dict[str, Any]:
    """Run speaker diarization on a 16 kHz mono WAV and return rich metadata."""
    requested = parse_engine(engine) or configured_default_engine()
    used = requested
    fallback_reason: str | None = None

    duration = _audio_duration_seconds(wav_path)
    if duration < MIN_AUDIO_SECONDS:
        eng_name, model_id = _ENGINE_DISPLAY[requested]
        logger.info("Audio too short for diarization (%.2fs < %.1fs); empty timeline.",
                    duration, MIN_AUDIO_SECONDS)
        return {
            "timeline": [],
            "engine": eng_name,
            "model": model_id,
            "requested_engine": requested,
            "used_engine": used,
            "fallback_reason": None,
            "diarize_s": 0.0,
            "mlx_peak_mb": None,
            "merge_stats": None,
        }

    # Task 2468 guard: Nemotron 3 has a native 8-speaker ceiling; >8 auto-routes to campp.
    if requested == "nemotron" and num_speakers is not None and num_speakers > NEMOTRON_MAX_SPEAKERS:
        used = "campp"
        fallback_reason = "num_speakers_exceeds_8"
        logger.info(
            "num_speakers=%d exceeds Nemotron 3 cap (%d); auto-routing to campp.",
            num_speakers, NEMOTRON_MAX_SPEAKERS,
        )

    def _run_one(eng: str) -> dict[str, Any]:
        if eng == "nemotron":
            return _diarize_nemotron(wav_path)
        if eng == "hybrid":
            return _diarize_hybrid(wav_path, duration)
        if eng == "campp":
            return _diarize_campp(wav_path, duration, num_speakers)
        raise ValueError(f"Unknown engine: {eng}")

    with _infer_lock:
        try:
            res = _run_one(used)
        except Exception as exc:  # noqa: BLE001
            if used == "nemotron" and configured_auto_fallback():
                fb = configured_fallback_engine()
                if fb == "nemotron":
                    fb = "hybrid"
                logger.warning(
                    "Nemotron 3 diarization failed (%s); auto-falling back to %r.", exc, fb
                )
                fallback_reason = f"nemotron_error:{type(exc).__name__}"
                try:
                    used = fb
                    res = _run_one(used)
                except Exception as exc2:  # noqa: BLE001
                    if used != "campp":
                        logger.warning(
                            "Fallback engine %r also failed (%s); trying 'campp'.", used, exc2
                        )
                        fallback_reason = f"nemotron_and_{used}_error:{type(exc2).__name__}"
                        used = "campp"
                        res = _run_one("campp")
                    else:
                        raise
            else:
                raise

    if used == configured_default_engine() and fallback_reason is None:
        _mark_default_ready()

    return {
        **res,
        "requested_engine": requested,
        "used_engine": used,
        "fallback_reason": fallback_reason,
    }


def diarize(
    wav_path: str,
    num_speakers: int | None = None,
    engine: str | None = None,
) -> list[dict]:
    """Legacy wrapper returning only the normalized speaker timeline."""
    return diarize_detailed(wav_path, num_speakers=num_speakers, engine=engine)["timeline"]
