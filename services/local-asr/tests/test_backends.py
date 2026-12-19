"""Cross-platform contracts with real HTTP handlers and mock inference libraries."""
import io
import sys
import threading
import time
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import numpy as np
import pytest
import soundfile as sf
from conftest import FakeModel
from fastapi.testclient import TestClient

import server
from backends import cpu_backend, mlx_backend, select_backend, sherpa_backend, transformers_backend


@pytest.mark.parametrize("system,machine,gpu,expected", [
    ("Darwin", "arm64", True, mlx_backend),
    ("Darwin", "x86_64", False, cpu_backend),
    ("Linux", "aarch64", True, transformers_backend),
    ("Windows", "AMD64", True, transformers_backend),
    ("Windows", "ARM64", False, cpu_backend),
    ("Linux", "x86_64", False, cpu_backend),
])
def test_auto(monkeypatch, tmp_path, system, machine, gpu, expected):
    monkeypatch.delenv(sherpa_backend.model_env, raising=False)
    monkeypatch.setattr(sherpa_backend, "default_repo", str(tmp_path / "absent"))
    monkeypatch.setattr("platform.system", lambda: system)
    monkeypatch.setattr("platform.machine", lambda: machine)
    probe = Mock(return_value=gpu)
    monkeypatch.setitem(sys.modules, "torch", SimpleNamespace(cuda=SimpleNamespace(is_available=probe)))
    assert select_backend("auto") is expected
    assert probe.called == (system != "Darwin")


def test_selection_errors(monkeypatch):
    with pytest.raises(ValueError, match="ASR_BACKEND"):
        select_backend("typo")
    monkeypatch.setitem(sys.modules, "torch", None)
    assert not transformers_backend.gpu_available()
    with pytest.raises(RuntimeError, match="CUDA/ROCm"):
        select_backend("transformers").load("model")
    monkeypatch.setitem(sys.modules, "faster_whisper", None)
    with pytest.raises(RuntimeError, match="faster-whisper"):
        select_backend("cpu").load("tiny")
    monkeypatch.setitem(sys.modules, "mlx_audio.stt.utils", None)
    with pytest.raises(RuntimeError, match="mlx-audio"):
        select_backend("mlx").load("model")


def upload(client, path, endpoint="/v1/audio/transcriptions", **data):
    return client.post(endpoint, data=data, files={"file": ("input.wav", Path(path).read_bytes())})


def test_mlx_contract_and_degraded_inference(monkeypatch, wav, capsys):
    loader = Mock(return_value=object())
    generate = Mock(return_value=SimpleNamespace(text="广州", generation_tokens=37))
    monkeypatch.setitem(sys.modules, "mlx_audio.stt.generate",
                        SimpleNamespace(generate_transcription=generate))
    monkeypatch.setattr(sys.modules["mlx_audio.stt.utils"], "load_model", loader, raising=False)
    monkeypatch.setenv("MLX_ASR_MODEL", "local-weights")
    with TestClient(server.app) as client:
        loader.assert_called_once_with("local-weights")
        assert "guard degraded" in capsys.readouterr().out
        assert client.get("/v1/models").json() == {
            "object": "list", "data": [
                {"id": "Qwen3-ASR-1.7B", "object": "model", "owned_by": "local-mlx"}
            ]}
        assert client.get("/health").json()["engine"] == "mlx-audio"
        result = upload(client, wav(1), context=" 广州 ", prompt="ignored").json()
        assert result == {"text": "广州", "stopped": "max_tokens", "generation_tokens": 37,
                          "max_tokens": 37, "segments": []}
        assert generate.call_args.kwargs["system_prompt"] == "广州"
        assert generate.call_args.kwargs["max_tokens"] == 37


def test_mlx_bounded_hotwords(monkeypatch, wav):
    model = FakeModel()
    method = Mock(wraps=model.stream_generate)
    monkeypatch.setattr(model, "stream_generate", method)
    monkeypatch.setattr(mlx_backend, "load", lambda repo: model)
    with TestClient(server.app) as client:
        assert upload(client, wav(1), context="岭南", prompt="ignored").is_success
        assert method.call_args.kwargs["system_prompt"] == "岭南"


@pytest.fixture
def cpu(monkeypatch):
    monkeypatch.setenv("ASR_BACKEND", "cpu")
    monkeypatch.delenv("CPU_ASR_MODEL", raising=False)
    model = Mock()
    segment = SimpleNamespace(start=0, end=1, tokens=[1, 2], text="岭南",
                              no_speech_prob=0.01, avg_logprob=-0.2)
    model.transcribe.side_effect = lambda *a, **kw: (iter([segment]), None)
    loader = Mock(return_value=model)
    monkeypatch.setitem(sys.modules, "faster_whisper", SimpleNamespace(WhisperModel=loader))
    return loader, model


@pytest.fixture
def quiet_wav(tmp_path):
    def make(seconds, leading_silence=0):
        samples = np.ones(seconds * 16000, dtype=np.int16)
        samples[:leading_silence * 16000] = 0
        path = tmp_path / "quiet.wav"
        sf.write(path, samples, 16000)
        return str(path)

    return make


def test_cpu_skips_only_digital_silence(cpu, wav, quiet_wav):
    with TestClient(server.app) as client:
        out = upload(client, wav(15), context="岭南").json()
        assert out["text"] == "" and out["segments"] == []
        assert out["generation_tokens"] == 0 and out["stopped"] == "eos"
        cpu[1].transcribe.assert_not_called()
        out = upload(client, quiet_wav(16, leading_silence=15)).json()
        assert out["segments"] == [{"start": 15, "end": 16, "text": "岭南"}]
        cpu[1].transcribe.assert_called_once()


@pytest.mark.parametrize("seconds,no_speech,logprob,kept", [
    (1, 0.974, -0.794, False),
    (1, 0.974, -0.2, True),
    (1, 0.1, -0.794, True),
    (2, 0.974, -0.794, True),
])
def test_cpu_short_noise_tail(cpu, quiet_wav, seconds, no_speech, logprob, kept):
    segment = SimpleNamespace(start=0, end=seconds, tokens=[1], text="you",
                              no_speech_prob=no_speech, avg_logprob=logprob)
    cpu[1].transcribe.side_effect = lambda *a, **kw: (iter([segment]), None)
    with TestClient(server.app) as client:
        result = upload(client, quiet_wav(seconds)).json()
        assert result["text"] == ("you" if kept else "")
        assert bool(result["segments"]) == kept
        assert result["generation_tokens"] == 1 and result["stopped"] == "eos"


@pytest.mark.parametrize("repo,expected", [
    ("small", "faster-whisper-small"),
    ("Systran/faster-whisper-medium", "faster-whisper-medium"),
    ("/private/weights/base.en/", "faster-whisper-base.en"),
    (r"C:\weights\faster-whisper-large-v3", "faster-whisper-large-v3"),
])
def test_cpu_models_reports_loaded_identity(cpu, monkeypatch, repo, expected):
    monkeypatch.setenv("CPU_ASR_MODEL", repo)
    with TestClient(server.app) as client:
        cpu[0].assert_called_once_with(repo, device="cpu", compute_type="int8")
        monkeypatch.setenv("CPU_ASR_MODEL", "tiny")
        assert client.get("/v1/models").json() == {
            "object": "list", "data": [
                {"id": expected, "object": "model", "owned_by": "local-cpu"}
            ]}


def test_cpu_http_errors_and_recovery(cpu, quiet_wav):
    loader, model = cpu
    with TestClient(server.app) as client:
        loader.assert_called_once_with("tiny", device="cpu", compute_type="int8")
        assert client.get("/health").json()["engine"] == "faster-whisper"
        assert client.get("/v1/models").json()["data"][0]["id"] == "faster-whisper-tiny"
        path = quiet_wav(1)
        with pytest.MonkeyPatch.context() as patch:
            patch.setattr(model.transcribe, "side_effect", RuntimeError("decode failed"))
            assert upload(client, path).status_code == 500
        data = upload(client, path, prompt=" 广东 ").json()
        assert data["text"] == "岭南" and data["generation_tokens"] == 2
        assert model.transcribe.call_args.kwargs["initial_prompt"] == "广东"
        assert model.transcribe.call_args.kwargs["max_new_tokens"] == 44
        assert client.get("/health").json()["busy"] == 0


@pytest.mark.parametrize("frames,channels,sr,subtype", [
    (0, 1, 16000, "PCM_16"), (16, 2, 16000, "PCM_16"),
    (16, 1, 8000, "PCM_16"), (16, 1, 16000, "FLOAT"), (None, 1, 16000, "PCM_16")
])
def test_invalid_audio_never_inferred(cpu, frames, channels, sr, subtype):
    buf = io.BytesIO()
    if frames is not None:
        sf.write(buf, np.zeros((frames, channels)), sr, format="WAV", subtype=subtype)
    with TestClient(server.app) as client:
        response = client.post("/v1/audio/transcriptions",
                               files={"file": ("ok.wav", buf.getvalue() or b"bad")})
        assert response.status_code == 400
        cpu[1].transcribe.assert_not_called()


def test_cpu_mandarin_65_tokens_survives_budget(cpu, tmp_path):
    path = tmp_path / "mandarin.wav"
    sf.write(path, np.ones(102240, dtype=np.int16), 16000)
    segment = SimpleNamespace(start=0, end=6.39, tokens=list(range(65)),
                              text="这段普通话不应该消失。")
    model = cpu[1]
    model.transcribe.side_effect = lambda *a, **kw: (iter([segment]), None)
    with TestClient(server.app) as client:
        out = upload(client, str(path)).json()
        assert out["max_tokens"] == 109 and out["stopped"] == "eos"
        assert out["text"] == segment.text and out["generation_tokens"] == 65
    for limit in (64, 65):
        result = cpu_backend.infer(model, str(path), max_tokens=limit,
                                   deadline_s=10, cancel=None, system_prompt=None)
        assert result.stopped == "max_tokens" and result.generation_tokens == 65
        assert result.text == segment.text and result.segments[0]["end"] == 6.39
        assert model.transcribe.call_args.kwargs["max_new_tokens"] == limit


@pytest.mark.parametrize("text,reason", [
    ("你好" * 36, "repetition"),
    ("你好" * 18 + "你们" + "你好" * 17, "repetition"),
    ("谢谢大家，" * 16, "repetition"),
    ("正常开头" + "再见" * 32, "repetition"),
    ("你好，今天我们来练习发音。你好，再见。", "eos"),
    ("谢谢大家，接下来请各位同学依次介绍自己，之后我们按小组讨论。", "eos"),
])
def test_cpu_chinese_loop_below_token_cap(cpu, tmp_path, text, reason):
    path = tmp_path / "loop.wav"
    sf.write(path, np.ones(69440, dtype=np.int16), 16000)
    mid = len(text) // 2
    segments = [SimpleNamespace(start=i * 2.17, end=(i + 1) * 2.17,
                                tokens=[1] * 36, text=part)
                for i, part in enumerate([text[:mid], text[mid:]])]
    cpu[1].transcribe.side_effect = lambda *a, **kw: (iter(segments), None)
    with TestClient(server.app) as client:
        out = upload(client, str(path)).json()
    assert out["max_tokens"] == 85 and out["generation_tokens"] == 72
    assert out["stopped"] == reason and out["text"] == text


@pytest.mark.parametrize("labels", [range(1, 17), "ABCDEFGHIJKLMNOP"])
def test_cpu_distinct_group_labels_survive(cpu, quiet_wav, labels):
    text = "，".join(f"第{i}组" for i in labels)
    segment = SimpleNamespace(start=0, end=15, tokens=[1] * 72, text=text)
    cpu[1].transcribe.side_effect = lambda *a, **kw: (iter([segment]), None)
    result = cpu_backend.infer(cpu[1], quiet_wav(15), max_tokens=212, deadline_s=10,
                               cancel=None, system_prompt=None)
    assert result.stopped == "eos" and result.text == text


def test_cpu_cancellation_after_capped_window_keeps_draft(cpu, quiet_wav):
    cancel = threading.Event()
    def stream():
        cancel.set()
        yield SimpleNamespace(start=0, end=15, tokens=[1] * 216, text="第一窗")

    _, model = cpu
    model.transcribe.side_effect = lambda *a, **kw: (stream(), None)
    result = cpu_backend.infer(model, quiet_wav(30), max_tokens=400, deadline_s=10,
                               cancel=cancel, system_prompt=None)
    assert result.stopped == "cancelled" and result.text == "第一窗"
    assert model.transcribe.call_count == 1


def test_cpu_runaway_cannot_consume_the_next_windows_budget(cpu, quiet_wav):
    segment = SimpleNamespace(start=0, end=1, tokens=[1] * 108, text="片段")
    def stream():
        yield segment
        yield segment
        pytest.fail("read past the per-window token limit")

    _, model = cpu
    model.transcribe.side_effect = lambda *a, **kw: (stream(), None)
    result = cpu_backend.infer(model, quiet_wav(30), max_tokens=324, deadline_s=10,
                               cancel=None, system_prompt=None)
    assert result.stopped == "max_tokens" and result.generation_tokens == 324
    assert result.text == "片段" * 3
    assert [s["start"] for s in result.segments] == [0, 0, 15]
    assert [c.kwargs["max_new_tokens"] for c in model.transcribe.call_args_list] == [216, 108]


def test_cpu_windows_share_budget(cpu, quiet_wav):
    _, model = cpu
    result = cpu_backend.infer(model, quiet_wav(45), max_tokens=4, deadline_s=10,
                               cancel=None, system_prompt="岭南")
    assert result.generation_tokens == 4 and result.stopped == "max_tokens"
    assert [s["start"] for s in result.segments] == [0, 15]
    assert [c.kwargs["max_new_tokens"] for c in model.transcribe.call_args_list] == [4, 2]


@pytest.mark.parametrize("reason", ["deadline", "cancelled"])
def test_cpu_early_stop(cpu, wav, reason):
    ev = threading.Event()
    if reason == "cancelled":
        ev.set()
    result = cpu_backend.infer(cpu[1], wav(1), max_tokens=32, deadline_s=0,
                               cancel=ev, system_prompt=None)
    assert result.stopped == reason and result.generation_tokens == 0
    cpu[1].transcribe.assert_not_called()


def test_cpu_job_chunk_offsets_and_prompt(cpu, quiet_wav, wav_decoder, monkeypatch):
    monkeypatch.setattr(server, "JOB_CHUNK_SECONDS", 1)
    with TestClient(server.app) as client:
        job = upload(client, quiet_wav(2), "/v1/jobs", context=" 广州 ", prompt="ignored").json()
        assert job["status"] == "queued" and job["total_seconds"] is None
        url = "/v1/jobs/" + job["job_id"]
        for _ in range(500):
            state = client.get(url).json()
            if state["status"] in ("done", "failed"):
                break
            time.sleep(0.02)
        assert state["status"] == "done" and state["text"] == "岭南岭南"
        assert [s["start"] for s in state["segments"]] == [0, 1]
        for call in cpu[1].transcribe.call_args_list:
            assert call.kwargs["initial_prompt"] == "广州"
            assert call.kwargs["max_new_tokens"] == 48
        assert client.delete(url).json()["deleted"]
        assert client.get(url).status_code == 404


def test_job_no_ffmpeg(cpu, wav, monkeypatch, tmp_path):
    monkeypatch.setattr(server, "FFMPEG_BIN", str(tmp_path / "missing"))
    with TestClient(server.app) as client:
        assert upload(client, wav(1), "/v1/jobs").status_code == 503


class Inputs(dict):
    def to(self, device, dtype):
        assert device == "cuda" and dtype == "fp16"
        return self


@pytest.fixture
def gpu(monkeypatch):
    monkeypatch.setenv("ASR_BACKEND", "transformers")
    monkeypatch.setenv("TRANSFORMERS_ASR_MODEL", "local-gpu")
    torch = SimpleNamespace(cuda=SimpleNamespace(is_available=lambda: True), float16="fp16")
    monkeypatch.setitem(sys.modules, "torch", torch)
    processor = Mock()
    processor.apply_transcription_request.return_value = Inputs(input_ids=np.zeros((1, 3)))
    processor.decode.return_value = ["热词"]
    model = Mock(device="cuda", dtype="fp16")
    model.to.return_value.eval.return_value = model
    hf = SimpleNamespace(AutoProcessor=Mock(), AutoModelForMultimodalLM=Mock(),
                         StoppingCriteriaList=list)
    hf.AutoProcessor.from_pretrained.return_value = processor
    hf.AutoModelForMultimodalLM.from_pretrained.return_value = model
    monkeypatch.setitem(sys.modules, "transformers", hf)
    return hf, processor, model


def test_transformers_http(gpu, wav):
    hf, processor, model = gpu
    model.generate.return_value = np.zeros((1, 40))
    with TestClient(server.app) as client:
        hf.AutoModelForMultimodalLM.from_pretrained.assert_called_once_with(
            "local-gpu", dtype="fp16")
        assert client.get("/health").json()["engine"] == "transformers"
        result = upload(client, wav(1), context="热词", prompt="ignored").json()
        assert result["stopped"] == "max_tokens" and result["generation_tokens"] == 37
        assert result["segments"] == [{"start": 0, "end": 1, "text": "热词"}]
        assert processor.apply_transcription_request.call_args.kwargs["prompt"] == "热词"
        assert processor.decode.call_args.args[0].shape == (1, 37)
        assert model.generate.call_args.kwargs["max_new_tokens"] == 37


@pytest.mark.parametrize("reason", ["deadline", "cancelled"])
def test_transformers_stopping_criterion(gpu, wav, reason, monkeypatch):
    _, processor, model = gpu
    ev = threading.Event()
    clock = Mock(return_value=0)
    monkeypatch.setattr("backends.base.time.monotonic", clock)

    def generate(stopping_criteria, **kwargs):
        check = stopping_criteria[0]
        assert not check(None, None)
        if reason == "deadline":
            clock.return_value = 11
        else:
            ev.set()
        assert check(None, None)
        return np.zeros((1, 4))

    model.generate.side_effect = generate
    out = transformers_backend.infer((processor, model), wav(1), max_tokens=37,
                                     deadline_s=10, cancel=ev, system_prompt=None)
    assert out.stopped == reason and out.generation_tokens == 1


@pytest.mark.parametrize("setting", ["ASR_SYNC_MAX_SECONDS", "ASR_SYNC_MAX_BYTES"])
def test_sync_limits_redirect_long_audio(cpu, monkeypatch, setting, wav):
    monkeypatch.setattr(server, setting, 1)
    with TestClient(server.app) as client:
        response = upload(client, wav(2))
        assert response.status_code == 413 and "/v1/jobs" in response.json()["error"]
        cpu[1].transcribe.assert_not_called()


def test_gpu_cancel_before_preprocessing(gpu, wav):
    _, processor, model = gpu
    cancel = threading.Event()
    cancel.set()
    result = transformers_backend.infer((processor, model), wav(1), max_tokens=37,
                                        deadline_s=10, cancel=cancel, system_prompt=None)
    assert result.stopped == "cancelled"
    processor.apply_transcription_request.assert_not_called()
    model.generate.assert_not_called()
