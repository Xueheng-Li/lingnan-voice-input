"""Qwen3-ASR 0.6B INT8 on CPU, with per-request sherpa-onnx streams."""
import re
from pathlib import Path

from .base import StopCheck, Transcript
from .cpu_backend import _repetition

engine = "sherpa-onnx"
owner = "local-cpu"
model_id = "Qwen3-ASR-0.6B-int8"
model_env = "SHERPA_ASR_MODEL"
archive = "sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25"
default_repo = str(Path.home() / ".cache" / "lingnan" / archive)


def load(repo: str):
    try:
        import sherpa_onnx
        factory = sherpa_onnx.OfflineRecognizer.from_qwen3_asr
    except (ImportError, OSError, AttributeError) as exc:
        raise RuntimeError(
            "Install sherpa-onnx>=2.0.4 for Qwen3-ASR or use ASR_BACKEND=cpu "
            "with faster-whisper"
        ) from exc
    root = Path(repo).expanduser()
    files = ("conv_frontend.onnx", "encoder.int8.onnx", "decoder.int8.onnx",
             "tokenizer/vocab.json", "tokenizer/merges.txt", "tokenizer/tokenizer_config.json")
    for name in files:
        if not (root / name).is_file():
            raise RuntimeError(f"Missing {name}. Set {model_env} to the extracted {archive} directory.")
    return factory(conv_frontend=str(root / files[0]), encoder=str(root / files[1]),
                   decoder=str(root / files[2]), tokenizer=str(root / "tokenizer"),
                   provider="cpu", num_threads=4, max_total_len=512)


def _hotwords(prompt):
    # Limit even byte-fallback tokens. Leave space for 15 s of audio, chat
    # scaffolding and decoding. Never truncate a name in the middle.
    terms = []
    size = 0
    for term in re.split(r"[,，\r\n]+", prompt or ""):
        term = term.strip()
        if not term:
            continue
        size += len(term.encode()) + 1
        if size > 128:
            break
        terms.append(term)
    return ",".join(terms)


def infer(model, path, *, max_tokens, deadline_s, cancel, system_prompt):
    import soundfile as sf
    stop = StopCheck(deadline_s, cancel)
    hotwords = _hotwords(system_prompt)
    segments = []
    total = 0
    reason = "eos"
    with sf.SoundFile(path) as audio:
        while audio.tell() < audio.frames and not stop():
            start = audio.tell() / audio.samplerate
            samples = audio.read(16000 * 15, dtype="float32")
            if not samples.any():
                continue
            limit = min(128, max_tokens - total)
            if limit <= 0:
                reason = "max_tokens"
                break
            stream = model.create_stream()
            if hotwords:
                stream.set_option("hotwords", hotwords)
            stream.set_option("max_new_tokens", str(limit))
            stream.accept_waveform(16000, samples)
            model.decode_stream(stream)
            result = stream.result
            total += len(result.tokens)
            end = audio.tell() / audio.samplerate
            if result.text:
                segments.append({"start": start, "end": end, "text": result.text})
            if stop():
                break
            # sherpa strips the generated language prefix from result.tokens.
            if len(result.tokens) + 4 >= limit:
                reason = "max_tokens"
                break
            if _repetition(result.text, end - start):
                reason = "repetition"
                break
    return Transcript("".join(s["text"] for s in segments), segments, total, stop.reason or reason)
