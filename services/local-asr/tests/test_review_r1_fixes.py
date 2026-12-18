"""Review R1 fixes for bounded decoding and streaming cancellation.

R1-02: a queued request whose client left must not be inferred even when the slot frees up
before the next disconnect poll (the old code only noticed the disconnect on the next 0.2 s poll).
"""
import asyncio
import io
import json
import socket
import threading
import time
import urllib.request
import wave

import pytest

import server


def _wav_bytes(seconds: float = 1.0) -> bytes:
    b = io.BytesIO()
    with wave.open(b, "wb") as f:
        f.setnchannels(1)
        f.setsampwidth(2)
        f.setframerate(16000)
        f.writeframes(bytes(int(32000 * seconds)))
    return b.getvalue()


def _run(coro):
    loop = asyncio.new_event_loop()
    try:
        return loop.run_until_complete(coro)
    finally:
        loop.close()


def test_r1_02_slot_freed_before_next_poll_is_not_inferred(monkeypatch):
    """Reviewer probe order: disconnect at 0.02 s, slot released at 0.06 s, poll every 0.2 s."""
    from starlette.datastructures import UploadFile

    calls = []

    async def scenario():
        monkeypatch.setattr(server, "model", object())
        monkeypatch.setattr(server, "inference_semaphore", asyncio.Semaphore(0))
        monkeypatch.setattr(server, "_infer",
                            lambda *a, **kw: calls.append(1) or server.Transcript("x", [], 1, "eos"))
        monkeypatch.setattr(server, "ASR_DISCONNECT_POLL_S", 0.2)
        start = time.monotonic()

        class Req:
            async def is_disconnected(self):
                return time.monotonic() - start >= 0.02

        async def earlier_request_finishes():
            await asyncio.sleep(0.06)
            server.inference_semaphore.release()

        t = asyncio.create_task(earlier_request_finishes())
        resp = await server.transcribe(request=Req(), file=UploadFile(io.BytesIO(_wav_bytes()), filename="a.wav"),
                                       model_name="m", context=None, prompt=None)
        await t
        # the slot was handed back: a later request can take it immediately
        got = await asyncio.wait_for(server.inference_semaphore.acquire(), 0.5)
        return resp, got

    resp, got = _run(scenario())
    assert calls == []
    assert getattr(resp, "status_code", 200) == 499
    assert got is True


def test_r1_02_connected_client_still_inferred_after_queue(monkeypatch):
    """The extra check must not drop a client that is still waiting."""
    from starlette.datastructures import UploadFile

    calls = []

    async def scenario():
        monkeypatch.setattr(server, "model", object())
        monkeypatch.setattr(server, "inference_semaphore", asyncio.Semaphore(0))
        monkeypatch.setattr(server, "_infer",
                            lambda *a, **kw: calls.append(1) or server.Transcript("好", [], 1, "eos"))
        monkeypatch.setattr(server, "ASR_DISCONNECT_POLL_S", 0.2)

        class Req:
            async def is_disconnected(self):
                return False

        async def release():
            await asyncio.sleep(0.06)
            server.inference_semaphore.release()

        t = asyncio.create_task(release())
        out = await server.transcribe(request=Req(), file=UploadFile(io.BytesIO(_wav_bytes()), filename="a.wav"),
                                      model_name="m", context=None, prompt=None)
        await t
        return out

    out = _run(scenario())
    assert calls == [1] and out["text"] == "好" and out["stopped"] == "eos"


def test_r1_02_http_abandoned_queued_request_not_inferred(monkeypatch):
    """Real uvicorn + HTTP (reviewer queue_http_probe order): first request holds the slot until the
    second client times out at 0.04 s; the slot frees before the next 0.2 s poll."""
    import uvicorn

    started = threading.Event()
    release = threading.Event()
    calls = []

    def infer(*a, **kw):
        calls.append(time.monotonic())
        started.set()
        if len(calls) == 1:
            assert release.wait(5)
        return server.Transcript("ok", [], 1, "eos")

    monkeypatch.setattr(server, "_load_model", lambda repo: object())
    monkeypatch.setattr(server, "_check_guard_features", lambda m: [])
    monkeypatch.setattr(server, "_infer", infer)
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    srv = uvicorn.Server(uvicorn.Config(server.app, host="127.0.0.1", port=port, log_level="error"))
    th = threading.Thread(target=srv.run, daemon=True)
    th.start()
    body = (b'--b\r\nContent-Disposition: form-data; name="file"; filename="a.wav"\r\n'
            b"Content-Type: audio/wav\r\n\r\n" + _wav_bytes() + b"\r\n--b--\r\n")

    def post(timeout):
        req = urllib.request.Request(f"http://127.0.0.1:{port}/v1/audio/transcriptions", data=body,
                                     headers={"Content-Type": "multipart/form-data; boundary=b"})
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read())

    try:
        t0 = time.monotonic()
        while not srv.started:
            assert time.monotonic() - t0 < 20
            time.sleep(0.02)
        first = threading.Thread(target=post, args=(3,))
        first.start()
        assert started.wait(3)
        with pytest.raises((TimeoutError, OSError)):
            post(0.04)
        release.set()
        first.join(3)
        time.sleep(0.4)
        assert len(calls) == 1, calls
        # the service is still usable afterwards
        assert post(3)["text"] == "ok"
        assert len(calls) == 2
    finally:
        release.set()
        srv.should_exit = True
        th.join(10)
