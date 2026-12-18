"""FastAPI diarization service (Nemotron 3 + solo CAM++ complete-linkage merge,
with Hybrid MOSS+CAM++ & CAM++ fallback).

Transcribe-then-align, NON-DESTRUCTIVE: returns a speaker timeline and, when the
client supplies its transcript segment time-ranges, a per-segment speaker
assignment. NEVER returns transcript text.

Contract (see docs/DIARIZATION_SERVICE.md):
  POST /v1/audio/diarize          multipart file (+ optional segments JSON,
                                  + optional num_speakers, + optional engine)
                                  -> 202 {job_id,status}
  GET  /v1/audio/diarize/{job_id} -> {job_id,status,error,result}
  GET  /health
  GET  /v1/models

Listens on 0.0.0.0:19528.
"""

from __future__ import annotations

import asyncio
import json
import logging
import re
import shutil
import uuid
from contextlib import asynccontextmanager
from pathlib import Path

from fastapi import FastAPI, File, Form, Request, UploadFile
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse

import diarize_engine
from db import (
    init_db, create_job, get_job, get_pending_jobs, cleanup_old_jobs, queue_depth,
    update_job,
)
from worker import worker_loop, JOBS_DIR, cleanup_old_job_dirs

logging.basicConfig(level=logging.INFO,
                    format="%(asctime)s %(name)s %(levelname)s %(message)s")
logger = logging.getLogger("diarization.server")

PORT = 19528
MAX_UPLOAD_BYTES = 500 * 1024 * 1024  # 500 MB

job_queue: asyncio.Queue = asyncio.Queue()

_SAFE_SUFFIX = re.compile(r"^\.[a-zA-Z0-9]{1,10}$")


def _err(code: str, message: str) -> dict:
    return {"error": {"code": code, "message": message}}


def _parse_segments(raw: str | None):
    """Validate the optional `segments` form field (JSON string).

    Returns (segments_list_or_None, error_message_or_None). An empty/absent
    value yields (None, None). A malformed value yields (None, message).
    """
    if raw is None:
        return None, None
    raw = raw.strip()
    if raw == "" or raw == "[]":
        return None, None
    try:
        data = json.loads(raw)
    except Exception:
        return None, "`segments` must be a JSON array of {index,start,end}."
    if not isinstance(data, list):
        return None, "`segments` must be a JSON array of {index,start,end}."
    out = []
    for item in data:
        if not isinstance(item, dict) or "index" not in item \
                or "start" not in item or "end" not in item:
            return None, "Each `segments` entry must have index, start, end."
        try:
            out.append({
                "index": int(item["index"]),
                "start": float(item["start"]),
                "end": float(item["end"]),
            })
        except (TypeError, ValueError):
            return None, "`segments` index must be int and start/end numeric."
    return (out or None), None


@asynccontextmanager
async def lifespan(app: FastAPI):
    global job_queue
    job_queue = asyncio.Queue()
    JOBS_DIR.mkdir(parents=True, exist_ok=True)
    await init_db()
    await cleanup_old_jobs()
    pending = await get_pending_jobs()
    requeued_ids: set[str] = set()
    for job in pending:
        if job["audio_path"] and Path(job["audio_path"]).exists():
            await job_queue.put((
                job["job_id"], job["audio_path"],
                job["segments"], job["num_speakers"], job.get("engine"),
            ))
            requeued_ids.add(job["job_id"])
            logger.info("Re-enqueued orphaned job %s", job["job_id"])
        else:
            logger.warning("Orphaned job %s missing audio file; marking failed",
                           job["job_id"])
            await update_job(
                job["job_id"], "failed",
                error=json.dumps(
                    {"code": "internal_error",
                     "message": "audio lost before processing (service restarted)"},
                    ensure_ascii=False),
            )
    reaped = cleanup_old_job_dirs(active_ids=requeued_ids)
    if reaped:
        logger.info("Reaped %d aged-out job dir(s).", reaped)
    task = asyncio.create_task(worker_loop(job_queue))
    logger.info(
        "Diarization service started on 0.0.0.0:%d (default_engine=%s, fallback=%s, merge_cos_thr=%.2f)",
        PORT,
        diarize_engine.configured_default_engine(),
        diarize_engine.configured_fallback_engine(),
        diarize_engine.configured_merge_cos_thr(),
    )
    yield
    task.cancel()


app = FastAPI(title="Diarization Service (Nemotron 3 + CAM++ Merge)", lifespan=lifespan)


@app.exception_handler(RequestValidationError)
async def validation_exception_handler(request: Request, exc: RequestValidationError):
    """Re-wrap FastAPI's default 422 {detail:[...]} into the documented
    400 {error:{code:"bad_request", message}} envelope so every client sees a
    uniform error shape (e.g. a missing `file` part)."""
    try:
        first = exc.errors()[0]
        loc = ".".join(str(p) for p in first.get("loc", []) if p != "body")
        msg = first.get("msg", "invalid request")
        detail = f"{loc}: {msg}" if loc else msg
    except Exception:  # noqa: BLE001
        detail = "Invalid request payload."
    return JSONResponse(status_code=400, content=_err("bad_request", detail))


@app.post("/v1/audio/diarize")
async def submit_diarize(
    file: UploadFile | None = File(None),
    segments: str | None = Form(None),
    num_speakers: str | None = Form(None),
    engine: str | None = Form(None),
):
    if file is None:
        return JSONResponse(status_code=400,
                            content=_err("bad_request", "Missing required `file` part."))

    seg_list, seg_err = _parse_segments(segments)
    if seg_err:
        return JSONResponse(status_code=400, content=_err("bad_request", seg_err))

    # Validate optional per-request engine override (gray switch / rollback test).
    try:
        eng_override = diarize_engine.parse_engine(engine)
    except ValueError as e:
        return JSONResponse(status_code=400, content=_err("bad_request", str(e)))

    # Parse optional num_speakers; invalid -> ignored (no error per contract).
    hint = None
    if num_speakers is not None and str(num_speakers).strip() != "":
        try:
            v = int(str(num_speakers).strip())
            if v >= 1:
                hint = v
        except ValueError:
            hint = None

    job_id = str(uuid.uuid4())
    job_dir = JOBS_DIR / job_id
    job_dir.mkdir(parents=True, exist_ok=True)
    try:
        suffix = Path(file.filename).suffix if file.filename else ".wav"
        if not _SAFE_SUFFIX.match(suffix):
            suffix = ".wav"
        audio_path = str(job_dir / f"upload{suffix}")
        written = 0
        with open(audio_path, "wb") as out_f:
            while True:
                chunk = await file.read(1024 * 1024)
                if not chunk:
                    break
                written += len(chunk)
                if written > MAX_UPLOAD_BYTES:
                    out_f.close()
                    shutil.rmtree(job_dir, ignore_errors=True)
                    return JSONResponse(
                        status_code=413,
                        content=_err("payload_too_large",
                                     f"File too large (max {MAX_UPLOAD_BYTES // 1024 // 1024} MB)."),
                    )
                out_f.write(chunk)
        await create_job(
            job_id, audio_path,
            segments=seg_list, num_speakers=hint, engine=eng_override,
        )
        await job_queue.put((job_id, audio_path, seg_list, hint, eng_override))
    except Exception as e:  # noqa: BLE001
        shutil.rmtree(job_dir, ignore_errors=True)
        logger.exception("Failed to accept upload for job %s", job_id)
        return JSONResponse(status_code=500, content=_err("internal_error", str(e)))

    return JSONResponse(status_code=202, content={"job_id": job_id, "status": "queued"})


@app.get("/v1/audio/diarize/{job_id}")
async def get_diarize_status(job_id: str):
    job = await get_job(job_id)
    if job is None:
        return JSONResponse(status_code=404,
                            content=_err("job_not_found", "Job not found or expired."))
    return {
        "job_id": job_id,
        "status": job["status"],
        "error": job["error"] if job["status"] == "failed" else None,
        "result": job["result"] if job["status"] == "completed" else None,
    }


@app.get("/health")
async def health():
    info = diarize_engine.health_info()
    info["queue_depth"] = await queue_depth()
    return info


@app.get("/v1/models")
async def list_models():
    default = diarize_engine.configured_default_engine()
    return {
        "object": "list",
        "data": [
            {
                "id": "nemotron-3-diarization",
                "object": "model",
                "owned_by": "local-mlx",
                "default": default == "nemotron",
            },
            {
                "id": "hybrid-moss-campplus",
                "object": "model",
                "owned_by": "local-mlx",
                "default": default == "hybrid",
            },
            {
                "id": "campplus-diarization",
                "object": "model",
                "owned_by": "local-sherpa-funasr",
                "default": default == "campp",
            },
        ],
    }


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host="0.0.0.0", port=PORT, log_level="info")
