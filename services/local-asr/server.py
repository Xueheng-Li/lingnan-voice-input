"""OpenAI-compatible ASR with one dedicated model thread for sync and jobs."""

import asyncio
import functools
import hashlib
import json
import math
import os
import re
import shutil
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

from backends import mlx_backend, select_backend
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
        os.replace(tmp, path)


def _load_state(job_id: str) -> dict:
    if not re.fullmatch(r"[0-9a-f]{32}", job_id):
        raise ValueError("invalid job ID")
    with open(_state_path(job_id), encoding="utf-8") as f:
        return json.load(f)


def _cleanup_job(job_id: str) -> None:
    shutil.rmtree(_job_dir(job_id), ignore_errors=True)


def _scan_job_ids() -> list:
    if not os.path.isdir(JOBS_DIR):
        return []
    out = []
    for d in os.listdir(JOBS_DIR):
        if os.path.isdir(_job_dir(d)) and os.path.exists(_state_path(d)):
            out.append(d)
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


def _probe(path: str):
    import soundfile as sf
    with sf.SoundFile(path) as f:
        return f.samplerate, f.channels, f.frames


def _write_chunk_wav(src: str, dst: str, frame_start: int, frame_count: int) -> float:
    """Read frame_count frames from frame_start (short read on last chunk),
    write a PCM_16 sub-wav. Returns chunk offset in seconds."""
    import soundfile as sf
    with sf.SoundFile(src) as f:
        sr = f.samplerate
        f.seek(frame_start)
        data = f.read(frame_count, dtype="float32")
    sf.write(dst, data, sr, subtype="PCM_16")
    return frame_start / sr


# --- worker ----------------------------------------------------------------

def _mark_failed(job_id: str, err: str) -> None:
    try:
        st = _load_state(job_id)
    except (OSError, ValueError):
        return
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
    src = os.path.join(_job_dir(job_id), st["audio_filename"])

    # Only publish a complete normalized file. Interrupted ffmpeg runs must
    # never become the source of a shorter, apparently successful resumed job.
    if not os.path.exists(decoded):
        with _job_temp(job_id, ".wav") as staging:
            await _ffmpeg_decode(src, staging)
            os.replace(staging, decoded)
    if cancel.is_set():
        return

    # Decode + probe happen HERE (moved out of POST) so a slow decode of a long
    # recording can never make the client's POST request time out into an
    # unrecoverable orphan. total_* stay null in state.json until the worker
    # fills them in on first touch; GET tolerates the nulls (queued/processing).
    if st.get("total_frames") is None:
        # First real touch: normalise then probe duration metadata.
        sr, ch, frames = _probe(decoded)
        if frames <= 0:
            raise RuntimeError("unreadable audio: zero-length")
        st["sample_rate"] = sr
        st["channels"] = ch
        st["total_frames"] = frames
        st["total_seconds"] = frames / sr
        st["chunk_seconds"] = JOB_CHUNK_SECONDS
        st["total_chunks"] = max(
            1, math.ceil(frames / (JOB_CHUNK_SECONDS * sr))
        )
        st["updated_at"] = _now_iso()
        _save_state(job_id, st)
    st["status"] = "processing"
    st["updated_at"] = _now_iso()
    _save_state(job_id, st)

    sr = st["sample_rate"]
    # Use the chunk size recorded on the job (coherent with total_chunks even if
    # the env default changed between runs).
    chunk_seconds = st.get("chunk_seconds") or JOB_CHUNK_SECONDS
    chunk_frames = int(chunk_seconds * sr)
    system_prompt = (st.get("context") or st.get("prompt") or "").strip() or None

    # Resume from processed_chunk_index; completed chunks are never recomputed.
    for i in range(st["processed_chunk_index"], st["total_chunks"]):
        if cancel.is_set():
            return

        frame_start = i * chunk_frames
        offset = frame_start / sr
        chunk_s = min(chunk_frames, max(0, st["total_frames"] - frame_start)) / sr
        mt = max_tokens_for(chunk_s, rate=ASR_JOB_TOKENS_PER_SEC)

        with _job_temp(job_id, ".wav") as tmp:
            _write_chunk_wav(decoded, tmp, frame_start, chunk_frames)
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


async def _worker_loop() -> None:
    global _last_cleanup_ts
    while True:
        job_id = await job_queue.get()
        _active_jobs[job_id] = threading.Event()
        try:
            if not os.path.exists(_cancel_path(job_id)):
                await _process_job(job_id)
        except Exception as e:  # noqa: BLE001
            if not os.path.exists(_cancel_path(job_id)):
                _mark_failed(job_id, repr(e))
        finally:
            _active_jobs.pop(job_id)
            if os.path.exists(_cancel_path(job_id)):
                _cleanup_job(job_id)
            job_queue.task_done()
        # Opportunistic daily purge (LaunchAgent may run for weeks without a
        # restart, and startup-only cleanup would let done/failed jobs pile up).
        if time.time() - _last_cleanup_ts > 86400:
            _last_cleanup_ts = time.time()
            try:
                _cleanup_expired()
            except OSError as exc:
                print(f"[LocalASR] Cleanup failed: {exc}")


def _cleanup_expired() -> None:
    cutoff = time.time() - JOB_RETENTION_DAYS * 86400
    for job_id in _scan_job_ids():
        try:
            st = _load_state(job_id)
        except (OSError, ValueError):
            print(f"[LocalASR] Cannot read job {job_id}")
            continue
        if st.get("status") in ("done", "failed") and os.path.getmtime(_state_path(job_id)) < cutoff:
            _cleanup_job(job_id)
    # Sweep orphan dirs with no state.json at all (crash between makedirs and
    # the first _save_state). _scan_job_ids requires state.json, so these would
    # otherwise never be scanned nor cleaned -> permanent leak. Age-gated by the
    # same retention cutoff so an in-flight POST is never clobbered.
    if os.path.isdir(JOBS_DIR):
        for d in os.listdir(JOBS_DIR):
            if not re.fullmatch(r"[0-9a-f]{32}", d):
                continue
            jd = _job_dir(d)
            if os.path.isdir(jd) and not os.path.exists(_state_path(d)):
                try:
                    if os.path.getmtime(jd) < cutoff:
                        shutil.rmtree(jd, ignore_errors=True)
                except OSError:
                    pass


def _requeue_interrupted() -> None:
    for job_id in _scan_job_ids():
        try:
            st = _load_state(job_id)
        except (OSError, ValueError):
            print(f"[LocalASR] Cannot read job {job_id}")
            continue
        if os.path.exists(_cancel_path(job_id)):
            _cleanup_job(job_id)
        elif st.get("status") in ("queued", "processing"):
            if "model_key" not in st:
                # Schema v1 predates provider tracking. Keep legacy recovery
                # possible, recording the chosen engine for future resumes.
                print(f"[LocalASR] WARNING: legacy job {job_id} has no model identity")
                st.update(engine=_backend.engine, model_key=_model_key)
            elif st.get("engine") != _backend.engine or st["model_key"] != _model_key:
                _mark_failed(job_id, "ASR backend/model changed. Resubmit the original audio.")
                continue
            st["status"] = "queued"
            st["updated_at"] = _now_iso()
            _save_state(job_id, st)
            job_queue.put_nowait(job_id)


@asynccontextmanager
async def lifespan(app: FastAPI):
    global model, _backend, _guard_ok, inference_semaphore, job_queue, _model_key
    # Bind loop-scoped primitives to this server's loop (tests start several).
    inference_semaphore = asyncio.Semaphore(1)
    job_queue = asyncio.Queue()

    _backend = await _on_mlx(select_backend, os.getenv("ASR_BACKEND", "auto"))
    repo = os.getenv(_backend.model_env, _backend.default_repo)
    print(f"[LocalASR] Loading {_backend.engine} model: {repo}")
    model = await _on_mlx(_load_model, repo)
    _model_key = hashlib.sha256(repo.encode()).hexdigest()
    missing = _check_guard_features(model) if _backend is mlx_backend else []
    _guard_ok = not missing
    if missing:
        print(f"[LocalASR] WARNING: runaway guard degraded (missing {missing}); "
              f"falling back to generate_transcription(max_tokens=...) without "
              f"deadline / disconnect stop")
    print(f"[LocalASR] Runaway guard: max_tokens=min({ASR_TOKENS_CAP}, "
          f"ceil({ASR_TOKENS_PER_SEC:g}*s)+{ASR_TOKENS_BASE}) sync, "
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
    _requeue_interrupted()
    worker_task = asyncio.create_task(_worker_loop())
    print(f"[LocalASR] Async-job worker started (JOBS_DIR={JOBS_DIR}, "
          f"chunk={JOB_CHUNK_SECONDS}s)")

    try:
        yield
    finally:
        worker_task.cancel()
        with suppress(asyncio.CancelledError):
            await worker_task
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

    Optional `context` (or `prompt`) form field: hotword / domain text injected
    as the Qwen3-ASR *system prompt* to bias recognition toward proper nouns.
    Backward compatible: when both are absent, behaves exactly as before.

    Extra response fields (additive): `stopped` (eos / max_tokens / deadline /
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
    with tempfile.NamedTemporaryFile(suffix=suffix, delete=False) as tmp:
        tmp.write(audio_bytes)
        tmp_path = tmp.name

    acquired = False
    try:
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
        mt = max_tokens_for(secs)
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
                "id": _backend.model_id,
                "object": "model",
                "owned_by": _backend.owner,
            }
        ],
    }


@app.get("/health")
async def health():
    """Simple health check (served by the event loop even while decoding).
    `busy` = inferences running, `queued` = requests waiting for the slot."""
    return {"status": "ok", "engine": _backend.engine, "busy": _busy, "queued": _queued}


# ---------------------------------------------------------------------------
# Async transcription job endpoints (additive)
# ---------------------------------------------------------------------------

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
    # Fail fast + honestly if ffmpeg is missing: the audio is fine, the service
    # is not (503, not a 400 "unreadable audio"). Decode still runs in worker.
    if not shutil.which(FFMPEG_BIN) and not os.path.isfile(FFMPEG_BIN):
        return JSONResponse(
            status_code=503, content={"error": "ffmpeg unavailable"}
        )

    job_id = uuid.uuid4().hex
    jd = _job_dir(job_id)
    os.mkdir(jd, mode=0o700)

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
    _save_state(job_id, st)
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
        st = _load_state(job_id)
    except (OSError, ValueError):
        return JSONResponse(status_code=404, content={"error": "unknown job"})
    return st


@app.delete("/v1/jobs/{job_id}")
async def delete_job(job_id: str):
    """Delete a finished/queued job, or cancel one in progress."""
    try:
        _load_state(job_id)
    except (OSError, ValueError):
        return JSONResponse(status_code=404, content={"error": "unknown job"})
    if job_id in _active_jobs:
        # The worker also owns the input during initial ffmpeg normalization.
        with _private_file(_cancel_path(job_id), "wb"):
            pass
        _active_jobs[job_id].set()
        return {"deleted": True, "was_processing": True}
    _cleanup_job(job_id)
    return {"deleted": True}


if __name__ == "__main__":
    import argparse

    parser = argparse.ArgumentParser()
    parser.add_argument("--backend", choices=("auto", "mlx", "transformers", "cpu"))
    args = parser.parse_args()
    if args.backend:
        os.environ["ASR_BACKEND"] = args.backend
    uvicorn.run(
        app,
        host="127.0.0.1",
        port=19527,
        log_level="info",
    )
