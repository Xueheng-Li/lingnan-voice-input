"""Runaway-decode guard unit tests (mock model, no GPU required)."""
import json
import threading
import time
import urllib.error
import urllib.request
import uuid

import pytest
from conftest import FakeModel

import server


# ---------------------------------------------------------------- pure helpers
def test_max_tokens_for_bounds():
    assert server.max_tokens_for(0) == 32
    assert server.max_tokens_for(1.0) == 37
    assert server.max_tokens_for(12.0) == 92
    assert server.max_tokens_for(1.0, rate=8.0) == 40  # ASR_TOKENS_PER_SEC override
    assert server.max_tokens_for(0.01) == 33  # ceil
    assert server.max_tokens_for(60.0, rate=16.0) == 992  # meeting job chunk
    assert server.max_tokens_for(5000.0) == 8192  # cap
    assert server.max_tokens_for(-3) == 32
    assert server.max_tokens_for(float("nan")) == 32


def test_count_units():
    assert server.count_units("") == 0
    assert server.count_units("你好，管家。") == 4
    assert server.count_units("打开 Wi-Fi 和 ChatGPT") == 3 + 3  # 打开和 + Wi, Fi, ChatGPT
    assert server.count_units("café ok") == 2


def test_audio_seconds_from_header(wav, tmp_path):
    p = wav(2.5)
    assert abs(server.audio_seconds(p) - 2.5) < 1e-6
    bad = tmp_path / "x.wav"
    bad.write_bytes(b"\0" * (44 + 32000))
    assert abs(server.audio_seconds(str(bad)) - 1.0) < 1e-6  # byte estimate


# ---------------------------------------------------------------- bounded decode
def test_bounded_eos(wav):
    m = FakeModel(eos_after=3)
    r = server._transcribe_bounded(m, wav(1.0), max_tokens=40)
    assert r.stopped == "eos" and r.generation_tokens == 3
    assert r.language == "Chinese" and len(r.text) == 3
    assert r.segments[0]["start"] == 0.0 and abs(r.segments[0]["end"] - 1.0) < 1e-6


def test_bounded_max_tokens(wav):
    m = FakeModel(eos_after=None)
    r = server._transcribe_bounded(m, wav(1.0), max_tokens=40)
    assert r.stopped == "max_tokens" and r.generation_tokens == 40


def test_bounded_deadline(wav):
    m = FakeModel(eos_after=None, token_s=0.01)
    t = time.monotonic()
    r = server._transcribe_bounded(m, wav(1.0), max_tokens=8192, deadline_s=0.3)
    assert r.stopped == "deadline"
    assert time.monotonic() - t < 1.0
    assert 0 < r.generation_tokens < 8192


def test_bounded_cancel_stops_next_token(wav):
    m = FakeModel(eos_after=None, token_s=0.01)
    ev = threading.Event()
    threading.Timer(0.2, ev.set).start()
    r = server._transcribe_bounded(m, wav(1.0), max_tokens=8192, cancel=ev)
    assert r.stopped == "cancelled"
    assert m.closed_at  # generator closed (no background decode left)


def test_feature_check():
    assert server._check_guard_features(FakeModel()) == []

    class Old:
        sample_rate = 16000

    missing = server._check_guard_features(Old())
    assert "stream_generate" in missing and "_tokenizer" in missing


# ---------------------------------------------------------------- live server
def _post(base, path, seconds, timeout):
    import io

    import numpy as np
    import soundfile as sf
    buf = io.BytesIO()
    sf.write(buf, np.zeros(int(seconds * 16000), dtype=np.int16), 16000, format="WAV", subtype="PCM_16")
    b = "----x" + uuid.uuid4().hex
    body = b"".join([
        f"--{b}\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nQwen3-ASR-1.7B\r\n".encode(),
        f"--{b}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\n"
        f"Content-Type: audio/wav\r\n\r\n".encode() + buf.getvalue() + b"\r\n",
        f"--{b}--\r\n".encode()])
    req = urllib.request.Request(base + path, data=body, method="POST",
                                 headers={"Content-Type": f"multipart/form-data; boundary={b}"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


def _health(base, timeout=2.0):
    t = time.monotonic()
    with urllib.request.urlopen(base + "/health", timeout=timeout) as r:
        return json.loads(r.read().decode()), time.monotonic() - t


def test_sync_response_fields_and_dedicated_thread(live):
    base, set_model, loaded_on = live
    m = FakeModel(eos_after=4)
    set_model(m)
    out = _post(base, "/v1/audio/transcriptions", 1.0, 10)
    assert out["stopped"] == "eos" and out["generation_tokens"] == 4
    assert out["max_tokens"] == 37 and len(out["text"]) == 4
    assert out["segments"] and out["segments"][0]["start"] == 0.0
    # load and inference ran on the same dedicated thread
    assert loaded_on and loaded_on[0].startswith("mlx-asr")
    assert m.threads == [loaded_on[0]]


def test_sync_runaway_capped_by_duration(live):
    base, set_model, _ = live
    set_model(FakeModel(eos_after=None))
    out = _post(base, "/v1/audio/transcriptions", 2.0, 10)
    assert out["stopped"] == "max_tokens" and out["generation_tokens"] == 42  # ceil(5*2)+32


def test_health_answers_during_decode(live):
    base, set_model, _ = live
    m = FakeModel(eos_after=None, token_s=0.01)
    set_model(m)
    old = server.ASR_SYNC_DEADLINE_S
    server.ASR_SYNC_DEADLINE_S = 2.0
    try:
        res = {}
        th = threading.Thread(target=lambda: res.update(out=_post(base, "/v1/audio/transcriptions", 4.0, 30)))
        th.start()
        assert m.started.wait(5)
        lats = []
        busy_seen = False
        for _ in range(5):
            h, lat = _health(base)
            lats.append(lat)
            busy_seen = busy_seen or h.get("busy") == 1
            time.sleep(0.1)
        th.join(30)
        assert max(lats) < 1.0, lats
        assert busy_seen
    finally:
        server.ASR_SYNC_DEADLINE_S = old
    # 4 s of audio: max_tokens 64, deadline max(2, 4) = 4 s -> whichever comes first
    assert res["out"]["stopped"] in ("max_tokens", "deadline")


def test_deadline_stops_slow_decode(live):
    base, set_model, _ = live
    set_model(FakeModel(eos_after=None, token_s=0.05))
    old = server.ASR_SYNC_DEADLINE_S
    server.ASR_SYNC_DEADLINE_S = 0.5
    try:
        t = time.monotonic()
        out = _post(base, "/v1/audio/transcriptions", 0.3, 10)
        assert out["stopped"] == "deadline"
        assert time.monotonic() - t < 2.0
    finally:
        server.ASR_SYNC_DEADLINE_S = old


def test_disconnect_cancels_and_next_request_starts(live):
    base, set_model, _ = live
    m = FakeModel(eos_after=None, token_s=0.01)
    set_model(m)
    old = server.ASR_SYNC_DEADLINE_S
    server.ASR_SYNC_DEADLINE_S = 30.0
    try:
        t0 = time.monotonic()
        with pytest.raises((TimeoutError, urllib.error.URLError, OSError)):
            _post(base, "/v1/audio/transcriptions", 60.0, 0.5)  # client gives up at 0.5 s
        # decode ends shortly after the disconnect (poll 0.2 s + one token)
        deadline = time.monotonic() + 3
        while not m.closed_at and time.monotonic() < deadline:
            time.sleep(0.02)
        assert m.closed_at, "decode kept running after the client left"
        assert m.closed_at[0] - t0 < 0.5 + 0.5 + 0.2
        # next request runs right away
        set_model(FakeModel(eos_after=2))
        t = time.monotonic()
        out = _post(base, "/v1/audio/transcriptions", 1.0, 5)
        assert out["stopped"] == "eos" and time.monotonic() - t < 1.0
    finally:
        server.ASR_SYNC_DEADLINE_S = old


def test_queued_request_dropped_when_client_leaves(live):
    base, set_model, _ = live
    m = FakeModel(eos_after=None, token_s=0.02)  # first request decodes >= 2 s (max_tokens 96)
    set_model(m)
    res = {}
    th = threading.Thread(target=lambda: res.update(out=_post(base, "/v1/audio/transcriptions", 8.0, 30)))
    th.start()
    assert m.started.wait(5)
    with pytest.raises((TimeoutError, urllib.error.URLError, OSError)):
        _post(base, "/v1/audio/transcriptions", 8.0, 0.3)  # queued behind it, gives up
    h, _ = _health(base)
    th.join(30)
    assert res["out"]["stopped"] in ("max_tokens", "deadline")
    time.sleep(0.3)
    assert m.calls == 1, "abandoned queued request must not be decoded"
    h, _ = _health(base)
    assert h["queued"] == 0 and h["busy"] == 0


def test_job_chunk_uses_job_budget(live, tmp_path):
    base, set_model, _ = live
    m = FakeModel(eos_after=None)
    set_model(m)
    job = _post(base, "/v1/jobs", 3.0, 10)
    jid = job["job_id"]
    st = None
    for _ in range(100):
        with urllib.request.urlopen(f"{base}/v1/jobs/{jid}", timeout=5) as r:
            st = json.loads(r.read().decode())
        if st["status"] in ("done", "failed"):
            break
        time.sleep(0.1)
    assert st and st["status"] == "done", st
    # 3 s chunk at 16/s + 32 = 80 tokens
    assert len(st["segments"][0]["text"]) == 80
