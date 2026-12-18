"""Background worker: decode audio -> diarization (Nemotron 3 / Hybrid / CAM++) -> align.

Transcribe-then-align, NON-DESTRUCTIVE: this worker NEVER calls ASR and NEVER
returns transcript text. It returns only a speaker timeline and, when the client
supplied its transcript segment time-ranges, a per-segment speaker assignment.

Single-consumer worker_loop = inference serialization.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import shutil
import subprocess
import time
from pathlib import Path

from pydub import AudioSegment

import diarize_engine
from align import align_speakers, merge_adjacent
from db import update_job

logger = logging.getLogger("diarization.worker")

JOBS_DIR = Path(os.environ.get("DIARIZATION_JOBS_DIR") or "/tmp/diarization_jobs")
_FFMPEG_BIN: str | None = None


def _configure_ffmpeg() -> None:
    """Point pydub/ffmpeg at a real ffmpeg/ffprobe so decoding is PATH-independent.

    The LaunchAgent runs with a minimal PATH (/usr/bin:/bin:...), so Homebrew's
    ffmpeg/ffprobe (/opt/homebrew/bin on Apple Silicon, /usr/local/bin on Intel)
    are invisible unless we resolve them explicitly. Without this, every non-WAV
    container (CAF/M4A/AAC/MP3) fails with "[Errno 2] ... 'ffprobe'".
    """
    global _FFMPEG_BIN
    candidates = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]

    def _resolve(name: str) -> str | None:
        found = shutil.which(name)
        if found:
            return found
        for d in candidates:
            p = os.path.join(d, name)
            if os.path.isfile(p) and os.access(p, os.X_OK):
                return p
        return None

    ffmpeg = _resolve("ffmpeg")
    ffprobe = _resolve("ffprobe")
    _FFMPEG_BIN = ffmpeg
    if ffmpeg:
        AudioSegment.converter = ffmpeg
        AudioSegment.ffmpeg = ffmpeg
        d = os.path.dirname(ffmpeg)
        if d and d not in os.environ.get("PATH", "").split(os.pathsep):
            os.environ["PATH"] = d + os.pathsep + os.environ.get("PATH", "")
    if ffprobe:
        AudioSegment.ffprobe = ffprobe
    if not ffmpeg or not ffprobe:
        logger.warning("ffmpeg/ffprobe not fully resolved (ffmpeg=%s ffprobe=%s); "
                       "non-WAV decoding may fail.", ffmpeg, ffprobe)
    else:
        logger.info("Audio decode using ffmpeg=%s ffprobe=%s", ffmpeg, ffprobe)


_configure_ffmpeg()

UPLOAD_RETENTION_SECONDS = 24 * 3600


def cleanup_old_job_dirs(active_ids: set[str] | None = None) -> int:
    """Remove on-disk job dirs older than the retention window."""
    active_ids = active_ids or set()
    if not JOBS_DIR.exists():
        return 0
    now = time.time()
    removed = 0
    for d in JOBS_DIR.iterdir():
        if not d.is_dir() or d.name in active_ids:
            continue
        try:
            age = now - d.stat().st_mtime
        except OSError:
            continue
        if age > UPLOAD_RETENTION_SECONDS:
            shutil.rmtree(d, ignore_errors=True)
            removed += 1
    return removed


MIN_DECODED_SECONDS = 0.2


class DiarizeError(Exception):
    """Carries a machine error code alongside the message."""

    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code
        self.message = message


def decode_to_wav(input_path: str, output_path: str) -> float:
    """Decode any audio to 16kHz mono 16-bit WAV. Returns duration (seconds)."""
    try:
        size = os.path.getsize(input_path)
    except OSError:
        size = 0
    if size == 0:
        raise DiarizeError("empty_audio", "Uploaded audio file is empty (0 bytes).")

    # Fast path: already 16 kHz mono 16-bit PCM WAV -> direct file copy (avoids
    # loading multi-hour WAVs into Python memory via pydub).
    try:
        import soundfile as sf

        info = sf.info(input_path)
        if (
            info.format == "WAV"
            and info.subtype == "PCM_16"
            and info.samplerate == 16000
            and info.channels == 1
        ):
            if info.frames == 0:
                raise DiarizeError("empty_audio", "Decoded audio is empty.")
            shutil.copyfile(input_path, output_path)
            return float(info.frames) / float(info.samplerate)
    except DiarizeError:
        raise
    except Exception:  # noqa: BLE001
        pass

    # Stream decode via ffmpeg when available (fast & low-RAM for long FLAC/M4A/WAV).
    if _FFMPEG_BIN:
        try:
            proc = subprocess.run(
                [
                    _FFMPEG_BIN, "-y", "-nostdin", "-v", "error",
                    "-i", input_path,
                    "-ac", "1", "-ar", "16000", "-sample_fmt", "s16",
                    "-f", "wav", output_path,
                ],
                capture_output=True, text=True, timeout=600,
            )
        except subprocess.TimeoutExpired:
            raise DiarizeError("decode_failed", "Audio decode via ffmpeg timed out.")
        if proc.returncode == 0 and os.path.isfile(output_path):
            try:
                import soundfile as sf

                info = sf.info(output_path)
                if info.frames == 0:
                    raise DiarizeError("empty_audio", "Decoded audio is empty.")
                return float(info.frames) / float(info.samplerate)
            except DiarizeError:
                raise
            except Exception:  # noqa: BLE001
                pass
        else:
            detail = (proc.stderr or "").strip().splitlines()
            brief = detail[0][:200] if detail else "decode error"
            raise DiarizeError(
                "unsupported_media",
                f"Audio file could not be decoded (unsupported or corrupt container): {brief}",
            )

    # Fallback via pydub if ffmpeg binary wasn't resolved.
    try:
        audio = AudioSegment.from_file(input_path)
    except Exception as e:  # noqa: BLE001
        detail = str(e).strip().splitlines()
        brief = detail[0][:200] if detail else "decode error"
        raise DiarizeError(
            "unsupported_media",
            f"Audio file could not be decoded (unsupported or corrupt container): {brief}",
        )
    if len(audio) == 0 or audio.frame_count() == 0:
        raise DiarizeError("empty_audio", "Decoded audio is empty.")
    audio = audio.set_frame_rate(16000).set_channels(1).set_sample_width(2)
    try:
        audio.export(output_path, format="wav")
    except Exception as e:  # noqa: BLE001
        raise DiarizeError("decode_failed", f"Audio could not be exported to PCM WAV: {e}")
    return audio.duration_seconds


def _build_result(
    diar_out: dict,
    segments: list[dict] | None,
    *,
    decode_s: float = 0.0,
    total_s: float = 0.0,
) -> dict:
    timeline = diar_out["timeline"]
    speaker_count = len({t["speaker"] for t in timeline})
    result: dict = {
        "speaker_count": speaker_count,
        "speaker_timeline": merge_adjacent(timeline),
        "segment_speakers": None,
        "engine": diar_out["engine"],
        "model": diar_out["model"],
        "requested_engine": diar_out.get("requested_engine"),
        "used_engine": diar_out.get("used_engine"),
        "fallback_reason": diar_out.get("fallback_reason"),
        "merge_stats": diar_out.get("merge_stats"),
        "mlx_peak_mb": diar_out.get("mlx_peak_mb"),
        "timings": {
            "decode_s": round(decode_s, 3),
            "diarize_s": round(float(diar_out.get("diarize_s") or 0.0), 3),
            "merge_s": round(float((diar_out.get("merge_stats") or {}).get("merge_s") or 0.0), 3),
            "total_s": round(total_s, 3),
        },
    }
    if segments:
        # Alignment uses the UN-merged (finer) timeline for accuracy.
        result["segment_speakers"] = align_speakers(segments, timeline)
    return result


async def process_job(
    job_id: str,
    audio_path: str,
    segments: list[dict] | None,
    num_speakers: int | None = None,
    engine: str | None = None,
):
    """decode -> diarize -> (align) -> store result. Robust error mapping."""
    job_dir = JOBS_DIR / job_id
    job_dir.mkdir(parents=True, exist_ok=True)
    wav_path = str(job_dir / "input.wav")
    t_total = time.perf_counter()
    try:
        await update_job(job_id, "processing")

        logger.info("Decoding audio for job %s", job_id)
        t_dec = time.perf_counter()
        duration = await asyncio.to_thread(decode_to_wav, audio_path, wav_path)
        decode_s = time.perf_counter() - t_dec
        if duration < MIN_DECODED_SECONDS:
            raise DiarizeError("empty_audio", f"Decoded audio too short ({duration:.3f}s).")

        logger.info(
            "Running diarization for job %s (%.2fs, engine=%s, num_speakers=%s)",
            job_id, duration, engine or diarize_engine.configured_default_engine(), num_speakers,
        )
        try:
            diar_out = await asyncio.to_thread(
                diarize_engine.diarize_detailed, wav_path, num_speakers, engine
            )
        except DiarizeError:
            raise
        except FileNotFoundError as e:
            raise DiarizeError("model_load_failed", f"Diarization model missing: {e}")
        except Exception as e:  # noqa: BLE001
            if not diarize_engine.is_loaded() and engine is None:
                raise DiarizeError("model_load_failed", f"Diarization model failed to load: {e}")
            raise DiarizeError("diarization_failed", f"Diarization engine error: {e}")

        total_s = time.perf_counter() - t_total
        result = _build_result(diar_out, segments, decode_s=decode_s, total_s=total_s)
        await update_job(job_id, "completed", result=result)
        logger.info(
            "Job %s completed [%s]: %d speakers, %d turns in %.2fs.",
            job_id, result["used_engine"], result["speaker_count"],
            len(result["speaker_timeline"]), total_s,
        )

    except DiarizeError as e:
        logger.warning("Job %s failed [%s]: %s", job_id, e.code, e.message)
        await update_job(
            job_id, "failed",
            error=json.dumps({"code": e.code, "message": e.message}, ensure_ascii=False),
        )
    except Exception as e:  # noqa: BLE001
        logger.exception("Job %s failed (uncaught)", job_id)
        await update_job(
            job_id, "failed",
            error=json.dumps({"code": "internal_error", "message": str(e)}, ensure_ascii=False),
        )
    finally:
        try:
            Path(wav_path).unlink(missing_ok=True)
        except Exception:  # noqa: BLE001
            pass


async def worker_loop(queue: asyncio.Queue):
    """Single consumer: process jobs one at a time (serializes inference).

    Queue items are (job_id, audio_path, segments, num_speakers, engine).
    """
    try:
        await asyncio.to_thread(diarize_engine.load_pipeline)
    except Exception:  # noqa: BLE001
        logger.warning("Model warmup failed; will retry lazily on first job.")

    while True:
        item = await queue.get()
        try:
            if len(item) == 5:
                job_id, audio_path, segments, num_speakers, engine = item
            else:
                job_id, audio_path, segments, num_speakers = item
                engine = None
            await process_job(job_id, audio_path, segments, num_speakers, engine)
        except Exception:  # noqa: BLE001
            logger.exception("Unexpected error in worker for item %r", item)
        finally:
            queue.task_done()
