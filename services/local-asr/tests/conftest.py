"""Shared fixtures for local-asr-service tests.

Most tests use a fake model (no GPU): it mimics the mlx-audio 0.5.1 Qwen3-ASR
surface the server uses (stream_generate / _tokenizer / extract_language /
sample_rate) and records which thread loaded and ran it.
"""
import importlib
import os
import shutil
import socket
import sys
import threading
import time

import numpy as np
import pytest
import soundfile as sf

HERE = os.path.dirname(os.path.abspath(__file__))
SERVICE = os.path.dirname(HERE)
sys.path.insert(0, SERVICE)

server = importlib.import_module("server")


def pytest_configure(config):
    config.addinivalue_line("markers", "slow: needs the real MLX model (RUN_SLOW=1)")


def pytest_collection_modifyitems(config, items):
    if os.environ.get("RUN_SLOW") == "1":
        return
    skip = pytest.mark.skip(reason="real-model test; set RUN_SLOW=1")
    for it in items:
        if "slow" in it.keywords:
            it.add_marker(skip)


@pytest.fixture(autouse=True)
def offline_runtime(request, tmp_path, monkeypatch):
    """Run the original guard tests unchanged, including on non-Apple hosts."""
    if request.node.get_closest_marker("slow"):
        return
    from types import SimpleNamespace

    monkeypatch.setenv("ASR_BACKEND", "mlx")
    monkeypatch.setattr(server, "JOBS_DIR", str(tmp_path / "jobs"))
    monkeypatch.setattr(server, "_backend", server.mlx_backend)
    monkeypatch.setattr(server, "_guard_ok", False)
    core = SimpleNamespace(array=np.ndarray, clear_cache=lambda: None)
    modules = {
        "mlx": SimpleNamespace(core=core),
        "mlx.core": core,
        "mlx_audio.stt.utils": SimpleNamespace(load_audio=lambda path: sf.read(path)[0]),
        "mlx_audio.lm.sample_utils": SimpleNamespace(make_sampler=lambda *a, **kw: None),
        "mlx_audio.stt.models.qwen3_asr.qwen3_asr": SimpleNamespace(
            split_audio_into_chunks=lambda audio, **kw: [(audio, 0.0)]
        ),
    }
    for name, module in modules.items():
        monkeypatch.setitem(sys.modules, name, module)


@pytest.fixture
def wav_decoder(monkeypatch):
    """Only substitute ffmpeg for already-normalized job fixtures."""
    async def decode(src, dst):
        info = sf.info(src)
        assert (info.samplerate, info.channels, info.subtype) == (16000, 1, "PCM_16")
        shutil.copyfile(src, dst)

    monkeypatch.setattr(server, "FFMPEG_BIN", sys.executable)
    monkeypatch.setattr(server, "_ffmpeg_decode", decode)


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
def live(monkeypatch, wav_decoder):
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
