"""Shared contract for synchronous provider modules."""
import threading
import time
from dataclasses import dataclass
from typing import Any, Protocol


@dataclass
class Transcript:
    text: str
    segments: list
    generation_tokens: int
    stopped: str
    language: str | None = None


class Backend(Protocol):
    engine: str
    owner: str
    model_id: str
    default_repo: str
    model_env: str

    def load(self, repo: str) -> Any: ...

    def infer(self, model: Any, path: str, /, *, max_tokens: int,
              deadline_s: float | None, cancel: threading.Event | None,
              system_prompt: str | None) -> Transcript: ...


class InvalidAudio(ValueError):
    pass


def pcm_seconds(path: str) -> float:
    """Desktop wire format. MLX retains its existing decoder and format support."""
    import soundfile as sf
    try:
        info = sf.info(path)
    except (ValueError, RuntimeError, OSError) as exc:
        raise InvalidAudio("Unreadable audio") from exc
    if (info.format not in {"WAV", "WAVEX"} or info.subtype != "PCM_16"
            or info.samplerate != 16000 or info.channels != 1 or info.frames <= 0):
        raise InvalidAudio("Expected nonempty 16 kHz mono PCM16 WAV")
    return info.frames / 16000


class StopCheck:
    """Hugging Face stopping criterion, also usable at CPU window boundaries."""
    def __init__(self, deadline_s, cancel):
        self.end = None if deadline_s is None else time.monotonic() + deadline_s
        self.cancel = cancel
        self.reason = None

    def __call__(self, *args, **kwargs):
        if self.cancel is not None and self.cancel.is_set():
            self.reason = "cancelled"
        elif self.end is not None and time.monotonic() >= self.end:
            self.reason = "deadline"
        return self.reason is not None
