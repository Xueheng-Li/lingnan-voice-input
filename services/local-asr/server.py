"""OpenAI-compatible ASR with one dedicated model thread for sync and jobs."""

import asyncio
import functools
import hashlib
import json
import math
import os
import re
import shutil
import stat
import sys
import tempfile
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from contextlib import asynccontextmanager, contextmanager, suppress
from datetime import UTC, datetime
from typing import Annotated

import uvicorn
from fastapi import FastAPI, File, Form, Request, UploadFile
from fastapi.responses import JSONResponse

from backends import cpu_backend, mlx_backend, select_backend
from backends.base import Backend, InvalidAudio, Transcript, pcm_seconds

# MLX remains importable through the original contract-test hooks.
_check_guard_features = mlx_backend._check_guard_features
_transcribe_bounded = mlx_backend.infer
_backend: Backend = mlx_backend
_guard_ok = False

model = None
# Serialize inference calls (MLX Metal concurrent safety unverified).
# Re-created in lifespan so each server instance binds it to its own loop.
inference_semaphore = asyncio.Semaphore(1)

MODEL_REPO = os.getenv(mlx_backend.model_env, mlx_backend.default_repo)
_model_key = hashlib.sha256(MODEL_REPO.encode()).hexdigest()


def _env_float(key: str, default: float) -> float:
    try:
        return float(os.environ.get(key, "") or default)
    except ValueError:
        return default


# --- runaway guard config ----------------------------------------------------
# Normal speech (task 1059 replay, 2444 clips): p99 5.3, max 6.8 CJK chars +
# Latin words per audio second. 5/s + 32 (review R2, task 1072): on the 2454-clip
# replay no normal clip reaches the cap (min margin 17 tokens, densest 2.9 s / 30
# tokens), while a 4.34 s runaway is cut at 54 tokens (11.75 units/s, under the
# 12/s runaway line). 8/s left that clip at 14.75 units/s.
ASR_TOKENS_PER_SEC = _env_float("ASR_TOKENS_PER_SEC", 5.0)
# Whisper's multilingual tokenizer can use multiple tokens per CJK character.
CPU_TOKENS_PER_SEC = _env_float("ASR_TOKENS_PER_SEC", 12.0)
ASR_TOKENS_BASE = int(_env_float("ASR_TOKENS_BASE", 32))
ASR_TOKENS_CAP = int(_env_float("ASR_TOKENS_CAP", 8192))
# Meeting jobs (/v1/jobs, 60 s chunks of continuous speech) are denser.
ASR_JOB_TOKENS_PER_SEC = _env_float("ASR_JOB_TOKENS_PER_SEC", 16.0)
# New providers accept short PCM dictation. Keep legacy MLX input unchanged.
ASR_SYNC_MAX_BYTES = int(os.getenv("ASR_SYNC_MAX_BYTES", str(16 * 1024**2)))
ASR_SYNC_MAX_SECONDS = _env_float("ASR_SYNC_MAX_SECONDS", 300.0)
# Wall-clock ceiling per sync request: max(this, audio seconds x 1.0).
ASR_SYNC_DEADLINE_S = _env_float("ASR_SYNC_DEADLINE_S", 10.0)
ASR_JOB_CHUNK_DEADLINE_S = _env_float("ASR_JOB_CHUNK_DEADLINE_S", 90.0)
# How often the sync endpoint checks whether the client is still connected.
ASR_DISCONNECT_POLL_S = _env_float("ASR_DISCONNECT_POLL_S", 0.2)

_CJK = re.compile(r"[\u4e00-\u9fff]")
_LATIN = re.compile(r"[A-Za-zÀ-ỹ]+")


def sync_rate() -> float:
    return CPU_TOKENS_PER_SEC if _backend is cpu_backend else ASR_TOKENS_PER_SEC


def max_tokens_for(seconds: float, rate: float = ASR_TOKENS_PER_SEC,
                   base: int = ASR_TOKENS_BASE, cap: int = ASR_TOKENS_CAP) -> int:
    """Output-token budget for `seconds` of audio: min(cap, ceil(rate*s) + base)."""
    s = seconds if seconds > 0 else 0.0  # NaN/neg -> 0
    return int(max(1, min(cap, math.ceil(rate * s) + base)))


def count_units(text: str) -> int:
    """CJK characters + Latin words (the 55/1059 runaway metric, not len())."""
    text = text or ""
    return len(_CJK.findall(text)) + len(_LATIN.findall(text))


def audio_seconds(path: str, nbytes: int | None = None) -> float:
    """Duration read from the file header (never trust the client); falls back
    to a 16 kHz mono PCM_16 byte estimate when the header is unreadable."""
    with suppress(ImportError, ValueError, RuntimeError, OSError):
        import soundfile as sf
        info = sf.info(path)
        if info.samplerate > 0 and info.frames >= 0:
            return info.frames / info.samplerate
    if nbytes is None:
        try:
            nbytes = os.path.getsize(path)
        except OSError:
            nbytes = 0
    return max(0, nbytes - 44) / 32000.0


# --- dedicated MLX thread ------------------------------------------------------
# mlx-audio decodes on a thread-local stream (mlx_audio/lm/generate.py
# `new_thread_local_stream`): loading on one thread and decoding on a random
# pool thread is what broke the old `asyncio.to_thread` attempt. Load + every
# inference are pinned to this single thread instead.
_mlx_executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="mlx-asr")


def _submit_on_mlx(fn, *args, **kwargs):
    loop = asyncio.get_running_loop()
    return loop.run_in_executor(_mlx_executor, functools.partial(fn, *args, **kwargs))


async def _on_mlx(fn, *args, **kwargs):
    return await _submit_on_mlx(fn, *args, **kwargs)


async def _run_inference(current_model, path, *, cancel, request=None, **kwargs):
    """Keep file and slot ownership until the actual executor call has finished."""
    future = _submit_on_mlx(_infer, current_model, path, cancel=cancel, **kwargs)
    try:
        if request is None:
            return await asyncio.shield(future), False
        result, gone = await _wait_or_disconnect(future, request, ASR_DISCONNECT_POLL_S)
        if gone:
            cancel.set()
            result = await asyncio.shield(future)
        return result, gone
    finally:
        # asyncio cancellation does not stop a running executor thread. Also
        # tolerate repeated shutdown cancellations while a native file is open.
        if not future.done():
            cancel.set()
            while not future.done():
                with suppress(asyncio.CancelledError):
                    await asyncio.wait({future})
        if not future.cancelled():
            future.exception()  # observe a late exception without masking cancellation


def _load_model(repo: str):
    return _backend.load(repo)


def _infer(m, audio_path: str, *, max_tokens: int, deadline_s: float | None,
           cancel: threading.Event | None, system_prompt: str | None) -> Transcript:
    infer = _backend.infer
    if _backend is mlx_backend and not _guard_ok:
        infer = mlx_backend.infer_degraded
    return infer(m, audio_path, max_tokens=max_tokens, deadline_s=deadline_s,
                 cancel=cancel, system_prompt=system_prompt)


# --- live counters for /health ------------------------------------------------
_busy = 0
_queued = 0


def _log_infer(endpoint: str, *, audio_s: float, max_tokens: int, r: Transcript | None,
               queue_s: float, infer_s: float, stopped: str | None = None) -> None:
    """One line per inference, no transcript text."""
    chars = len(r.text) if r is not None else 0
    units = count_units(r.text) if r is not None else 0
    print(f"[LocalASR] infer endpoint={endpoint} audio_s={audio_s:.2f} max_tokens={max_tokens} "
          f"gen_tokens={r.generation_tokens if r is not None else 0} chars={chars} "
          f"units_per_s={(units / audio_s) if audio_s > 0 else 0:.2f} queue_s={queue_s:.3f} "
          f"infer_s={infer_s:.3f} stopped={stopped or (r.stopped if r is not None else '-')}",
          flush=True)

# ---------------------------------------------------------------------------
# Async transcription jobs (additive; sync /v1/audio/transcriptions untouched)
# ---------------------------------------------------------------------------
# Long-audio jobs: upload once, poll for progress, resume across crashes.
# All config has defaults so the LaunchAgent needs no changes to work.
JOBS_DIR = os.environ.get("ASR_JOBS_DIR") or os.path.join(os.getcwd(), "jobs")
JOB_CHUNK_SECONDS = int(os.environ.get("ASR_JOB_CHUNK_SECONDS", "60"))
JOB_RETENTION_DAYS = int(os.environ.get("ASR_JOB_RETENTION_DAYS", "7"))
JOB_MAX_BYTES = int(os.environ.get("ASR_JOB_MAX_BYTES", str(2 * 1024 ** 3)))
FFMPEG_BIN = os.environ.get("FFMPEG_BIN") or shutil.which("ffmpeg") or "ffmpeg"
# Hard ceiling on any single ffmpeg decode. AAC decode is far faster than
# realtime (2h audio ≈ 30-60s), so 600s is extremely generous; the point is to
# never let one malformed container wedge the whole worker pipeline.
FFMPEG_TIMEOUT = float(os.environ.get("ASR_FFMPEG_TIMEOUT", "600"))

# One background worker task drains this queue (created lazily in lifespan).
job_queue: "asyncio.Queue[str]" = asyncio.Queue()
_worker_task: asyncio.Task | None = None
# Preserve the last durable checkpoint if even the failure report cannot be
# saved. While running, never present that stale state as an active job.
_storage_failures: set[str] = set()

# Use HF mirror for China network by default (override with HF_ENDPOINT env var)
if not os.environ.get("HF_ENDPOINT"):
    os.environ["HF_ENDPOINT"] = "https://hf-mirror.com"


# --- job path / state helpers ----------------------------------------------

def _ensure_jobs_dir():
    if os.name == "nt" and sys.version_info[:2] < (3, 13):
        # Windows support for restricted mkdir was backported to patched Python.
        if sys.version_info[:3] < (3, 11, 10) or (3, 12, 0) <= sys.version_info[:3] < (3, 12, 4):
            raise RuntimeError("Use Python 3.13+ on Windows for private job directories")
    os.makedirs(JOBS_DIR, mode=0o700, exist_ok=True)


def _private_file(path, mode):
    return open(path, mode, opener=lambda name, flags: os.open(name, flags, 0o600))


@contextmanager
def _job_temp(job_id, suffix):
    # Close before libsndfile/ffmpeg opens the file, including on Windows.
    with tempfile.NamedTemporaryFile(dir=_job_dir(job_id), suffix=suffix, delete=False) as f:
        path = f.name
    try:
        yield path
    finally:
        with suppress(FileNotFoundError):
            os.unlink(path)


def _job_dir(job_id: str) -> str:
    return os.path.join(JOBS_DIR, job_id)


def _state_path(job_id: str) -> str:
    return os.path.join(_job_dir(job_id), "state.json")


def _cancel_path(job_id: str) -> str:
    return os.path.join(_job_dir(job_id), ".cancel")


def _decoded_path(job_id: str) -> str:
    return os.path.join(_job_dir(job_id), "decoded.wav")


def _now_iso() -> str:
    return datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def _save_state(job_id: str, st: dict) -> None:
    """Atomic write: tmp + os.replace (POSIX rename) so a crash never leaves a
    half-written state.json."""
    path = _state_path(job_id)
    with _job_temp(job_id, ".tmp") as tmp:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(st, f, ensure_ascii=False)
        # A transient sharing violation can prevent replace on Windows.
        # Keep retries bounded and do not sleep on the event loop.
        for attempt in range(3):
            try:
                os.replace(tmp, path)
                return
            except PermissionError:
                if attempt == 2:
                    raise


def _load_state(job_id: str) -> dict:
    if not re.fullmatch(r"[0-9a-f]{32}", job_id):
        raise ValueError("invalid job ID")
    with open(_state_path(job_id), encoding="utf-8") as f:
        state = json.load(f)
    if not isinstance(state, dict):
        raise TypeError("invalid job state")
    return state


def _job_exists(job_id: str) -> bool:
    if not re.fullmatch(r"[0-9a-f]{32}", job_id):
        return False
    try:
        mode = os.lstat(_job_dir(job_id)).st_mode
    except FileNotFoundError:
        return False
    if not stat.S_ISDIR(mode):
        raise OSError("unexpected job directory type")
    return True


def _request_cleanup(job_id: str) -> None:
    with _private_file(_cancel_path(job_id), "wb"):
        pass


def _cleanup_job(job_id: str) -> bool:
    """Keep deletion retryable, even if audio or the directory is busy."""
    try:
        if _job_exists(job_id):
            jd = _job_dir(job_id)
            _request_cleanup(job_id)
            # Job directories are flat. Never follow symlinks or recursively
            # remove unexpected directories. Delete durable markers last.
            for name in os.listdir(jd):
                if name not in {"state.json", ".cancel"}:
                    os.unlink(os.path.join(jd, name))
            with suppress(FileNotFoundError):
                os.unlink(_state_path(job_id))
            os.unlink(_cancel_path(job_id))
            os.rmdir(jd)
    except OSError as exc:
        print(f"[LocalASR] Cleanup pending for job {job_id} ({type(exc).__name__})")
        return False
    _storage_failures.discard(job_id)
    return True


def _scan_job_ids() -> list:
    if not os.path.isdir(JOBS_DIR):
        return []
    out = []
    for job_id in os.listdir(JOBS_DIR):
        try:
            if _job_exists(job_id):
                out.append(job_id)
        except OSError:
            print("[LocalASR] Cannot inspect job directory")
    return out


# --- audio decode / probe / chunk (lazy soundfile import so the sync path
#     and startup never depend on soundfile being installed) -----------------

async def _ffmpeg_decode(src: str, dst: str) -> None:
    """Decode any container (CAF/AAC, m4a, WAV, ...) to 16k mono PCM_16 WAV.
    libsndfile cannot read AAC/CAF-AAC (iOS meeting audio default), so we
    normalise through ffmpeg first."""
    proc = await asyncio.create_subprocess_exec(
        FFMPEG_BIN, "-y", "-loglevel", "error",
        "-i", src, "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", dst,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
    )
    # Bound the decode: a malformed container (bad moov, corrupt duration
    # header) can hang ffmpeg forever, which would otherwise wedge the worker
    # loop and starve every queued job. On timeout kill + raise -> job failed.
    try:
        _, err = await asyncio.wait_for(proc.communicate(), timeout=FFMPEG_TIMEOUT)
    except (TimeoutError, asyncio.CancelledError) as exc:
        with suppress(ProcessLookupError):
            proc.kill()
        await proc.communicate()
        if isinstance(exc, asyncio.CancelledError):
            raise
        raise RuntimeError(f"ffmpeg decode timed out after {FFMPEG_TIMEOUT:.0f}s") from exc
    if proc.returncode != 0:
        raise RuntimeError(
            f"ffmpeg decode failed: {err.decode(errors='replace')[:500]}"
        )


def _normalized_frames(path: str) -> int:
    import soundfile as sf
    info = sf.info(path)
    if (info.format not in {"WAV", "WAVEX"} or info.subtype != "PCM_16"
            or info.samplerate != 16000 or info.channels != 1 or info.frames <= 0):
        raise ValueError("invalid normalized audio")
    return info.frames


async def _prepare_audio(job_id: str, st: dict) -> int:
    """Only reuse atomically published PCM matching a complete checkpoint."""
    decoded = _decoded_path(job_id)
    expected = st.get("total_frames")
    if expected is not None and st.get("decoded_atomic"):
        with suppress(OSError, ValueError, RuntimeError):
            if _normalized_frames(decoded) == expected:
                return expected

    # Older workers decoded directly to decoded.wav. Even a readable header
    # does not prove completion, especially before the first metadata commit.
    src = os.path.join(_job_dir(job_id), st["audio_filename"])
    with _job_temp(job_id, ".wav") as staging:
        await _ffmpeg_decode(src, staging)
        frames = _normalized_frames(staging)
        if expected is not None and frames != expected:
            raise ValueError("decoded frame count differs from checkpoint")
        os.replace(staging, decoded)
    st["decoded_atomic"] = True
    return frames


def _write_chunk_wav(src: str, dst: str, frame_start: int, frame_count: int) -> float:
    """Read exactly frame_count frames from frame_start,
    write a PCM_16 sub-wav. Returns chunk offset in seconds."""
    import soundfile as sf
    with sf.SoundFile(src) as f:
        sr = f.samplerate
        f.seek(frame_start)
        data = f.read(frame_count, dtype="float32")
    if len(data) != frame_count:
        raise ValueError("incomplete normalized audio chunk")
    sf.write(dst, data, sr, subtype="PCM_16")
    return frame_start / sr


# --- worker ----------------------------------------------------------------

def _mark_failed(job_id: str, err: str) -> None:
    st = _load_state(job_id)
    st["status"] = "failed"
    st["error"] = err
    st["updated_at"] = _now_iso()
    st["completed_at"] = st["updated_at"]
    _save_state(job_id, st)
    # Drop the large normalised wav on failure too (only original + state are
    # retained for retry/debug until DELETE / 7-day sweep).
    try:
        os.unlink(_decoded_path(job_id))
    except OSError:
        pass


# Only the event loop mutates this registry. DELETE also leaves a durable
# marker so cancellation survives a crash or an interrupted shutdown.
_active_jobs: dict[str, threading.Event] = {}


async def _process_job(job_id: str) -> None:
    global _queued, _busy
    st = _load_state(job_id)
    if st.get("status") in ("done", "failed"):
        return

    cancel = _active_jobs[job_id]
    decoded = _decoded_path(job_id)
    frames = await _prepare_audio(job_id, st)
    if cancel.is_set():
        return
    if st.get("total_frames") is None:
        st.update(sample_rate=16000, channels=1, total_frames=frames,
                  total_seconds=frames / 16000, chunk_seconds=JOB_CHUNK_SECONDS,
                  total_chunks=math.ceil(frames / (JOB_CHUNK_SECONDS * 16000)))
    chunk_seconds = st.get("chunk_seconds") or JOB_CHUNK_SECONDS
    chunk_frames = int(chunk_seconds * 16000)
    if (st["sample_rate"] != 16000 or st["channels"] != 1
            or st["total_seconds"] != frames / 16000 or chunk_frames <= 0
            or st["total_chunks"] != math.ceil(frames / chunk_frames)
            or not 0 <= st["processed_chunk_index"] <= st["total_chunks"]):
        raise ValueError("inconsistent audio checkpoint")
    st["status"] = "processing"
    st["updated_at"] = _now_iso()
    _save_state(job_id, st)

    sr = st["sample_rate"]
    system_prompt = (st.get("context") or st.get("prompt") or "").strip() or None

    # Resume from processed_chunk_index; completed chunks are never recomputed.
    for i in range(st["processed_chunk_index"], st["total_chunks"]):
        if cancel.is_set():
            return

        frame_start = i * chunk_frames
        offset = frame_start / sr
        expected_frames = min(chunk_frames, frames - frame_start)
        chunk_s = expected_frames / sr
        mt = max_tokens_for(chunk_s, rate=ASR_JOB_TOKENS_PER_SEC)

        with _job_temp(job_id, ".wav") as tmp:
            _write_chunk_wav(decoded, tmp, frame_start, expected_frames)
            current_model = model
            if current_model is None:
                raise RuntimeError("model not loaded")
            # Reuse the sync-path inference_semaphore, acquired/released PER
            # CHUNK so a long job never starves interactive sync transcriptions.
            t_q = time.monotonic()
            _queued += 1
            try:
                await inference_semaphore.acquire()
            finally:
                _queued -= 1
            try:
                _busy += 1
                t_i = time.monotonic()
                if cancel.is_set():
                    return
                result, _ = await _run_inference(
                    current_model, tmp, max_tokens=mt, cancel=cancel,
                    deadline_s=ASR_JOB_CHUNK_DEADLINE_S, system_prompt=system_prompt)
                _log_infer("job", audio_s=chunk_s, max_tokens=mt, r=result,
                           queue_s=t_i - t_q, infer_s=time.monotonic() - t_i)
            finally:
                _busy -= 1
                inference_semaphore.release()

        # No await between this check and the atomic checkpoint. Never merge
        # partial windows or charge the entire chunk on an interrupted decode.
        if cancel.is_set() or os.path.exists(_cancel_path(job_id)):
            return
        if result.stopped == "max_tokens" and _backend is mlx_backend:
            # Legacy MLX jobs deliver capped output. Make truncation observable.
            st.setdefault("truncated_chunks", []).append(i)
        elif result.stopped != "eos":
            raise RuntimeError(f"incomplete chunk {i}: {result.stopped}")

        # Generic merge: add the chunk offset to every returned segment.
        # (MLX returns a single coarse [0, chunk_dur] segment; adding the
        # offset keeps timestamps monotonic and gap-free across chunks.)
        for s in (getattr(result, "segments", None) or []):
            seg = s if isinstance(s, dict) else getattr(s, "__dict__", {})
            if seg.get("start") is None or seg.get("end") is None:
                continue
            st["segments"].append({
                "start": float(seg["start"]) + offset,
                "end": float(seg["end"]) + offset,
                "text": (seg.get("text") or "").strip(),
            })

        st["processed_chunk_index"] = i + 1
        st["processed_seconds"] = min(
            (i + 1) * chunk_seconds, st["total_seconds"]
        )
        st["progress"] = (
            st["processed_seconds"] / st["total_seconds"]
            if st["total_seconds"] else 1.0
        )
        st["updated_at"] = _now_iso()
        _save_state(job_id, st)  # per-chunk atomic checkpoint

    if cancel.is_set() or os.path.exists(_cancel_path(job_id)):
        return
    st["status"] = "done"
    st["progress"] = 1.0
    st["processed_seconds"] = st["total_seconds"]
    st["completed_at"] = _now_iso()
    st["updated_at"] = st["completed_at"]
    st["text"] = "".join(x["text"] for x in st["segments"])
    _save_state(job_id, st)

    # Drop the (large) normalised wav; keep original + state for retention.
    try:
        os.unlink(decoded)
    except OSError:
        pass


_last_cleanup_ts = 0.0


def _record_failure(job_id: str, exc: Exception) -> None:
    """A broken state file must never terminate the shared queue consumer."""
    try:
        if _job_exists(job_id):
            _mark_failed(job_id, repr(exc))
    except Exception as write_error:  # noqa: BLE001 - isolate the second failure too
        _storage_failures.add(job_id)
        print(f"[LocalASR] Job {job_id}: failure state unavailable "
              f"({type(exc).__name__}, {type(write_error).__name__})")


async def _worker_loop() -> None:
    global _last_cleanup_ts
    while True:
        job_id = await job_queue.get()
        _active_jobs[job_id] = threading.Event()
        try:
            if _job_exists(job_id) and not os.path.exists(_cancel_path(job_id)):
                await _process_job(job_id)
        except Exception as exc:  # noqa: BLE001
            if not os.path.exists(_cancel_path(job_id)):
                _record_failure(job_id, exc)
        finally:
            _active_jobs.pop(job_id)
            if os.path.exists(_cancel_path(job_id)):
                _cleanup_job(job_id)
            job_queue.task_done()
        if time.time() - _last_cleanup_ts > 86400:
            _last_cleanup_ts = time.time()
            try:
                _cleanup_expired()
            except OSError as exc:
                print(f"[LocalASR] Cleanup failed ({type(exc).__name__})")


def _cleanup_expired() -> None:
    cutoff = time.time() - JOB_RETENTION_DAYS * 86400
    for job_id in _scan_job_ids():
        try:
            state_path = _state_path(job_id)
            try:
                modified = os.path.getmtime(state_path)
            except FileNotFoundError:
                # Orphan from an interrupted upload. Age gate protects POST.
                if os.path.getmtime(_job_dir(job_id)) < cutoff:
                    _cleanup_job(job_id)
                continue
            if modified < cutoff and _load_state(job_id).get("status") in ("done", "failed"):
                _cleanup_job(job_id)
        except (OSError, ValueError, TypeError):
            print(f"[LocalASR] Cannot inspect job {job_id}")


def _requeue_interrupted() -> None:
    for job_id in _scan_job_ids():
        if os.path.exists(_cancel_path(job_id)):
            _cleanup_job(job_id)
            continue
        try:
            st = _load_state(job_id)
            if st.get("status") not in ("queued", "processing"):
                continue
            if "model_key" not in st:
                print(f"[LocalASR] WARNING: legacy job {job_id} has no model identity")
                st.update(engine=_backend.engine, model_key=_model_key)
            elif st.get("engine") != _backend.engine or st["model_key"] != _model_key:
                _mark_failed(job_id, "ASR backend/model changed. Resubmit the original audio.")
                continue
            st["status"] = "queued"
            st["updated_at"] = _now_iso()
            _save_state(job_id, st)
            _storage_failures.discard(job_id)
            job_queue.put_nowait(job_id)
        except (OSError, ValueError, TypeError) as exc:
            _storage_failures.add(job_id)
            print(f"[LocalASR] Cannot restore job {job_id} ({type(exc).__name__})")


def _worker_unavailable() -> bool:
    return _worker_task is not None and _worker_task.done()


@asynccontextmanager
async def lifespan(app: FastAPI):
    global model, _backend, _guard_ok, inference_semaphore, job_queue, _model_key, _worker_task
    # Bind loop-scoped primitives to this server's loop (tests start several).
    inference_semaphore = asyncio.Semaphore(1)
    job_queue = asyncio.Queue()

    _backend = await _on_mlx(select_backend, os.getenv("ASR_BACKEND", "auto"))
    repo = os.getenv(_backend.model_env, _backend.default_repo)
    print(f"[LocalASR] Loading {_backend.engine} model: {repo}")
    model = await _on_mlx(_load_model, repo)
    app.state.model_id = cpu_backend.model_id_for(repo) if _backend is cpu_backend else _backend.model_id
    _model_key = hashlib.sha256(repo.encode()).hexdigest()
    missing = _check_guard_features(model) if _backend is mlx_backend else []
    _guard_ok = not missing
    if missing:
        print(f"[LocalASR] WARNING: runaway guard degraded (missing {missing}); "
              f"falling back to generate_transcription(max_tokens=...) without "
              f"deadline / disconnect stop")
    print(f"[LocalASR] Runaway guard: max_tokens=min({ASR_TOKENS_CAP}, "
          f"ceil({sync_rate():g}*s)+{ASR_TOKENS_BASE}) sync, "
          f"{ASR_JOB_TOKENS_PER_SEC:g}/s jobs; deadline max({ASR_SYNC_DEADLINE_S:g}s, audio) "
          f"sync, {ASR_JOB_CHUNK_DEADLINE_S:g}s job chunk; bounded={'on' if _guard_ok else 'off'}; "
          f"inference thread=dedicated")

    # Async-job worker: only active while jobs exist; idle cost = one suspended
    # `await queue.get()`. Recover crash orphans + purge expired before start.
    _ensure_jobs_dir()
    if not shutil.which(FFMPEG_BIN) and not os.path.isfile(FFMPEG_BIN):
        print(f"[LocalASR] WARNING: ffmpeg not found at '{FFMPEG_BIN}' — "
              f"async jobs will fail")
    global _last_cleanup_ts
    _cleanup_expired()
    _last_cleanup_ts = time.time()
    _storage_failures.clear()
    _requeue_interrupted()
    _worker_task = asyncio.create_task(_worker_loop())
    print(f"[LocalASR] Async-job worker started (JOBS_DIR={JOBS_DIR}, "
          f"chunk={JOB_CHUNK_SECONDS}s)")

    try:
        yield
    finally:
        _worker_task.cancel()
        with suppress(asyncio.CancelledError):
            await _worker_task
        _worker_task = None
        model = None
        print("[LocalASR] Model unloaded")


app = FastAPI(title="Local ASR Service", lifespan=lifespan)


async def _wait_or_disconnect(fut, request: Request | None, poll_s: float):
    """Await `fut`; every poll_s check whether the client went away.
    Returns (done_result, disconnected)."""
    while True:
        done, _ = await asyncio.wait({fut}, timeout=poll_s)
        if done:
            return fut.result(), False
        if request is not None and await request.is_disconnected():
            return None, True


@app.post("/v1/audio/transcriptions")
async def transcribe(
    request: Request,
    file: Annotated[UploadFile, File()],
    model_name: str = Form("Qwen3-ASR-1.7B", alias="model"),
    context: str | None = Form(None),
    prompt: str | None = Form(None),
):
    """
    Accept multipart audio file, return transcribed text.
    Response format compatible with vLLM/OpenAI: {"text": "..."}

    Hotwords are optional. Prefer the context field, falling back to prompt.
    MLX and Transformers use a prompt, sherpa-onnx extracts hotwords, and
    faster-whisper uses the text as its initial prompt.

    Extra response fields (additive): `stopped` (eos / max_tokens / repetition / deadline /
    cancelled), `generation_tokens`, `max_tokens`.
    """
    global _busy, _queued
    # Qwen3-ASR official hotword-biasing path = system-prompt context tokens.
    # Prefer `context`; fall back to OpenAI-style `prompt`. Empty/whitespace -> None.
    system_prompt = (context or prompt or "").strip() or None

    too_long = {"error": "Sync limit exceeded. Use /v1/jobs for long recordings."}
    if _backend is mlx_backend:
        audio_bytes = await file.read()
    else:
        audio_bytes = await file.read(ASR_SYNC_MAX_BYTES + 1)
        if len(audio_bytes) > ASR_SYNC_MAX_BYTES:
            return JSONResponse(status_code=413, content=too_long)

    suffix = os.path.splitext(file.filename or "audio.wav")[1] or ".wav"
    tmp_path = None
    acquired = False
    try:
        try:
            with tempfile.NamedTemporaryFile(suffix=suffix, delete=False) as tmp:
                tmp_path = tmp.name
                tmp.write(audio_bytes)
        except OSError:
            return JSONResponse(status_code=503, content={"error": "audio storage unavailable"})

        current_model = model
        if current_model is None:
            return JSONResponse(
                status_code=503,
                content={"error": "Model not loaded yet"},
            )

        if _backend is mlx_backend:
            secs = audio_seconds(tmp_path, len(audio_bytes))
        else:
            secs = pcm_seconds(tmp_path)
            if secs > ASR_SYNC_MAX_SECONDS:
                return JSONResponse(status_code=413, content=too_long)
        mt = max_tokens_for(secs, rate=sync_rate())
        deadline = max(ASR_SYNC_DEADLINE_S, secs * 1.0)
        cancel = threading.Event()

        # Queue: wait for the single inference slot, but drop the request as
        # soon as the client is gone (bridge 5 s / 10 s timeouts).
        t_q = time.monotonic()
        _queued += 1
        acq = asyncio.create_task(inference_semaphore.acquire())
        try:
            _, gone = await _wait_or_disconnect(acq, request, ASR_DISCONNECT_POLL_S)
            if not gone and request is not None and await request.is_disconnected():
                # The slot freed up before the next disconnect poll, but the client
                # already left (review R1-02): give the slot back, do not infer.
                gone = True
            if gone:
                _log_infer("sync", audio_s=secs, max_tokens=mt, r=None,
                           queue_s=time.monotonic() - t_q, infer_s=0.0, stopped="dropped")
                return JSONResponse(status_code=499, content={"error": "client disconnected"})
            acquired = True
        finally:
            _queued -= 1
            if not acquired:
                acq.cancel()
                if acq.done() and not acq.cancelled() and acq.exception() is None:
                    inference_semaphore.release()

        _busy += 1
        t_i = time.monotonic()
        try:
            result, gone = await _run_inference(
                current_model, tmp_path, max_tokens=mt, deadline_s=deadline,
                cancel=cancel, system_prompt=system_prompt, request=request)
        finally:
            _busy -= 1
        _log_infer("sync", audio_s=secs, max_tokens=mt, r=result,
                   queue_s=t_i - t_q, infer_s=time.monotonic() - t_i)
        if gone:
            return JSONResponse(status_code=499, content={"error": "client disconnected"})

        if not hasattr(result, "text"):
            raise ValueError(f"Unexpected result type: {type(result)}")
        text = result.text

        # Additively expose segment timestamps (non-breaking: existing clients
        # read only `text` and ignore the extra `segments` key). Guard if absent.
        segments = []
        for s in (getattr(result, "segments", None) or []):
            seg = s if isinstance(s, dict) else getattr(s, "__dict__", {})
            start = seg.get("start")
            end = seg.get("end")
            if start is None or end is None:
                continue
            segments.append({
                "start": float(start),
                "end": float(end),
                "text": (seg.get("text") or "").strip(),
            })
    except InvalidAudio as exc:
        return JSONResponse(status_code=400, content={"error": str(exc)})
    except Exception as e:  # noqa: BLE001 - provider exceptions map to HTTP 500
        return JSONResponse(
            status_code=500,
            content={"error": f"Transcription failed: {e!s}"},
        )
    finally:
        if acquired:
            inference_semaphore.release()
        if tmp_path is not None:
            os.unlink(tmp_path)

    return {"text": text.strip(), "segments": segments, "stopped": result.stopped,
            "generation_tokens": int(result.generation_tokens), "max_tokens": mt}


@app.get("/v1/models")
async def list_models():
    """vLLM-compatible model list endpoint."""
    return {
        "object": "list",
        "data": [
            {
                "id": app.state.model_id,
                "object": "model",
                "owned_by": _backend.owner,
            }
        ],
    }


@app.get("/health")
async def health():
    """Simple health check (served by the event loop even while decoding).
    `busy` = inferences running, `queued` = requests waiting for the slot."""
    data = {"status": "ok", "engine": _backend.engine, "busy": _busy, "queued": _queued}
    if _worker_unavailable():
        data.update(status="degraded", error="job worker unavailable")
        return JSONResponse(status_code=503, content=data)
    return data


# ---------------------------------------------------------------------------
# Async transcription job endpoints (additive)
# ---------------------------------------------------------------------------

def _job_storage_unavailable():
    return JSONResponse(status_code=503, content={"error": "job storage unavailable"})


@app.post("/v1/jobs")
async def create_job(
    file: Annotated[UploadFile, File()],
    model_name: str = Form("Qwen3-ASR-1.7B", alias="model"),
    context: str | None = Form(None),
    prompt: str | None = Form(None),
):
    """Submit whole audio, create an async transcription job.

    Streams the upload to disk, writes state.json(queued), enqueues, and returns
    the job_id **immediately** — no ffmpeg decode, no probe, no inference on the
    request path. This keeps POST bounded by upload time only, so a slow decode
    of a multi-hour recording can never make the client's request time out into
    an unrecoverable orphan (there is no list endpoint). The worker decodes +
    probes on first touch and fills in total_seconds/total_chunks/sample_rate
    (null until then). Poll GET /v1/jobs/{job_id} for progress.
    """
    if _worker_unavailable():
        return JSONResponse(status_code=503, content={"error": "job worker unavailable"})
    # Fail fast + honestly if ffmpeg is missing: the audio is fine, the service
    # is not (503, not a 400 "unreadable audio"). Decode still runs in worker.
    if not shutil.which(FFMPEG_BIN) and not os.path.isfile(FFMPEG_BIN):
        return JSONResponse(
            status_code=503, content={"error": "ffmpeg unavailable"}
        )

    job_id = uuid.uuid4().hex
    jd = _job_dir(job_id)
    try:
        os.mkdir(jd, mode=0o700)
    except OSError:
        # A colliding directory belongs to another job. Never clean it up.
        return _job_storage_unavailable()

    ext = os.path.splitext(file.filename or "audio.wav")[1] or ".wav"
    audio_filename = "audio" + ext
    audio_path = os.path.join(jd, audio_filename)
    size = 0
    try:
        with _private_file(audio_path, "xb") as out:
            while True:
                buf = await file.read(1024 * 1024)
                if not buf:
                    break
                size += len(buf)
                if size > JOB_MAX_BYTES:
                    out.close()
                    _cleanup_job(job_id)
                    return JSONResponse(
                        status_code=413, content={"error": "audio too large"}
                    )
                out.write(buf)
    except asyncio.CancelledError:
        _cleanup_job(job_id)
        raise
    except OSError:
        _cleanup_job(job_id)
        return _job_storage_unavailable()
    except Exception as e:  # noqa: BLE001
        _cleanup_job(job_id)
        return JSONResponse(
            status_code=400, content={"error": f"upload failed: {e}"}
        )

    # Decode + probe are deferred to the worker (see docstring). total_* start
    # null; the worker fills them on first touch. chunk_seconds is known config.
    now = _now_iso()
    st = {
        "schema_version": 1,
        "job_id": job_id,
        "status": "queued",
        "model": model_name,
        "engine": _backend.engine,
        "model_key": _model_key,
        "context": context.strip() if (context and context.strip()) else None,
        "prompt": prompt.strip() if (prompt and prompt.strip()) else None,
        "audio_filename": audio_filename,
        "sample_rate": None,
        "channels": None,
        "total_frames": None,
        "total_seconds": None,
        "chunk_seconds": JOB_CHUNK_SECONDS,
        "total_chunks": None,
        "processed_chunk_index": 0,
        "processed_seconds": 0.0,
        "progress": 0.0,
        "segments": [],
        "text": "",
        "error": None,
        "created_at": now,
        "updated_at": now,
        "completed_at": None,
    }
    if _worker_unavailable():
        _cleanup_job(job_id)
        return JSONResponse(status_code=503, content={"error": "job worker unavailable"})
    try:
        _save_state(job_id, st)
    except OSError:
        _cleanup_job(job_id)
        return _job_storage_unavailable()
    job_queue.put_nowait(job_id)

    return {
        "job_id": job_id,
        "status": "queued",
        "total_seconds": None,
        "total_chunks": None,
        "chunk_seconds": JOB_CHUNK_SECONDS,
        "sample_rate": None,
        "channels": None,
        "created_at": now,
    }


@app.get("/v1/jobs/{job_id}")
async def get_job(job_id: str):
    """Poll job status + collect partial/full results (full state.json)."""
    try:
        if not _job_exists(job_id):
            return JSONResponse(status_code=404, content={"error": "unknown job"})
        if job_id not in _active_jobs and os.path.exists(_cancel_path(job_id)):
            return _cleanup_pending()
        if job_id in _storage_failures:
            return _state_unavailable()
        return _load_state(job_id)
    except (OSError, ValueError, TypeError):
        return _state_unavailable()


def _state_unavailable():
    return JSONResponse(status_code=503, content={"error": "job state unavailable"})


def _cleanup_pending():
    return JSONResponse(status_code=503, content={
        "deleted": False, "error": "job cleanup pending, retry DELETE",
    })


@app.delete("/v1/jobs/{job_id}")
async def delete_job(job_id: str):
    """Allow retries even when the state file was lost during partial cleanup."""
    try:
        if not _job_exists(job_id):
            return JSONResponse(status_code=404, content={"error": "unknown job"})
        if job_id in _active_jobs:
            _request_cleanup(job_id)
            _active_jobs[job_id].set()
            return {"deleted": True, "was_processing": True}
    except OSError:
        return _cleanup_pending()
    if not _cleanup_job(job_id):
        return _cleanup_pending()
    return {"deleted": True}


if __name__ == "__main__":
    import argparse

    parser = argparse.ArgumentParser(
        description="启动本地语音识别服务，监听 127.0.0.1:19527。"
    )
    parser.add_argument(
        "--backend", choices=("auto", "mlx", "transformers", "sherpa", "cpu"),
        help="选择推理后端。未指定时读取 ASR_BACKEND，默认为 auto。"
             "mlx 用于 Apple Silicon，transformers 用于兼容 GPU，"
             "sherpa 和 cpu 分别在 CPU 上运行 Qwen3-ASR 和 faster-whisper。",
    )
    args = parser.parse_args()
    if args.backend:
        os.environ["ASR_BACKEND"] = args.backend
    uvicorn.run(
        app,
        host="127.0.0.1",
        port=19527,
        log_level="info",
    )
