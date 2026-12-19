"""Worker/checkpoint and cancellation regressions, with deterministic barriers."""
import asyncio
import io
import json
import os
import stat
import threading
from contextlib import contextmanager
from pathlib import Path
from unittest.mock import Mock

import numpy as np
import pytest
import soundfile as sf
from fastapi.testclient import TestClient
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
    monkeypatch.setattr(server, "_storage_failures", set())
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


@pytest.mark.parametrize("fault", ["mkdir", "collision", "write", "state"])
def test_job_storage_failure_is_503_and_only_cleans_own_upload(runtime, monkeypatch, wav, fault):
    upload = Path(wav(1)).read_bytes()
    root = Path(server.JOBS_DIR)
    existing = root / ("a" * 32)
    existing.mkdir()
    sentinel = existing / "audio.wav"
    sentinel.write_bytes(b"keep")
    if fault == "mkdir":
        monkeypatch.setattr(os, "mkdir", Mock(side_effect=PermissionError("private path")))
    elif fault == "collision":
        monkeypatch.setattr(server.uuid, "uuid4", lambda: Mock(hex=existing.name))
    elif fault == "write":
        private_file = server._private_file

        @contextmanager
        def fail_write(path, mode):
            with private_file(path, mode) as stream:
                if mode == "xb":
                    stream.write(b"partial")
                    raise OSError("disk full")
                yield stream

        monkeypatch.setattr(server, "_private_file", fail_write)
    else:
        monkeypatch.setattr(server, "_save_state", Mock(side_effect=PermissionError()))

    client = TestClient(server.app, raise_server_exceptions=False)
    response = client.post("/v1/jobs", files={"file": ("audio.wav", upload, "audio/wav")})
    assert response.status_code == 503
    assert response.json() == {"error": "job storage unavailable"}
    assert server.job_queue.empty()
    assert list(root.iterdir()) == [existing] and sentinel.read_bytes() == b"keep"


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


def _restart():
    server.job_queue = asyncio.Queue()
    server._requeue_interrupted()


@pytest.mark.parametrize("cache", ["legacy", "recorded", "atomic", "wrong_rate",
                                    "stereo", "float", "corrupt", "valid"])
def test_restart_checks_normalized_audio(runtime, wav, monkeypatch, cache):
    monkeypatch.setattr(server, "JOB_CHUNK_SECONDS", 60)
    lengths = []

    def infer(model, path, **kwargs):
        lengths.append(sf.info(path).frames)
        return _result()

    monkeypatch.setattr(server, "_infer", infer)

    async def run():
        jid = await _submit(wav(60))
        state = server._load_state(jid)
        if cache == "legacy":
            del state["engine"], state["model_key"]
        else:
            state.update(status="processing", sample_rate=16000, channels=1, total_frames=960000,
                         total_chunks=1, total_seconds=60, decoded_atomic=cache != "recorded")
        server._save_state(jid, state)
        path = Path(server._decoded_path(jid))
        if cache == "corrupt":
            path.write_bytes(b"bad")
        else:
            n = 240000 if cache in {"legacy", "recorded", "atomic"} else 960000
            channels = 2 if cache == "stereo" else 1
            sf.write(path, np.zeros((n, channels), dtype=np.float32),
                     8000 if cache == "wrong_rate" else 16000,
                     subtype="FLOAT" if cache == "float" else "PCM_16")
        decode = Mock(wraps=server._ffmpeg_decode)
        monkeypatch.setattr(server, "_ffmpeg_decode", decode)
        _restart()
        await _drain()
        result = await server.get_job(jid)
        assert result["status"] == "done" and result["total_seconds"] == 60
        assert lengths == [960000]
        assert decode.call_count == int(cache != "valid")

    asyncio.run(run())


@pytest.mark.parametrize("fault", ["rebuild", "short_read"])
def test_audio_length_mismatch_fails_before_inference(runtime, wav, monkeypatch, fault):
    infer = Mock(return_value=_result())
    monkeypatch.setattr(server, "_infer", infer)

    async def run():
        jid = await _submit(wav(1))
        if fault == "rebuild":
            state = server._load_state(jid)
            state.update(status="processing", sample_rate=16000, channels=1, total_frames=32000,
                         total_chunks=2, total_seconds=2)
            server._save_state(jid, state)
            _restart()
        else:
            read = sf.SoundFile.read
            monkeypatch.setattr(sf.SoundFile, "read", lambda *a, **kw: read(*a, **kw)[:-1])
        await _drain()
        result = await server.get_job(jid)
        assert result["status"] == "failed" and result["progress"] == 0
        assert "frame count" in result["error"] or "incomplete normalized" in result["error"]
        infer.assert_not_called()

    asyncio.run(run())


@pytest.mark.parametrize("active", [False, True])
def test_blocked_audio_deletion_is_retryable(runtime, wav, monkeypatch, active):
    async def run():
        jid = await _submit(wav(1))
        directory = Path(server._job_dir(jid))
        unlink = os.unlink

        def block(path, *args, **kwargs):
            if Path(path).name == "audio.wav":
                raise PermissionError("file in use")
            unlink(path, *args, **kwargs)

        with monkeypatch.context() as patch:
            patch.setattr(os, "unlink", block)
            if active:
                started = threading.Event()
                release = threading.Event()

                def infer(*args, **kwargs):
                    started.set()
                    assert release.wait(5)
                    return _result()

                patch.setattr(server, "_infer", infer)
                worker = asyncio.create_task(_drain())
                try:
                    assert await asyncio.to_thread(started.wait, 2)
                    assert (await server.delete_job(jid))["was_processing"]
                finally:
                    release.set()
                    await worker
            response = await server.delete_job(jid)
            assert response.status_code == 503 and not json.loads(response.body)["deleted"]
            assert (await server.get_job(jid)).status_code == 503
            _restart()
            assert server.job_queue.empty()
            assert (directory / "audio.wav").exists() and (directory / ".cancel").exists()
            assert (directory / "state.json").exists()
        assert await server.delete_job(jid) == {"deleted": True}
        assert not directory.exists()
        assert (await server.get_job(jid)).status_code == 404
        assert (await server.delete_job(jid)).status_code == 404

    asyncio.run(run())


@pytest.mark.parametrize("fault", ["missing", "invalid", "denied", "busy_directory"])
def test_state_unavailable_never_means_deleted(runtime, wav, monkeypatch, fault):
    async def run():
        jid = await _submit(wav(1))
        state = Path(server._state_path(jid))
        with monkeypatch.context() as patch:
            if fault == "missing":
                state.unlink()
            if fault == "invalid":
                state.write_bytes(b"[]")
            if fault == "denied":
                patch.setattr(server, "_load_state", Mock(side_effect=PermissionError()))
            if fault == "busy_directory":
                patch.setattr(os, "rmdir", Mock(side_effect=PermissionError()))
                assert (await server.delete_job(jid)).status_code == 503
            assert (await server.get_job(jid)).status_code == 503
        assert (await server.delete_job(jid))["deleted"]
        assert (await server.get_job(jid)).status_code == 404

    asyncio.run(run())


@pytest.mark.parametrize("fault", ["transient", "persistent", "startup"])
def test_failed_state_replace_isolated(runtime, wav, monkeypatch, capsys, fault):
    infer = Mock(return_value=_result())
    monkeypatch.setattr(server, "_infer", infer)

    async def run():
        first = await _submit(wav(1))
        second = await _submit(wav(1))
        path = server._state_path(first)
        before = Path(path).read_bytes()
        replace = os.replace
        calls = []

        def blocked(src, dst):
            if dst == path and (fault != "transient" or not calls):
                calls.append(dst)
                raise PermissionError("private text")
            replace(src, dst)

        with monkeypatch.context() as patch:
            patch.setattr(os, "replace", blocked)
            if fault == "startup":
                _restart()
            await _drain()
            assert (await server.get_job(second))["status"] == "done"
            if fault == "transient":
                assert (await server.get_job(first))["status"] == "done"
                assert len(calls) == 1
                return
            assert (await server.get_job(first)).status_code == 503
            assert Path(path).read_bytes() == before
            assert 1 <= len(calls) <= 6
            logs = capsys.readouterr().out
            assert first in logs and "private text" not in logs and "广州" not in logs
        _restart()
        await _drain()
        assert (await server.get_job(first))["status"] == "done"
        assert infer.call_count == 2

    asyncio.run(run())


def test_resume_after_second_checkpoint_write_failure(runtime, wav, monkeypatch):
    infer = Mock(return_value=_result())
    monkeypatch.setattr(server, "_infer", infer)

    async def run():
        first = await _submit(wav(2))
        second = await _submit(wav(1))
        path = server._state_path(first)
        replace = os.replace

        def blocked(src, dst):
            if dst == path and infer.call_count >= 2:
                raise PermissionError("state file busy")
            replace(src, dst)

        with monkeypatch.context() as patch:
            patch.setattr(os, "replace", blocked)
            await _drain()
            assert (await server.get_job(second))["status"] == "done"
            assert (await server.get_job(first)).status_code == 503
            saved = server._load_state(first)
            assert saved["processed_chunk_index"] == 1 and saved["progress"] == 0.5
            assert len(saved["segments"]) == 1
        _restart()
        await _drain()
        resumed = await server.get_job(first)
        assert infer.call_count == 4  # two, then the other job, then only the missing chunk
        assert resumed["status"] == "done" and resumed["text"] == "okok"
        assert [seg["start"] for seg in resumed["segments"]] == [0, 1]

    asyncio.run(run())


def test_dead_worker_rejects_new_jobs(runtime, wav, monkeypatch):
    async def run():
        worker = asyncio.create_task(asyncio.sleep(0))
        await worker
        monkeypatch.setattr(server, "_worker_task", worker)
        health = await server.health()
        assert health.status_code == 503 and json.loads(health.body)["status"] == "degraded"
        response = await server.create_job(_upload(wav(1)), "m", None, None)
        assert response.status_code == 503
        assert server.job_queue.empty() and not list(Path(server.JOBS_DIR).iterdir())

    asyncio.run(run())
