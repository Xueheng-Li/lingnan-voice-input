"""SQLite job persistence for the diarization service.

Stores diarization jobs (status, audio path, the client-supplied params —
segment time-ranges, num_speakers hint, and optional engine override — and the
result/error). Persisting params lets orphaned jobs re-run with full fidelity
after a crash/restart.
"""

import aiosqlite
import json
import os
import time
from pathlib import Path
from typing import Optional

DB_PATH = Path(os.environ.get("DIARIZATION_DB_PATH") or (Path(__file__).parent / "jobs.db"))
RETENTION_SECONDS = 24 * 3600  # 24h (per API contract)


async def init_db():
    async with aiosqlite.connect(DB_PATH) as db:
        # WAL + a busy timeout so a poll-read during a worker-write doesn't hit
        # "database is locked" on this single-user local service.
        await db.execute("PRAGMA journal_mode=WAL")
        await db.execute("PRAGMA busy_timeout=5000")
        await db.execute("""
            CREATE TABLE IF NOT EXISTS jobs (
                job_id TEXT PRIMARY KEY,
                status TEXT NOT NULL DEFAULT 'queued',
                created_at REAL NOT NULL,
                audio_path TEXT,
                params_json TEXT,
                result_json TEXT,
                error TEXT
            )
        """)
        # Tolerate an older schema without params_json.
        try:
            await db.execute("ALTER TABLE jobs ADD COLUMN params_json TEXT")
        except Exception:
            pass
        await db.commit()


async def create_job(job_id: str, audio_path: str,
                     segments: Optional[list] = None,
                     num_speakers: Optional[int] = None,
                     engine: Optional[str] = None):
    params = {"segments": segments, "num_speakers": num_speakers, "engine": engine}
    async with aiosqlite.connect(DB_PATH) as db:
        await db.execute(
            "INSERT INTO jobs (job_id, status, created_at, audio_path, params_json) "
            "VALUES (?, 'queued', ?, ?, ?)",
            (job_id, time.time(), audio_path, json.dumps(params, ensure_ascii=False)),
        )
        await db.commit()


async def get_job(job_id: str) -> Optional[dict]:
    async with aiosqlite.connect(DB_PATH) as db:
        db.row_factory = aiosqlite.Row
        async with db.execute("SELECT * FROM jobs WHERE job_id = ?", (job_id,)) as cur:
            row = await cur.fetchone()
            if row is None:
                return None
            d = dict(row)
            d["result"] = json.loads(d["result_json"]) if d.get("result_json") else None
            d["error"] = json.loads(d["error"]) if d.get("error") else None
            return d


async def update_job(job_id: str, status: str,
                     result: Optional[dict] = None,
                     error: Optional[str] = None):
    async with aiosqlite.connect(DB_PATH) as db:
        result_json = json.dumps(result, ensure_ascii=False) if result else None
        await db.execute(
            "UPDATE jobs SET status = ?, result_json = ?, error = ? WHERE job_id = ?",
            (status, result_json, error, job_id),
        )
        await db.commit()


async def get_pending_jobs() -> list[dict]:
    """Return dicts for jobs stuck in queued/processing (for re-enqueue)."""
    async with aiosqlite.connect(DB_PATH) as db:
        db.row_factory = aiosqlite.Row
        async with db.execute(
            "SELECT job_id, audio_path, params_json FROM jobs "
            "WHERE status IN ('queued', 'processing')"
        ) as cur:
            rows = await cur.fetchall()
    out = []
    for r in rows:
        params = json.loads(r["params_json"]) if r["params_json"] else {}
        out.append({
            "job_id": r["job_id"],
            "audio_path": r["audio_path"],
            "segments": params.get("segments"),
            "num_speakers": params.get("num_speakers"),
            "engine": params.get("engine"),
        })
    return out


async def queue_depth() -> int:
    async with aiosqlite.connect(DB_PATH) as db:
        async with db.execute(
            "SELECT COUNT(*) FROM jobs WHERE status IN ('queued', 'processing')"
        ) as cur:
            row = await cur.fetchone()
            return int(row[0]) if row else 0


async def cleanup_old_jobs():
    """Remove jobs older than the retention window."""
    cutoff = time.time() - RETENTION_SECONDS
    async with aiosqlite.connect(DB_PATH) as db:
        await db.execute("DELETE FROM jobs WHERE created_at < ?", (cutoff,))
        await db.commit()
