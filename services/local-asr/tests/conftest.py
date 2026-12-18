"""Shared fixtures for local-asr-service tests.

Most tests use a fake model (no GPU): it mimics the mlx-audio 0.5.1 Qwen3-ASR
surface the server uses (stream_generate / _tokenizer / extract_language /
sample_rate) and records which thread loaded and ran it.
"""
import os
import socket
import sys
import tempfile
import threading
import time

import numpy as np
import pytest
import soundfile as sf

HERE = os.path.dirname(os.path.abspath(__file__))
SERVICE = os.path.dirname(HERE)
sys.path.insert(0, SERVICE)
os.environ.setdefault("ASR_JOBS_DIR", tempfile.mkdtemp(prefix="asr-test-jobs-"))

import server  # noqa: E402


def pytest_configure(config):
    config.addinivalue_line("markers", "slow: needs the real MLX model (RUN_SLOW=1)")


def pytest_collection_modifyitems(config, items):
    if os.environ.get("RUN_SLOW") == "1":
        return
    skip = pytest.mark.skip(reason="real-model test; set RUN_SLOW=1")
    for it in items:
        if "slow" in it.keywords:
            it.add_marker(skip)


class _Tok:
    def decode(self, tokens, skip_special_tokens=True):
        return "language Chinese<asr_text>" + "".join(chr(0x4E00 + (t % 200)) for t in tokens)


class FakeModel:
    """eos_after=None -> never emits EOS (runaway). token_s = seconds per token."""

    sample_rate = 16000

    def __init__(self, eos_after=5, token_s=0.0):
        self.eos_after = eos_after
        self.token_s = token_s
        self._tokenizer = _Tok()
        self.calls = 0
        self.threads = []
        self.closed_at = []  # monotonic time the generator stopped
        self.started = threading.Event()

    def extract_language(self, text):
        if "<asr_text>" in text and text.startswith("language "):
            return (text[len("language "): text.find("<asr_text>")].strip(),
                    text[text.find("<asr_text>") + len("<asr_text>"):])
        return "English", text

    def stream_generate(self, audio, *, max_tokens=8192, sampler=None, system_prompt=None, **kw):
        self.calls += 1
        self.threads.append(threading.current_thread().name)
        self.started.set()
        n = 0
        try:
            while n != max_tokens:
                if self.eos_after is not None and n >= self.eos_after:
                    return
                if self.token_s:
                    time.sleep(self.token_s)
                yield n + 1, None
                n += 1
        finally:
            self.closed_at.append(time.monotonic())


def write_wav(path, seconds, sr=16000):
    sf.write(path, np.zeros(int(seconds * sr), dtype=np.int16), sr, subtype="PCM_16")
    return path


@pytest.fixture
def wav(tmp_path):
    def make(seconds):
        return write_wav(str(tmp_path / f"a{seconds}.wav"), seconds)
    return make


def _free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


@pytest.fixture
def live(monkeypatch):
    """Start the real FastAPI app under uvicorn in a thread with a fake model.
    Yields (base_url, set_model) where set_model(fake) swaps the loaded model."""
    import uvicorn

    holder = {"model": FakeModel()}
    loaded_on = []

    def fake_load(repo):
        loaded_on.append(threading.current_thread().name)
        return holder["model"]

    monkeypatch.setattr(server, "_load_model", fake_load)
    port = _free_port()
    cfg = uvicorn.Config(server.app, host="127.0.0.1", port=port, log_level="warning")
    srv = uvicorn.Server(cfg)
    th = threading.Thread(target=srv.run, daemon=True)
    th.start()
    t0 = time.time()
    while not srv.started:
        if time.time() - t0 > 20:
            raise RuntimeError("test server did not start")
        time.sleep(0.05)

    def set_model(m):
        holder["model"] = m
        server.model = m

    try:
        yield f"http://127.0.0.1:{port}", set_model, loaded_on
    finally:
        srv.should_exit = True
        th.join(timeout=10)
