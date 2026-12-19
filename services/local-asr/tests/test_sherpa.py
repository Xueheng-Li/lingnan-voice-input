"""Offline contract tests. No native runtime or real weights required."""
import sys
import threading
from types import SimpleNamespace
from unittest.mock import Mock, call

import numpy as np
import pytest
import soundfile as sf
from fastapi.testclient import TestClient

import server
from backends import cpu_backend, mlx_backend, select_backend, sherpa_backend, transformers_backend


def test_auto_respects_existing_models(monkeypatch, tmp_path):
    monkeypatch.delenv("CPU_ASR_MODEL", raising=False)
    monkeypatch.delenv("SHERPA_ASR_MODEL", raising=False)
    monkeypatch.setattr(sherpa_backend, "default_repo", str(tmp_path))
    monkeypatch.setattr("platform.system", lambda: "Windows")
    monkeypatch.setattr(transformers_backend, "gpu_available", lambda: False)
    assert select_backend("auto") is sherpa_backend
    assert select_backend("cpu") is cpu_backend
    monkeypatch.setenv("CPU_ASR_MODEL", "small")
    assert select_backend("auto") is cpu_backend
    monkeypatch.delenv("CPU_ASR_MODEL")
    monkeypatch.setattr(transformers_backend, "gpu_available", lambda: True)
    assert select_backend("auto") is transformers_backend
    monkeypatch.setattr("platform.system", lambda: "Darwin")
    monkeypatch.setattr("platform.machine", lambda: "arm64")
    assert select_backend("auto") is mlx_backend


def test_missing_runtime_and_files(monkeypatch, tmp_path):
    monkeypatch.setitem(sys.modules, "sherpa_onnx", None)
    with pytest.raises(RuntimeError, match="sherpa-onnx"):
        select_backend("sherpa").load(str(tmp_path))
    monkeypatch.setitem(sys.modules, "sherpa_onnx", Mock())
    with pytest.raises(RuntimeError, match="SHERPA_ASR_MODEL"):
        sherpa_backend.load(str(tmp_path))


@pytest.fixture
def recognizer(monkeypatch, tmp_path):
    (tmp_path / "tokenizer").mkdir()
    for name in ("conv_frontend.onnx", "encoder.int8.onnx", "decoder.int8.onnx",
                 "tokenizer/vocab.json", "tokenizer/merges.txt", "tokenizer/tokenizer_config.json"):
        (tmp_path / name).touch()
    model = Mock()
    streams = []

    def stream():
        obj = Mock(result=SimpleNamespace(tokens=["岭", "南"], text="岭南。"))
        streams.append(obj)
        return obj

    model.create_stream.side_effect = stream
    factory = Mock(return_value=model)
    monkeypatch.setitem(sys.modules, "sherpa_onnx", SimpleNamespace(
        OfflineRecognizer=SimpleNamespace(from_qwen3_asr=factory)))
    monkeypatch.setenv("SHERPA_ASR_MODEL", str(tmp_path))
    monkeypatch.setenv("ASR_BACKEND", "sherpa")
    return factory, model, streams


def audio(tmp_path, seconds):
    path = tmp_path / "speech.wav"
    sf.write(path, np.ones(16000 * seconds, dtype=np.int16), 16000)
    return str(path)


def test_sherpa_http(recognizer, tmp_path, wav):
    factory, model, streams = recognizer
    with TestClient(server.app) as client:
        assert factory.call_args.kwargs["provider"] == "cpu"
        assert factory.call_args.kwargs["decoder"] == str(tmp_path / "decoder.int8.onnx")
        assert client.get("/health").json()["engine"] == "sherpa-onnx"
        assert client.get("/v1/models").json()["data"][0]["id"] == "Qwen3-ASR-0.6B-int8"

        def post(path, **data):
            with open(path, "rb") as f:
                return client.post("/v1/audio/transcriptions", files={"file": f}, data=data).json()

        assert post(wav(1))["text"] == ""
        model.decode_stream.assert_not_called()
        speech = audio(tmp_path, 1)
        out = post(speech, context=" 岭南\nClaude Code，Qwen3 ", prompt="ignored")
        assert out["stopped"] == "eos" and out["generation_tokens"] == 2
        assert out["segments"] == [{"start": 0, "end": 1, "text": "岭南。"}]
        assert streams[0].set_option.call_args_list == [
            call("hotwords", "岭南,Claude Code,Qwen3"), call("max_new_tokens", "37")]
        post(speech)
        streams[1].set_option.assert_called_once_with("max_new_tokens", "37")
        assert streams[1].accept_waveform.call_args.args[0] == 16000


def test_sherpa_bounds(recognizer, tmp_path):
    _, model, streams = recognizer
    path = audio(tmp_path, 16)
    cancel = threading.Event()

    def run(limit=200, deadline=None):
        return sherpa_backend.infer(model, path, max_tokens=limit, deadline_s=deadline,
                                    cancel=cancel, system_prompt=None)

    assert run(deadline=0).stopped == "deadline"
    assert not streams
    assert run(6).stopped == "max_tokens"
    assert len(streams) == 1
    result = run(70)
    assert result.text == "岭南。岭南。" and result.segments[1]["start"] == 15
    streams[-1].set_option.assert_called_once_with("max_new_tokens", "68")
    model.decode_stream.side_effect = lambda stream: cancel.set()
    assert run().stopped == "cancelled"
    assert len(streams) == 4
    assert sherpa_backend._hotwords("岭南," + "长" * 50) == "岭南"
