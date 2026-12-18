"""
Local ASR server using Qwen3-ASR-1.7B via mlx-audio (Apple Silicon MLX).
Exposes OpenAI-compatible /v1/audio/transcriptions endpoint.

Runaway-decode guard:
- output length is capped by audio duration (``max_tokens_for``);
- model load and every inference run on ONE dedicated MLX thread, so the event
  loop keeps serving /health and queued requests while a decode is running;
- tokens are iterated here (``_transcribe_bounded``) with a wall-clock deadline
  and a cancel flag, so a client that gave up stops the decode at the next token.
"""

import asyncio
import functools
import json
import math
import os
import re
import shutil
import tempfile
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from contextlib import asynccontextmanager
from datetime import datetime, timezone

import uvicorn
from fastapi import FastAPI, File, Form, Request, UploadFile
from fastapi.responses import JSONResponse

# Global model reference
model = None
# Serialize inference calls (MLX Metal concurrent safety unverified).
# Re-created in lifespan so each server instance binds it to its own loop.
inference_semaphore = asyncio.Semaphore(1)

MODEL_REPO = os.environ.get(
    "MLX_ASR_MODEL", "mlx-community/Qwen3-ASR-1.7B-8bit"
)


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
    s = seconds if (seconds == seconds and seconds > 0) else 0.0  # NaN/neg -> 0
    return int(max(1, min(cap, math.ceil(rate * s) + base)))


def count_units(text: str) -> int:
    """CJK characters + Latin words (the 55/1059 runaway metric, not len())."""
    text = text or ""
    return len(_CJK.findall(text)) + len(_LATIN.findall(text))


def audio_seconds(path: str, nbytes: int | None = None) -> float:
    """Duration read from the file header (never trust the client); falls back
    to a 16 kHz mono PCM_16 byte estimate when the header is unreadable."""
    try:
        import soundfile as sf
        info = sf.info(path)
        if info.samplerate > 0 and info.frames >= 0:
            return info.frames / info.samplerate
    except Exception:  # noqa: BLE001
        pass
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


async def _on_mlx(fn, *args, **kwargs):
    loop = asyncio.get_running_loop()
    return await loop.run_in_executor(_mlx_executor, functools.partial(fn, *args, **kwargs))


def _load_model(repo: str):
    from mlx_audio.stt.utils import load_model
    return load_model(repo)


# mlx-audio internals used by the bounded path (checked once after load)
_REQUIRED_ATTRS = ("stream_generate", "_tokenizer", "extract_language", "sample_rate")
_guard_ok = False


def _check_guard_features(m) -> list:
    missing = [a for a in _REQUIRED_ATTRS if not hasattr(m, a)]
    try:
        from mlx_audio.lm.sample_utils import make_sampler  # noqa: F401
        from mlx_audio.stt.models.qwen3_asr.qwen3_asr import split_audio_into_chunks  # noqa: F401
        from mlx_audio.stt.utils import load_audio  # noqa: F401
    except Exception as e:  # noqa: BLE001
        missing.append(f"import:{type(e).__name__}")
    return missing


class Transcript:
    """Result of one bounded transcription (same text/segments as mlx-audio)."""

    def __init__(self, text, segments, generation_tokens, stopped, language=None):
        self.text = text
        self.segments = segments
        self.generation_tokens = generation_tokens
        self.stopped = stopped
        self.language = language


def _transcribe_bounded(m, audio, *, max_tokens: int, deadline_s: float | None = None,
                        cancel: threading.Event | None = None,
                        system_prompt: str | None = None,
                        clock=time.monotonic) -> Transcript:
    """Single-input path of mlx-audio 0.5.1 Qwen3ASRModel._generate_one
    (temperature 0, no repetition penalty, 1200 s chunks, batch_size 1), but
    iterating stream_generate here so a deadline / cancel stops the decode at
    the next token. stopped in {eos, max_tokens, deadline, cancelled}."""
    import mlx.core as mx
    import numpy as np
    from mlx_audio.lm.sample_utils import make_sampler
    from mlx_audio.stt.models.qwen3_asr.qwen3_asr import split_audio_into_chunks
    from mlx_audio.stt.utils import load_audio

    started = clock()
    if isinstance(audio, str):
        audio = load_audio(audio)
    audio_np = np.array(audio) if isinstance(audio, mx.array) else audio
    chunks = split_audio_into_chunks(audio_np, sr=m.sample_rate,
                                     chunk_duration=1200.0, min_chunk_duration=1.0)
    sampler = make_sampler(0.0, 1.0, 0.0, min_tokens_to_keep=1, top_k=0)
    language = None
    texts, segments = [], []
    remaining = max_tokens
    total = 0
    stopped = "eos"
    for chunk_audio, offset_sec in chunks:
        if remaining <= 0:
            stopped = "max_tokens"
            break
        tokens = []
        hit = None
        gen = m.stream_generate(chunk_audio, max_tokens=remaining,
                                sampler=sampler, system_prompt=system_prompt)
        try:
            for token, _ in gen:
                tokens.append(int(token))
                if cancel is not None and cancel.is_set():
                    hit = "cancelled"
                    break
                if deadline_s is not None and clock() - started > deadline_s:
                    hit = "deadline"
                    break
        finally:
            close = getattr(gen, "close", None)
            if callable(close):
                close()
        if hit is None and len(tokens) >= remaining:
            hit = "max_tokens"
        text = m._tokenizer.decode(tokens, skip_special_tokens=True)
        if language is None:
            language, text = m.extract_language(text)
        texts.append(text)
        total += len(tokens)
        remaining -= len(tokens)
        segments.append({"text": text, "language": language, "start": offset_sec,
                         "end": offset_sec + len(chunk_audio) / m.sample_rate})
        mx.clear_cache()
        if hit is not None:
            stopped = hit
            break
    return Transcript(" ".join(texts), segments, total, stopped, language)


def _infer(m, audio_path: str, *, max_tokens: int, deadline_s: float | None,
           cancel: threading.Event | None, system_prompt: str | None) -> Transcript:
    """Runs on the MLX thread. Falls back to generate_transcription(max_tokens=)
    (length cap only, no deadline/cancel) when mlx-audio internals are missing."""
    if _guard_ok:
        return _transcribe_bounded(m, audio_path, max_tokens=max_tokens, deadline_s=deadline_s,
                                   cancel=cancel, system_prompt=system_prompt)
    from mlx_audio.stt.generate import generate_transcription
    kw = {"system_prompt": system_prompt} if system_prompt else {}
    r = generate_transcription(model=m, audio=audio_path, max_tokens=max_tokens, **kw)
    segs = [s if isinstance(s, dict) else getattr(s, "__dict__", {})
            for s in (getattr(r, "segments", None) or [])]
    n = int(getattr(r, "generation_tokens", 0) or 0)
    return Transcript(r.text, segs, n, "max_tokens" if n >= max_tokens else "eos")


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

def _job_dir(job_id: str) -> str:
    return os.path.join(JOBS_DIR, job_id)


def _state_path(job_id: str) -> str:
    return os.path.join(_job_dir(job_id), "state.json")


def _cancel_path(job_id: str) -> str:
    return os.path.join(_job_dir(job_id), ".cancel")


def _decoded_path(job_id: str) -> str:
    return os.path.join(_job_dir(job_id), "decoded.wav")


def _now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _save_state(job_id: str, st: dict) -> None:
    """Atomic write: tmp + os.replace (POSIX rename) so a crash never leaves a
    half-written state.json."""
    path = _state_path(job_id)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(st, f, ensure_ascii=False)
    os.replace(tmp, path)


def _load_state(job_id: str) -> dict:
    with open(_state_path(job_id), "r", encoding="utf-8") as f:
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
    except asyncio.TimeoutError:
        try:
            proc.kill()
        except ProcessLookupError:
            pass
        await proc.wait()
        raise RuntimeError(f"ffmpeg decode timed out after {FFMPEG_TIMEOUT:.0f}s")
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
    except Exception:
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


async def _process_job(job_id: str) -> None:
    global _queued, _busy
    st = _load_state(job_id)
    if st.get("status") == "done":
        return

    decoded = _decoded_path(job_id)
    src = os.path.join(_job_dir(job_id), st["audio_filename"])

    # Decode + probe happen HERE (moved out of POST) so a slow decode of a long
    # recording can never make the client's POST request time out into an
    # unrecoverable orphan. total_* stay null in state.json until the worker
    # fills them in on first touch; GET tolerates the nulls (queued/processing).
    if st.get("total_frames") is None:
        # First real touch: normalise then probe duration metadata.
        if not os.path.exists(decoded):
            await _ffmpeg_decode(src, decoded)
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
    elif not os.path.exists(decoded):
        # Resume after crash: metadata already known, only the normalised wav
        # was lost -> re-decode (deterministic, frame count matches stored).
        await _ffmpeg_decode(src, decoded)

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
        if os.path.exists(_cancel_path(job_id)):
            _cleanup_job(job_id)
            return

        frame_start = i * chunk_frames
        offset = frame_start / sr
        tmp = os.path.join(
            tempfile.gettempdir(), f"asrjob_{job_id}_{i}.wav"
        )
        _write_chunk_wav(decoded, tmp, frame_start, chunk_frames)
        chunk_s = min(chunk_frames, max(0, st["total_frames"] - frame_start)) / sr
        mt = max_tokens_for(chunk_s, rate=ASR_JOB_TOKENS_PER_SEC)

        try:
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
                result = await _on_mlx(_infer, current_model, tmp, max_tokens=mt,
                                       deadline_s=ASR_JOB_CHUNK_DEADLINE_S, cancel=None,
                                       system_prompt=system_prompt)
                _log_infer("job", audio_s=chunk_s, max_tokens=mt, r=result,
                           queue_s=t_i - t_q, infer_s=time.monotonic() - t_i)
            finally:
                _busy -= 1
                inference_semaphore.release()
        finally:
            try:
                os.unlink(tmp)
            except OSError:
                pass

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
        try:
            if os.path.exists(_cancel_path(job_id)):
                _cleanup_job(job_id)
            else:
                await _process_job(job_id)
        except Exception as e:  # noqa: BLE001
            _mark_failed(job_id, repr(e))
        finally:
            job_queue.task_done()
        # Opportunistic daily purge (LaunchAgent may run for weeks without a
        # restart, and startup-only cleanup would let done/failed jobs pile up).
        if time.time() - _last_cleanup_ts > 86400:
            _last_cleanup_ts = time.time()
            try:
                _cleanup_expired()
            except Exception:  # noqa: BLE001
                pass


def _cleanup_expired() -> None:
    cutoff = time.time() - JOB_RETENTION_DAYS * 86400
    for job_id in _scan_job_ids():
        try:
            st = _load_state(job_id)
        except Exception:
            continue
        if st.get("status") in ("done", "failed"):
            if os.path.getmtime(_state_path(job_id)) < cutoff:
                _cleanup_job(job_id)
    # Sweep orphan dirs with no state.json at all (crash between makedirs and
    # the first _save_state). _scan_job_ids requires state.json, so these would
    # otherwise never be scanned nor cleaned -> permanent leak. Age-gated by the
    # same retention cutoff so an in-flight POST is never clobbered.
    if os.path.isdir(JOBS_DIR):
        for d in os.listdir(JOBS_DIR):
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
        except Exception:
            continue
        if st.get("status") in ("queued", "processing"):
            st["status"] = "queued"
            st["updated_at"] = _now_iso()
            _save_state(job_id, st)
            job_queue.put_nowait(job_id)


@asynccontextmanager
async def lifespan(app: FastAPI):
    global model, _guard_ok, inference_semaphore, job_queue
    # Bind loop-scoped primitives to this server's loop (tests start several).
    inference_semaphore = asyncio.Semaphore(1)
    job_queue = asyncio.Queue()

    print(f"[LocalASR] Loading MLX model: {MODEL_REPO}")
    # Loaded on the MLX thread that will run every inference.
    model = await _on_mlx(_load_model, MODEL_REPO)
    print(f"[LocalASR] Model loaded successfully: {MODEL_REPO}")
    missing = _check_guard_features(model)
    _guard_ok = not missing
    if missing:
        print(f"[LocalASR] WARNING: runaway guard degraded (missing {missing}); "
              f"falling back to generate_transcription(max_tokens=...) without "
              f"deadline / disconnect stop")
    print(f"[LocalASR] Runaway guard: max_tokens=min({ASR_TOKENS_CAP}, "
          f"ceil({ASR_TOKENS_PER_SEC:g}*s)+{ASR_TOKENS_BASE}) sync, "
          f"{ASR_JOB_TOKENS_PER_SEC:g}/s jobs; deadline max({ASR_SYNC_DEADLINE_S:g}s, audio) "
          f"sync, {ASR_JOB_CHUNK_DEADLINE_S:g}s job chunk; bounded={'on' if _guard_ok else 'off'}; "
          f"mlx thread=dedicated")

    # Async-job worker: only active while jobs exist; idle cost = one suspended
    # `await queue.get()`. Recover crash orphans + purge expired before start.
    os.makedirs(JOBS_DIR, exist_ok=True)
    if not shutil.which(FFMPEG_BIN) and not os.path.isfile(FFMPEG_BIN):
        print(f"[LocalASR] WARNING: ffmpeg not found at '{FFMPEG_BIN}' — "
              f"async jobs with non-WAV audio will fail")
    global _last_cleanup_ts
    _cleanup_expired()
    _last_cleanup_ts = time.time()
    _requeue_interrupted()
    worker_task = asyncio.create_task(_worker_loop())
    print(f"[LocalASR] Async-job worker started (JOBS_DIR={JOBS_DIR}, "
          f"chunk={JOB_CHUNK_SECONDS}s)")

    yield

    worker_task.cancel()
    try:
        await worker_task
    except (asyncio.CancelledError, Exception):
        pass
    model = None
    print("[LocalASR] Model unloaded")


app = FastAPI(title="Local ASR Service (MLX)", lifespan=lifespan)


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
    file: UploadFile = File(...),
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

    audio_bytes = await file.read()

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

        secs = audio_seconds(tmp_path, len(audio_bytes))
        mt = max_tokens_for(secs)
        deadline = max(ASR_SYNC_DEADLINE_S, secs * 1.0)
        cancel = threading.Event()

        # Queue: wait for the single inference slot, but drop the request as
        # soon as the client is gone (bridge 5 s / 10 s timeouts).
        t_q = time.monotonic()
        _queued += 1
        try:
            acq = asyncio.ensure_future(inference_semaphore.acquire())
            _, gone = await _wait_or_disconnect(acq, request, ASR_DISCONNECT_POLL_S)
            if not gone and request is not None and await request.is_disconnected():
                # The slot freed up before the next disconnect poll, but the client
                # already left (review R1-02): give the slot back, do not infer.
                gone = True
            if gone:
                if not acq.cancel():
                    # acquired (between the poll and the cancel, or just above): give it back
                    if not acq.cancelled() and acq.exception() is None:
                        inference_semaphore.release()
                _log_infer("sync", audio_s=secs, max_tokens=mt, r=None,
                           queue_s=time.monotonic() - t_q, infer_s=0.0, stopped="dropped")
                return JSONResponse(status_code=499, content={"error": "client disconnected"})
            acquired = True
        finally:
            _queued -= 1

        _busy += 1
        t_i = time.monotonic()
        try:
            fut = asyncio.ensure_future(_on_mlx(
                _infer, current_model, tmp_path, max_tokens=mt, deadline_s=deadline,
                cancel=cancel, system_prompt=system_prompt))
            try:
                result, gone = await _wait_or_disconnect(fut, request, ASR_DISCONNECT_POLL_S)
            except asyncio.CancelledError:
                cancel.set()  # handler cancelled (shutdown): stop the decode too
                raise
            if gone:
                cancel.set()  # decode stops at the next token
                result = await fut  # keep the slot until the MLX thread is free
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
    except Exception as e:
        return JSONResponse(
            status_code=500,
            content={"error": f"Transcription failed: {str(e)}"},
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
                "id": "Qwen3-ASR-1.7B",
                "object": "model",
                "owned_by": "local-mlx",
            }
        ],
    }


@app.get("/health")
async def health():
    """Simple health check (served by the event loop even while decoding).
    `busy` = inferences running, `queued` = requests waiting for the slot."""
    return {"status": "ok", "engine": "mlx-audio", "busy": _busy, "queued": _queued}


# ---------------------------------------------------------------------------
# Async transcription job endpoints (additive)
# ---------------------------------------------------------------------------

@app.post("/v1/jobs")
async def create_job(
    file: UploadFile = File(...),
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
    os.makedirs(jd, exist_ok=True)

    ext = os.path.splitext(file.filename or "audio.wav")[1] or ".wav"
    audio_filename = "audio" + ext
    audio_path = os.path.join(jd, audio_filename)
    size = 0
    try:
        with open(audio_path, "wb") as out:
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
    except Exception:
        return JSONResponse(status_code=404, content={"error": "unknown job"})
    return st


@app.delete("/v1/jobs/{job_id}")
async def delete_job(job_id: str):
    """Delete a finished/queued job, or cancel one in progress."""
    try:
        st = _load_state(job_id)
    except Exception:
        return JSONResponse(status_code=404, content={"error": "unknown job"})
    if st.get("status") == "processing":
        # Signal cancel; worker aborts + cleans at the next chunk boundary.
        with open(_cancel_path(job_id), "w"):
            pass
        return {"deleted": True, "was_processing": True}
    _cleanup_job(job_id)
    return {"deleted": True}


if __name__ == "__main__":
    uvicorn.run(
        "server:app",
        host="127.0.0.1",
        port=19527,
        log_level="info",
    )
