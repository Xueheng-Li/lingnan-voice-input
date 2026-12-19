"""Contract check against the installed mlx-audio (RUN_SLOW=1; loads the real model).

_transcribe_bounded re-implements the single-input path of
Qwen3ASRModel._generate_one. On normal audio it must give the same text as
generate_transcription with the same max_tokens; run this after upgrading
mlx-audio. Uses the bridge's synthetic `say` fixtures (no private audio).
"""
import os

import pytest

import server

FIXTURES = os.environ.get("ASR_TEST_FIXTURES", "")
CLIPS = ["wake_inline.wav", "long_task.wav", "wake_tail.wav"]


@pytest.mark.slow
def test_bounded_matches_generate_transcription():
    for name in CLIPS:
        assert os.path.isfile(os.path.join(FIXTURES, name)), f"fixture missing: {name}"
    from mlx_audio.stt.generate import generate_transcription

    m = server._on_mlx  # noqa: F841  (import check)
    from concurrent.futures import ThreadPoolExecutor

    ex = ThreadPoolExecutor(max_workers=1)
    model = ex.submit(server._load_model, server.MODEL_REPO).result()
    assert server._check_guard_features(model) == []
    for name in CLIPS:
        path = os.path.join(FIXTURES, name)
        mt = server.max_tokens_for(server.audio_seconds(path))
        new = ex.submit(server._transcribe_bounded, model, path, max_tokens=mt).result()
        old = ex.submit(generate_transcription, model=model, audio=path, max_tokens=mt).result()
        assert new.text == old.text, name
        assert new.generation_tokens == old.generation_tokens, name
        assert new.stopped == "eos", name
    ex.shutdown()
