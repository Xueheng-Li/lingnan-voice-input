"""Worker/checkpoint and cancellation regressions, with deterministic barriers."""
import asyncio
import io
import os
import stat
import threading
from pathlib import Path
from unittest.mock import Mock

import pytest
import soundfile as sf
from starlette.datastructures import UploadFile

import server
from backends import cpu_backend, mlx_backend, transformers_backend


def _upload(path):
    return UploadFile(io.BytesIO(Path(path).read_bytes()), filename="a.wav")


def _result(reason="eos"):
    return server.Transcript("ok", [{"text": "ok", "start": 0, "end": 1}], 2, reason)


@pytest.fixture
def runtime(monkeypatch, wav_decoder):
    server._ensure_jobs_dir()
    monkeypatch.setattr(server, "model", object())
    monkeypatch.setattr(server, "_backend", cpu_backend)
    monkeypatch.setattr(server, "inference_semaphore", asyncio.Semaphore(1))
    monkeypatch.setattr(server, "job_queue", asyncio.Queue())
    monkeypatch.setattr(server, "JOB_CHUNK_SECONDS", 1)
    monkeypatch.setattr(server, "_model_key", "key")


async def _submit(path):
    data = await server.create_job(_upload(path), "requested", "广州", None)
    return data["job_id"]


async def _drain():
    worker = asyncio.create_task(server._worker_loop())
    try:
        await asyncio.wait_for(server.job_queue.join(), 5)
    finally:
        worker.cancel()
        with pytest.raises(asyncio.CancelledError):
            await worker


@pytest.mark.parametrize("backend,reason", [
    (cpu_backend, "deadline"), (transformers_backend, "deadline"),
    (mlx_backend, "deadline"), (cpu_backend, "cancelled"),
    (cpu_backend, "max_tokens"), (transformers_backend, "max_tokens"),
])
def test_incomplete_chunk_does_not_advance_checkpoint(runtime, wav, monkeypatch, backend, reason):
    monkeypatch.setattr(server, "_backend", backend)
    monkeypatch.setattr(server, "JOB_CHUNK_SECONDS", 60)
    monkeypatch.setattr(server, "_infer", Mock(return_value=_result(reason)))

    async def run():
        jid = await _submit(wav(60))
        await _drain()
        state = await server.get_job(jid)
        assert state["status"] == "failed" and reason in state["error"]
        assert state["processed_chunk_index"] == state["processed_seconds"] == state["progress"] == 0
        assert state["segments"] == [] and state["text"] == ""
        server._requeue_interrupted()
        assert server.job_queue.empty()
        assert await server.get_job(jid) == state

    asyncio.run(run())


def test_legacy_mlx_cap_is_visible(runtime, wav, monkeypatch):
    monkeypatch.setattr(server, "_backend", mlx_backend)
    monkeypatch.setattr(server, "_infer", Mock(return_value=_result("max_tokens")))

    async def run():
        jid = await _submit(wav(1))
        await _drain()
        state = await server.get_job(jid)
        assert state["status"] == "done" and state["text"] == "ok"
        assert state["truncated_chunks"] == [0]

    asyncio.run(run())


def test_last_good_checkpoint_survives_failure_and_resume(runtime, wav, monkeypatch):
    infer = Mock(side_effect=[_result(), _result("deadline"), _result()])
    monkeypatch.setattr(server, "_infer", infer)

    async def run():
        jid = await _submit(wav(2))
        await _drain()
        state = await server.get_job(jid)
        assert state["status"] == "failed" and state["processed_chunk_index"] == 1
        assert state["progress"] == 0.5 and state["processed_seconds"] == 1
        assert state["segments"] == _result().segments
        # Simulate a crash just before the failed state was persisted.
        state.update(status="processing", error=None, completed_at=None)
        server._save_state(jid, state)
        server._requeue_interrupted()
        await _drain()
        state = await server.get_job(jid)
        assert state["status"] == "done" and state["text"] == "okok"
        assert [s["start"] for s in state["segments"]] == [0, 1]
        assert infer.call_count == 3

    asyncio.run(run())


@pytest.mark.parametrize("field", ["engine", "model_key", "legacy"])
def test_recovery_model_identity(runtime, wav, monkeypatch, field):
    infer = Mock(return_value=_result())
    monkeypatch.setattr(server, "_infer", infer)

    async def run():
        jid = await _submit(wav(1))
        server.job_queue = asyncio.Queue()
        state = await server.get_job(jid)
        assert state["engine"] == cpu_backend.engine and state["model_key"] == "key"
        if field == "legacy":
            del state["engine"], state["model_key"]
        else:
            state[field] = "other"
        server._save_state(jid, state)
        server._requeue_interrupted()
        await _drain()
        state = await server.get_job(jid)
        if field == "legacy":
            assert state["status"] == "done" and state["engine"] == cpu_backend.engine
        else:
            assert state["status"] == "failed" and "changed" in state["error"]
            infer.assert_not_called()

    asyncio.run(run())


@pytest.mark.parametrize("chunks,block_at,fail", [
    (1, 1, False), (2, 2, False), (3, 2, False), (1, 1, True),
])
def test_delete_while_decoding(runtime, wav, monkeypatch, chunks, block_at, fail):
    started = threading.Event()
    finish = threading.Event()
    calls = []

    def infer(model, path, *, cancel, **kwargs):
        calls.append((Path(path), cancel))
        if len(calls) == block_at:
            started.set()
            assert finish.wait(10)
            if fail:
                raise RuntimeError("late failure")
        return _result()

    monkeypatch.setattr(server, "_infer", infer)

    async def run():
        jid = await _submit(wav(chunks))
        worker = asyncio.create_task(_drain())
        try:
            assert await asyncio.to_thread(started.wait, 5)
            assert (await server.get_job(jid))["processed_chunk_index"] == block_at - 1
            assert await server.delete_job(jid) == {"deleted": True, "was_processing": True}
            assert calls[-1][1].is_set()
            directory = Path(server._job_dir(jid))
            assert calls[-1][0].parent == directory
            if os.name == "posix":
                assert stat.S_IMODE(directory.parent.stat().st_mode) == 0o700
                assert stat.S_IMODE(directory.stat().st_mode) == 0o700
                for file in directory.iterdir():
                    assert stat.S_IMODE(file.stat().st_mode) == 0o600, file
        finally:
            finish.set()
            await worker
        assert not directory.exists() and len(calls) == block_at
        assert (await server.get_job(jid)).status_code == 404

    asyncio.run(run())


@pytest.mark.parametrize("acquired", [False, True])
def test_cancelled_queue_waiter_returns_slot(runtime, wav, monkeypatch, acquired):
    async def run():
        entered = asyncio.Event()

        class Semaphore(asyncio.Semaphore):
            async def acquire(self):
                if not acquired:
                    entered.set()
                return await super().acquire()

        class Request:
            async def is_disconnected(self):
                entered.set()
                await asyncio.Event().wait()

        slot = Semaphore(int(acquired))
        monkeypatch.setattr(server, "inference_semaphore", slot)
        task = asyncio.create_task(server.transcribe(Request(), _upload(wav(1)), "m", None, None))
        await asyncio.wait_for(entered.wait(), 5)
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        if not acquired:
            slot.release()
        await asyncio.wait_for(slot.acquire(), 1)
        assert slot.locked()
        assert server._queued == server._busy == 0

    asyncio.run(run())


@pytest.mark.parametrize("job", [False, True])
def test_shutdown_waits_for_open_file_and_slot(runtime, wav, monkeypatch, job):
    opened = threading.Event()
    finish = threading.Event()
    seen = []

    def infer(model, path, *, cancel, **kwargs):
        with sf.SoundFile(path):
            seen.append((Path(path), cancel))
            opened.set()
            assert finish.wait(10)
        return _result("cancelled")

    monkeypatch.setattr(server, "_infer", infer)

    async def run():
        if job:
            jid = await _submit(wav(1))
            task = asyncio.create_task(server._worker_loop())
        else:
            task = asyncio.create_task(server.transcribe(None, _upload(wav(1)), "m", None, None))
        try:
            assert await asyncio.to_thread(opened.wait, 5)
            path, cancel = seen[0]
            task.cancel()
            assert await asyncio.to_thread(cancel.wait, 5)
            task.cancel()
            await asyncio.sleep(0)
            assert not task.done() and path.exists()
            assert server.inference_semaphore.locked() and server._busy == 1
        finally:
            finish.set()
            with pytest.raises(asyncio.CancelledError):
                await task
        assert not path.exists()
        assert not server.inference_semaphore.locked() and server._busy == 0
        if job:
            assert (await server.get_job(jid))["processed_chunk_index"] == 0
            monkeypatch.setattr(server, "_infer", Mock(return_value=_result()))
            server._requeue_interrupted()
            await _drain()
            assert (await server.get_job(jid))["status"] == "done"

    asyncio.run(run())


def test_delete_during_normalization(runtime, wav, monkeypatch):
    async def run():
        started = asyncio.Event()
        release = asyncio.Event()
        decode = server._ffmpeg_decode
        infer = Mock(return_value=_result())

        async def blocked(src, path):
            await decode(src, path)
            started.set()
            await release.wait()

        monkeypatch.setattr(server, "_ffmpeg_decode", blocked)
        monkeypatch.setattr(server, "_infer", infer)
        jid = await _submit(wav(1))
        worker = asyncio.create_task(_drain())
        try:
            await asyncio.wait_for(started.wait(), 2)
            assert not Path(server._decoded_path(jid)).exists()
            assert (await server.delete_job(jid))["deleted"]
        finally:
            release.set()
            await worker
        infer.assert_not_called()
        assert not Path(server._job_dir(jid)).exists()
        assert (await server.get_job(jid)).status_code == 404

    asyncio.run(run())


def test_cancelled_upload_removes_private_directory(runtime, monkeypatch, wav):
    async def run():
        upload = _upload(wav(1))
        started = asyncio.Event()

        async def blocked(size):
            started.set()
            await asyncio.Event().wait()

        monkeypatch.setattr(upload, "read", blocked)
        task = asyncio.create_task(server.create_job(upload, "m", None, None))
        await asyncio.wait_for(started.wait(), 2)
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        assert not list(Path(server.JOBS_DIR).iterdir())
        assert server.job_queue.empty()

    asyncio.run(run())
