"""Apple MLX adapter. All load/decode calls stay on the server's dedicated thread."""
import threading
import time

from .base import Transcript

engine = "mlx-audio"
owner = "local-mlx"
model_id = "Qwen3-ASR-1.7B"
default_repo = "mlx-community/Qwen3-ASR-1.7B-8bit"
model_env = "MLX_ASR_MODEL"


def load(repo: str):
    try:
        from mlx_audio.stt.utils import load_model
    except (ImportError, OSError) as exc:
        raise RuntimeError("mlx requires Apple Silicon and mlx-audio[stt]") from exc
    return load_model(repo)


# mlx-audio internals used by the bounded path (checked once after load)
_REQUIRED_ATTRS = ("stream_generate", "_tokenizer", "extract_language", "sample_rate")


def _check_guard_features(m) -> list:
    missing = [a for a in _REQUIRED_ATTRS if not hasattr(m, a)]
    try:
        from mlx_audio.lm.sample_utils import make_sampler  # noqa: F401
        from mlx_audio.stt.models.qwen3_asr.qwen3_asr import split_audio_into_chunks  # noqa: F401
        from mlx_audio.stt.utils import load_audio  # noqa: F401
    except Exception as e:  # noqa: BLE001
        missing.append(f"import:{type(e).__name__}")
    return missing


def _transcribe_bounded(m, audio, *, max_tokens: int, deadline_s: float | None = None,
                        cancel: threading.Event | None = None,
                        system_prompt: str | None = None,
                        clock=time.monotonic) -> Transcript:
    """Single-input path of mlx-audio 0.5.1 Qwen3ASRModel._generate_one
    (temperature 0, no repetition penalty, 1200 s chunks, batch_size 1), but
    iterating stream_generate here so a deadline / cancel stops the decode at
    the next token. stopped in {eos, max_tokens, deadline, cancelled}."""
    import mlx.core as mx
    import numpy as np
    from mlx_audio.lm.sample_utils import make_sampler
    from mlx_audio.stt.models.qwen3_asr.qwen3_asr import split_audio_into_chunks
    from mlx_audio.stt.utils import load_audio

    started = clock()
    if isinstance(audio, str):
        audio = load_audio(audio)
    audio_np = np.array(audio) if isinstance(audio, mx.array) else audio
    chunks = split_audio_into_chunks(audio_np, sr=m.sample_rate,
                                     chunk_duration=1200.0, min_chunk_duration=1.0)
    sampler = make_sampler(0.0, 1.0, 0.0, min_tokens_to_keep=1, top_k=0)
    language = None
    texts, segments = [], []
    remaining = max_tokens
    total = 0
    stopped = "eos"
    for chunk_audio, offset_sec in chunks:
        if remaining <= 0:
            stopped = "max_tokens"
            break
        tokens = []
        hit = None
        gen = m.stream_generate(chunk_audio, max_tokens=remaining,
                                sampler=sampler, system_prompt=system_prompt)
        try:
            for token, _ in gen:
                tokens.append(int(token))
                if cancel is not None and cancel.is_set():
                    hit = "cancelled"
                    break
                if deadline_s is not None and clock() - started > deadline_s:
                    hit = "deadline"
                    break
        finally:
            close = getattr(gen, "close", None)
            if callable(close):
                close()
        if hit is None and len(tokens) >= remaining:
            hit = "max_tokens"
        text = m._tokenizer.decode(tokens, skip_special_tokens=True)
        if language is None:
            language, text = m.extract_language(text)
        texts.append(text)
        total += len(tokens)
        remaining -= len(tokens)
        segments.append({"text": text, "language": language, "start": offset_sec,
                         "end": offset_sec + len(chunk_audio) / m.sample_rate})
        mx.clear_cache()
        if hit is not None:
            stopped = hit
            break
    return Transcript(" ".join(texts), segments, total, stopped, language)


infer = _transcribe_bounded


def infer_degraded(m, audio_path, *, max_tokens, system_prompt, **kwargs):
    from mlx_audio.stt.generate import generate_transcription
    kw = {"system_prompt": system_prompt} if system_prompt else {}
    r = generate_transcription(model=m, audio=audio_path, max_tokens=max_tokens, **kw)
    segs = [s if isinstance(s, dict) else getattr(s, "__dict__", {})
            for s in (getattr(r, "segments", None) or [])]
    n = int(getattr(r, "generation_tokens", 0) or 0)
    return Transcript(r.text, segs, n, "max_tokens" if n >= max_tokens else "eos")
