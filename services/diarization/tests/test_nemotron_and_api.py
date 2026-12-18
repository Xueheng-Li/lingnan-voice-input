"""Unit and HTTP contract tests for Nemotron 3 gray rollout, solo-segment
CAM++ complete-linkage merge, and Hybrid/CAM++ fallback switches.

Run from services/diarization/:
    pytest tests/ -v
"""

from __future__ import annotations

import asyncio
import io
import json
import sys
import time
import wave
from pathlib import Path

import numpy as np
import pytest

HERE = Path(__file__).resolve().parent.parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import db as db_mod  # noqa: E402
import diarize_engine as de  # noqa: E402
import merge  # noqa: E402
import server as srv  # noqa: E402
import worker as wk  # noqa: E402


# ---------------------------------------------------------------------------
# 1. Solo-segment overlap subtraction
# ---------------------------------------------------------------------------

def test_subtract_overlaps_keeps_only_solo_intervals():
    target = [
        {"start": 0.0, "end": 10.0, "speaker": "s0"},
        {"start": 12.0, "end": 15.0, "speaker": "s0"},
    ]
    others = [
        {"start": 3.0, "end": 5.0, "speaker": "s1"},
        {"start": 8.5, "end": 13.0, "speaker": "s2"},
    ]
    # [0, 3] (3.0s) kept, [5, 8.5] (3.5s) kept, [13, 15] (2.0s) kept
    solo = merge.subtract_overlaps(target, others, min_solo_s=1.0)
    assert solo == [(0.0, 3.0), (5.0, 8.5), (13.0, 15.0)]


def test_subtract_overlaps_filters_short_fragments():
    target = [{"start": 0.0, "end": 5.0, "speaker": "s0"}]
    others = [
        {"start": 0.5, "end": 4.2, "speaker": "s1"},  # leaves [0, 0.5] (0.5s) and [4.2, 5.0] (0.8s)
    ]
    assert merge.subtract_overlaps(target, others, min_solo_s=1.0) == []
    assert len(merge.subtract_overlaps(target, others, min_solo_s=0.4)) == 2


# ---------------------------------------------------------------------------
# 2. Complete-linkage merge (anti-chaining guarantee from task 2468)
# ---------------------------------------------------------------------------

def _unit(v: list[float]) -> np.ndarray:
    a = np.asarray(v, dtype=np.float32)
    return a / np.linalg.norm(a)


def test_complete_linkage_merges_same_speaker_slots():
    # s0 and s3 are the same speaker (cos ~0.88 >= 0.70); s1 is distinct (cos ~0.0)
    v_a = _unit([1.0, 0.0, 0.0])
    v_a_drift = _unit([0.88, 0.475, 0.0])  # dot with v_a = 0.88
    v_b = _unit([0.0, 0.0, 1.0])
    segs = [
        {"start": 0.0, "end": 20.0, "speaker": "speaker_0"},
        {"start": 20.0, "end": 35.0, "speaker": "speaker_1"},
        {"start": 35.0, "end": 45.0, "speaker": "speaker_3"},
    ]
    centroids = {"speaker_0": v_a, "speaker_1": v_b, "speaker_3": v_a_drift}
    durs = {"speaker_0": 20.0, "speaker_1": 15.0, "speaker_3": 10.0}

    out, merges = merge.complete_linkage_merge(segs, centroids, durs, cos_thr=0.70)
    assert len(merges) == 1
    assert merges[0]["kept"] == "speaker_0" and merges[0]["merged"] == "speaker_3"
    assert [s["speaker"] for s in out] == ["speaker_0", "speaker_1", "speaker_0"]


def test_complete_linkage_blocks_single_linkage_bridge_chaining():
    """Regression test for task 2468 D/E collapse:
    A-B cos = 0.76, B-C cos = 0.75, A-C cos = 0.20.
    Single-linkage would chain A-B-C into 1 speaker; complete-linkage MUST
    keep C separate because min(cos(A, C), cos(B, C)) = 0.20 < 0.70.
    """
    # Construct unit vectors with exact inner products:
    # A = (1, 0, 0)
    # B = (0.76, sqrt(1 - 0.76^2), 0) = (0.76, 0.649923, 0)
    # C = (0.20, y, z) with B.C = 0.75 -> 0.76*0.20 + 0.649923*y = 0.75 -> y = 0.92011 -> z = sqrt(1 - 0.04 - y^2)
    b_y = float(np.sqrt(1.0 - 0.76 ** 2))
    c_y = (0.75 - 0.76 * 0.20) / b_y
    c_z = float(np.sqrt(max(0.0, 1.0 - 0.20 ** 2 - c_y ** 2)))
    v_a = _unit([1.0, 0.0, 0.0])
    v_b = _unit([0.76, b_y, 0.0])
    v_c = _unit([0.20, c_y, c_z])
    assert float(v_a @ v_b) > 0.75
    assert float(v_b @ v_c) > 0.74
    assert float(v_a @ v_c) < 0.25

    segs = [
        {"start": 0.0, "end": 10.0, "speaker": "A"},
        {"start": 10.0, "end": 18.0, "speaker": "B"},
        {"start": 18.0, "end": 25.0, "speaker": "C"},
    ]
    centroids = {"A": v_a, "B": v_b, "C": v_c}
    durs = {"A": 10.0, "B": 8.0, "C": 7.0}

    out, merges = merge.complete_linkage_merge(segs, centroids, durs, cos_thr=0.70)
    assert len(merges) == 1
    assert len({s["speaker"] for s in out}) == 2
    assert out[0]["speaker"] == out[1]["speaker"] != out[2]["speaker"]


def test_complete_linkage_drops_ghost_slots_and_preserves_unembedded_real_slots():
    v_a = _unit([1.0, 0.0])
    segs = [
        {"start": 0.0, "end": 10.0, "speaker": "s0"},
        {"start": 10.0, "end": 10.4, "speaker": "ghost"},  # < 1.0s and no centroid -> drop
        {"start": 11.0, "end": 13.0, "speaker": "overlap_only"},  # >= 1.0s without centroid -> keep, do not merge
    ]
    centroids = {"s0": v_a}
    durs = {"s0": 10.0, "ghost": 0.4, "overlap_only": 2.0}
    out, merges = merge.complete_linkage_merge(segs, centroids, durs, cos_thr=0.70, ghost_min_s=1.0)
    assert merges == []
    assert [s["speaker"] for s in out] == ["s0", "overlap_only"]


def test_short_clip_not_wiped_by_ghost_filter():
    # P1-2 regression: on a 0.8s clip where no speaker has >=1.0s solo speech,
    # centroids is empty; ghost filter must NOT wipe out every speaker.
    segs = [{"start": 0.0, "end": 0.8, "speaker": "s0"}]
    out, merges = merge.complete_linkage_merge(segs, {}, {"s0": 0.8}, cos_thr=0.70, ghost_min_s=1.0)
    assert merges == []
    assert len(out) == 1 and out[0]["speaker"] == "s0"


def test_ieee754_exact_one_second_solo_kept():
    # P2-3 regression: 3.3 - 2.3 = 0.9999999999999996 in IEEE-754 float.
    target = [{"start": 2.3, "end": 3.3, "speaker": "s0"}]
    solo = merge.subtract_overlaps(target, [], min_solo_s=1.0)
    assert solo == [(2.3, 3.3)]


def test_normalize_drops_zero_length_after_rounding():
    # P2-2 regression: 1.0001..1.0004 both round to 1.000 -> must be filtered.
    tl = de._normalize_timeline([
        {"start": 1.0001, "end": 1.0004, "speaker": "x"},
        {"start": 2.0, "end": 3.5, "speaker": "y"},
    ])
    assert tl == [{"start": 2.0, "end": 3.5, "speaker": "spk_0"}]


def test_lazy_recovery_clears_degraded_health(monkeypatch, tmp_path):
    # P1-1 regression: after startup failure, a successful lazy run of the
    # default engine must clear _load_error and mark _default_ready=True.
    wav = tmp_path / "clip.wav"
    _write_wav(wav, 2.0)
    monkeypatch.setenv("DIARIZATION_ENGINE", "nemotron")
    monkeypatch.setattr(de, "_default_ready", False)
    monkeypatch.setattr(de, "_load_error", "transient startup error")
    monkeypatch.setattr(
        de,
        "_diarize_nemotron",
        lambda _p: {
            "timeline": [{"start": 0.0, "end": 2.0, "speaker": "spk_0"}],
            "engine": "nemotron3-campp-merge",
            "model": de.NEMOTRON_MODEL_ID,
            "diarize_s": 0.05,
            "mlx_peak_mb": 10.0,
            "merge_stats": None,
        },
    )
    assert de.health_info()["status"] == "degraded"
    de.diarize_detailed(str(wav))
    h = de.health_info()
    assert h["status"] == "ok" and h["model_loaded"] is True
    assert de.load_error() is None


# ---------------------------------------------------------------------------
# 3. Hybrid helpers & engine configuration
# ---------------------------------------------------------------------------

def test_parse_moss_and_plan_blocks():
    raw = "[0.50][S01]你好[2.20][2.50][S02]   [3.00][3.10][S02]回答[6.00]"
    turns = merge.parse_moss_output(raw, 10.0)
    assert turns == [
        {"start": 0.5, "end": 2.2, "speaker": "S01"},
        {"start": 3.1, "end": 6.0, "speaker": "S02"},
    ]
    vad = [(t, t + 8.0) for t in range(0, 700, 10)]
    blocks = merge.plan_moss_blocks(700.0, vad, block_s=300.0, min_block_s=60.0)
    assert len(blocks) == 3
    assert blocks[0]["start"] == 0.0 and blocks[-1]["end"] == 700.0


def test_engine_config_and_parsing(monkeypatch):
    assert de.parse_engine("nemotron") == "nemotron"
    assert de.parse_engine("Nemotron3") == "nemotron"
    assert de.parse_engine("hybrid") == "hybrid"
    assert de.parse_engine("moss") == "hybrid"
    assert de.parse_engine("campp") == "campp"
    assert de.parse_engine("") is None
    assert de.parse_engine(None) is None
    with pytest.raises(ValueError):
        de.parse_engine("unknown_engine")

    monkeypatch.setenv("DIARIZATION_ENGINE", "hybrid")
    assert de.configured_default_engine() == "hybrid"
    monkeypatch.setenv("DIARIZATION_MERGE_COS_THR", "0.75")
    assert de.configured_merge_cos_thr() == pytest.approx(0.75)
    monkeypatch.setenv("DIARIZATION_MERGE_COS_THR", "0.10")
    assert de.configured_merge_cos_thr() == pytest.approx(0.50)  # clamped


def test_num_speakers_over_8_auto_routes_to_campp(monkeypatch, tmp_path):
    wav = tmp_path / "clip.wav"
    _write_wav(wav, 6.0)
    called = []

    def fake_campp(path, dur, n):
        called.append(("campp", n))
        return {
            "timeline": [{"start": 0.0, "end": 6.0, "speaker": "spk_0"}],
            "engine": "campp-cluster",
            "model": "3dspeaker-campp-onnx",
            "diarize_s": 0.1,
            "mlx_peak_mb": None,
            "merge_stats": None,
        }

    monkeypatch.setattr(de, "_diarize_campp", fake_campp)
    res = de.diarize_detailed(str(wav), num_speakers=10, engine="nemotron")
    assert called == [("campp", 10)]
    assert res["requested_engine"] == "nemotron"
    assert res["used_engine"] == "campp"
    assert res["fallback_reason"] == "num_speakers_exceeds_8"


def test_nemotron_runtime_error_auto_falls_back_to_hybrid(monkeypatch, tmp_path):
    wav = tmp_path / "clip.wav"
    _write_wav(wav, 3.0)
    monkeypatch.setenv("DIARIZATION_AUTO_FALLBACK", "1")
    monkeypatch.setenv("DIARIZATION_FALLBACK_ENGINE", "hybrid")

    def boom(_path):
        raise RuntimeError("simulated mlx failure")

    def fake_hybrid(_path, _dur):
        return {
            "timeline": [{"start": 0.0, "end": 3.0, "speaker": "spk_0"}],
            "engine": "hybrid-moss-campp",
            "model": "OpenMOSS/MOSS-Transcribe-Diarize+CAM++",
            "diarize_s": 0.2,
            "mlx_peak_mb": 100.0,
            "merge_stats": {"method": "hybrid_moss_campp_stitch"},
        }

    monkeypatch.setattr(de, "_diarize_nemotron", boom)
    monkeypatch.setattr(de, "_diarize_hybrid", fake_hybrid)

    res = de.diarize_detailed(str(wav), engine="nemotron")
    assert res["requested_engine"] == "nemotron"
    assert res["used_engine"] == "hybrid"
    assert res["fallback_reason"] == "nemotron_error:RuntimeError"
    assert res["timeline"][0]["speaker"] == "spk_0"


# ---------------------------------------------------------------------------
# 4. FastAPI HTTP contract tests (mocked engine, isolated DB)
# ---------------------------------------------------------------------------

def _write_wav(path: Path, seconds: float = 2.0, sr: int = 16000) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sr)
        wf.writeframes(bytes(int(sr * seconds) * 2))
    data = buf.getvalue()
    path.write_bytes(data)
    return data


def test_http_endpoints_gray_switch_and_fallback(monkeypatch, tmp_path):
    from fastapi.testclient import TestClient

    monkeypatch.setattr(db_mod, "DB_PATH", tmp_path / "test_jobs.db")
    monkeypatch.setattr(wk, "JOBS_DIR", tmp_path / "jobs")
    monkeypatch.setattr(srv, "JOBS_DIR", tmp_path / "jobs")
    monkeypatch.setenv("DIARIZATION_ENGINE", "nemotron")
    monkeypatch.setenv("DIARIZATION_MERGE_COS_THR", "0.70")

    monkeypatch.setattr(de, "load_pipeline", lambda: True)
    monkeypatch.setattr(de, "is_loaded", lambda: True)
    monkeypatch.setattr(de, "load_error", lambda: None)

    seen_engines: list[str | None] = []

    def fake_detailed(wav_path, num_speakers=None, engine=None):
        eff = de.parse_engine(engine) or de.configured_default_engine()
        seen_engines.append(eff)
        return {
            "timeline": [
                {"start": 0.0, "end": 1.0, "speaker": "spk_0"},
                {"start": 1.0, "end": 2.0, "speaker": "spk_1"},
            ],
            "engine": de._ENGINE_DISPLAY[eff][0],
            "model": de._ENGINE_DISPLAY[eff][1],
            "requested_engine": eff,
            "used_engine": eff,
            "fallback_reason": None,
            "diarize_s": 0.05,
            "mlx_peak_mb": 12.3 if eff != "campp" else None,
            "merge_stats": {"method": "solo_campp_complete_linkage", "cos_thr": 0.70, "merge_s": 0.01},
        }

    monkeypatch.setattr(de, "diarize_detailed", fake_detailed)

    wav_bytes = _write_wav(tmp_path / "sample.wav", seconds=2.0)

    with TestClient(srv.app) as client:
        # 1. /health reports gray-enabled Nemotron 3 + fallback metadata
        h = client.get("/health")
        assert h.status_code == 200
        hd = h.json()
        assert hd["status"] == "ok"
        assert hd["default_engine"] == "nemotron"
        assert hd["fallback_engine"] == "hybrid"
        assert hd["gray_enabled"] is True
        assert hd["merge_method"] == "solo_campp_complete_linkage"
        assert hd["merge_cos_thr"] == pytest.approx(0.70)
        assert hd["model_loaded"] is True

        # 2. /v1/models lists all 3 engines
        m = client.get("/v1/models")
        assert m.status_code == 200
        ids = [x["id"] for x in m.json()["data"]]
        assert ids == ["nemotron-3-diarization", "hybrid-moss-campplus", "campplus-diarization"]

        # 3. Invalid engine -> 400 bad_request
        bad = client.post(
            "/v1/audio/diarize",
            files={"file": ("a.wav", wav_bytes, "audio/wav")},
            data={"engine": "bogus"},
        )
        assert bad.status_code == 400
        assert bad.json()["error"]["code"] == "bad_request"

        # 4. Default request uses nemotron and aligns segments
        segs_json = json.dumps([
            {"index": 0, "start": 0.0, "end": 0.9},
            {"index": 1, "start": 1.1, "end": 2.0},
        ])
        r1 = client.post(
            "/v1/audio/diarize",
            files={"file": ("a.wav", wav_bytes, "audio/wav")},
            data={"segments": segs_json},
        )
        assert r1.status_code == 202
        jid1 = r1.json()["job_id"]
        res1 = _poll_until_done(client, jid1)
        assert res1["status"] == "completed"
        assert res1["result"]["used_engine"] == "nemotron"
        assert res1["result"]["speaker_count"] == 2
        assert res1["result"]["segment_speakers"] == [
            {"index": 0, "speaker": "spk_0"},
            {"index": 1, "speaker": "spk_1"},
        ]

        # 5. Per-request rollback switch to hybrid
        r2 = client.post(
            "/v1/audio/diarize",
            files={"file": ("a.wav", wav_bytes, "audio/wav")},
            data={"engine": "hybrid"},
        )
        assert r2.status_code == 202
        res2 = _poll_until_done(client, r2.json()["job_id"])
        assert res2["status"] == "completed"
        assert res2["result"]["used_engine"] == "hybrid"
        assert res2["result"]["engine"] == "hybrid-moss-campp"

        # 6. Empty audio -> failed empty_audio
        r3 = client.post(
            "/v1/audio/diarize",
            files={"file": ("empty.wav", b"", "audio/wav")},
        )
        assert r3.status_code == 202
        res3 = _poll_until_done(client, r3.json()["job_id"])
        assert res3["status"] == "failed"
        assert res3["error"]["code"] == "empty_audio"

        # 7. Unknown job -> 404
        assert client.get("/v1/audio/diarize/does-not-exist").status_code == 404

    assert seen_engines == ["nemotron", "hybrid"]


def _poll_until_done(client, job_id: str, timeout_s: float = 5.0) -> dict:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        r = client.get(f"/v1/audio/diarize/{job_id}")
        assert r.status_code == 200
        body = r.json()
        if body["status"] in ("completed", "failed"):
            return body
        time.sleep(0.05)
    raise TimeoutError(f"Job {job_id} did not finish within {timeout_s}s")
