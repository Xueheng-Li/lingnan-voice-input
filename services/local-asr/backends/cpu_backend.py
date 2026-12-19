"""Bounded faster-whisper CPU fallback, no torch dependency."""
import unicodedata

from .base import StopCheck, Transcript

engine = "faster-whisper"
owner = "local-cpu"
default_repo = "tiny"
model_env = "CPU_ASR_MODEL"


def model_id_for(repo: str) -> str:
    """Expose the loaded model name without publishing its local parent path."""
    name = repo.replace("\\", "/").rstrip("/").rsplit("/", 1)[-1]
    if name in ("", ".", ".."):
        return engine
    return name if name.startswith(f"{engine}-") else f"{engine}-{name}"


model_id = model_id_for(default_repo)


def load(repo: str):
    try:
        from faster_whisper import WhisperModel
    except (ImportError, OSError) as exc:
        raise RuntimeError(
            "Install faster-whisper>=1.2.1 with CTranslate2 for CPU inference "
            "or configure a remote ASR in the client"
        ) from exc
    return WhisperModel(repo, device="cpu", compute_type="int8")


def _repetition(text: str, seconds: float) -> bool:
    """Detect short loops even when Whisper emits EOS below its token limit."""
    # Keep meaningful differences such as group numbers and letter labels.
    chars = "".join(c for c in text if not c.isspace() and not unicodedata.category(c).startswith("P"))
    han = sum("\u3400" <= c <= "\u9fff" for c in chars)
    if han < 16 or (han < 32 and han < 12 * seconds):
        return False
    n = len(chars)
    for period in range(1, min(12, n // 6) + 1):
        # One changed character breaks two comparisons a period apart.
        # Keep the run lengths allowing zero, one and two mismatches.
        exact = one = two = period
        for i in range(period, n):
            if chars[i] == chars[i - period]:
                exact, one, two = exact + 1, one + 1, two + 1
            else:
                exact, one, two = period, exact + 1, one + 1
            run = two if han >= 32 else exact
            if run >= 6 * period and run * 5 >= n * 4:
                return True
    return False


def infer(model, path, *, max_tokens, deadline_s, cancel, system_prompt):
    import soundfile as sf
    stop = StopCheck(deadline_s, cancel)
    segments = []
    total = 0
    capped = False
    repeated = False
    # One Whisper decode per window. Leave space for the 223-token initial
    # prompt and control tokens in the 448-token decoder context.
    with sf.SoundFile(path) as audio:
        while audio.tell() < audio.frames and total < max_tokens and not stop():
            offset = audio.tell() / audio.samplerate
            samples = audio.read(16000 * 15, dtype="float32")
            # Only exact digital silence. Preserve quiet speech and offsets.
            if not samples.any():
                continue
            limit = min(216, max_tokens - total)
            stream, _ = model.transcribe(
                samples, initial_prompt=system_prompt, max_new_tokens=limit,
                temperature=0.0, beam_size=1, without_timestamps=True,
                condition_on_previous_text=False,
            )
            first = len(segments)
            window_tokens = 0
            for segment in stream:
                n = len(segment.tokens)
                # A final Whisper segment may include extra control tokens.
                # Count the actual decode and retain its text as a draft even
                # when it crosses the budget. Never start another window then.
                total += n
                window_tokens += n
                capped |= window_tokens >= limit
                # Short VAD tails can decode to a stray word despite near-certain
                # no-speech. Keep confident short words and charge tokens even
                # when suppressing a low-confidence tail.
                noise_tail = (len(samples) <= audio.samplerate
                              and segment.no_speech_prob >= 0.95
                              and segment.avg_logprob <= -0.5)
                if not noise_tail:
                    segments.append({"start": offset + segment.start, "end": offset + segment.end,
                                     "text": segment.text})
                if stop() or window_tokens >= limit:
                    break
            window = "".join(s["text"] for s in segments[first:])
            repeated |= _repetition(window, len(samples) / audio.samplerate)
            stop()
    reason = "repetition" if repeated else "eos"
    if capped or total >= max_tokens:
        reason = "max_tokens"
    reason = stop.reason or reason
    return Transcript("".join(s["text"] for s in segments), segments, total, reason)
