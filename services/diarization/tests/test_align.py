"""Unit tests for align.py (pure alignment + merge_adjacent).

Run from services/diarization/:
    pytest tests/test_align.py
"""

import sys
from pathlib import Path

SERVICE_ROOT = Path(__file__).resolve().parent.parent
if str(SERVICE_ROOT) not in sys.path:
    sys.path.insert(0, str(SERVICE_ROOT))

from align import align_speakers, merge_adjacent, UNKNOWN_SPEAKER


# --- align_speakers ---------------------------------------------------------

def test_basic_one_to_one():
    timeline = [
        {"start": 0.0, "end": 5.0, "speaker": "spk_0"},
        {"start": 5.0, "end": 10.0, "speaker": "spk_1"},
    ]
    segments = [
        {"index": 0, "start": 0.0, "end": 4.5},
        {"index": 1, "start": 5.5, "end": 9.5},
    ]
    out = align_speakers(segments, timeline)
    assert out == [
        {"index": 0, "speaker": "spk_0"},
        {"index": 1, "speaker": "spk_1"},
    ]


def test_segment_spans_two_turns_picks_max_total_overlap():
    # Segment 2..9 overlaps spk_0 for 3s (2..5) and spk_1 for 4s (5..9) -> spk_1
    timeline = [
        {"start": 0.0, "end": 5.0, "speaker": "spk_0"},
        {"start": 5.0, "end": 12.0, "speaker": "spk_1"},
    ]
    segments = [{"index": 7, "start": 2.0, "end": 9.0}]
    out = align_speakers(segments, timeline)
    assert out == [{"index": 7, "speaker": "spk_1"}]


def test_max_total_overlap_across_non_contiguous_turns():
    # spk_0 appears twice; its TOTAL overlap should win over a single spk_1 turn.
    timeline = [
        {"start": 0.0, "end": 3.0, "speaker": "spk_0"},
        {"start": 3.0, "end": 5.0, "speaker": "spk_1"},
        {"start": 5.0, "end": 8.0, "speaker": "spk_0"},
    ]
    # Segment 0..8: spk_0 total = 3 + 3 = 6, spk_1 = 2 -> spk_0
    out = align_speakers([{"index": 0, "start": 0.0, "end": 8.0}], timeline)
    assert out == [{"index": 0, "speaker": "spk_0"}]


def test_tie_break_lowest_speaker_id():
    # Exact 50/50 split between spk_1 and spk_0 -> deterministic spk_0.
    timeline = [
        {"start": 0.0, "end": 5.0, "speaker": "spk_1"},
        {"start": 5.0, "end": 10.0, "speaker": "spk_0"},
    ]
    out = align_speakers([{"index": 0, "start": 0.0, "end": 10.0}], timeline)
    assert out == [{"index": 0, "speaker": "spk_0"}]


def test_tie_break_summed_from_pieces_uses_epsilon():
    # spk_1's total is summed as 0.1 + 0.2, spk_0's as a single 0.3 turn. In IEEE
    # float, 0.1 + 0.2 != 0.3 (off by ~5.5e-17), so an exact `==` tie-break would
    # MISS this tie and pick spk_1 by rounding. The epsilon tie-break must still
    # recognize the 50/50 tie and pick the lowest id (spk_0).
    assert (0.1 + 0.2) != 0.3  # documents why the epsilon is needed
    timeline = [
        {"start": 0.0, "end": 0.1, "speaker": "spk_1"},
        {"start": 0.1, "end": 0.3, "speaker": "spk_1"},  # spk_1 = 0.1 + 0.2
        {"start": 0.3, "end": 0.6, "speaker": "spk_0"},  # spk_0 = 0.3 (one piece)
    ]
    out = align_speakers([{"index": 0, "start": 0.0, "end": 0.6}], timeline)
    assert out == [{"index": 0, "speaker": "spk_0"}], out


def test_tie_break_numeric_not_lexical():
    # spk_2 vs spk_10 tie -> spk_2 (numeric), not spk_10 (lexical "10" < "2").
    timeline = [
        {"start": 0.0, "end": 5.0, "speaker": "spk_10"},
        {"start": 5.0, "end": 10.0, "speaker": "spk_2"},
    ]
    out = align_speakers([{"index": 0, "start": 0.0, "end": 10.0}], timeline)
    assert out == [{"index": 0, "speaker": "spk_2"}]


def test_no_overlap_is_unknown():
    timeline = [{"start": 0.0, "end": 5.0, "speaker": "spk_0"}]
    # Segment lies entirely in a non-speech gap after the timeline.
    out = align_speakers([{"index": 3, "start": 10.0, "end": 12.0}], timeline)
    assert out == [{"index": 3, "speaker": UNKNOWN_SPEAKER}]


def test_zero_duration_segment_is_unknown():
    timeline = [{"start": 0.0, "end": 5.0, "speaker": "spk_0"}]
    out = align_speakers([{"index": 0, "start": 3.0, "end": 3.0}], timeline)
    assert out == [{"index": 0, "speaker": UNKNOWN_SPEAKER}]


def test_empty_timeline_all_unknown():
    segments = [{"index": 0, "start": 0.0, "end": 5.0}]
    assert align_speakers(segments, []) == [{"index": 0, "speaker": UNKNOWN_SPEAKER}]


def test_empty_segments():
    timeline = [{"start": 0.0, "end": 5.0, "speaker": "spk_0"}]
    assert align_speakers([], timeline) == []


def test_preserves_segment_order_and_index():
    timeline = [{"start": 0.0, "end": 100.0, "speaker": "spk_0"}]
    segments = [
        {"index": 5, "start": 0.0, "end": 1.0},
        {"index": 2, "start": 1.0, "end": 2.0},
        {"index": 9, "start": 2.0, "end": 3.0},
    ]
    out = align_speakers(segments, timeline)
    assert [o["index"] for o in out] == [5, 2, 9]


# --- merge_adjacent ---------------------------------------------------------

def test_merge_adjacent_same_speaker():
    timeline = [
        {"start": 0.0, "end": 3.0, "speaker": "spk_0"},
        {"start": 3.1, "end": 6.0, "speaker": "spk_0"},
        {"start": 6.0, "end": 9.0, "speaker": "spk_1"},
    ]
    merged = merge_adjacent(timeline)
    assert merged == [
        {"start": 0.0, "end": 6.0, "speaker": "spk_0"},
        {"start": 6.0, "end": 9.0, "speaker": "spk_1"},
    ]


def test_merge_does_not_collapse_large_gap():
    timeline = [
        {"start": 0.0, "end": 3.0, "speaker": "spk_0"},
        {"start": 5.0, "end": 8.0, "speaker": "spk_0"},  # gap 2.0 > 0.5
    ]
    merged = merge_adjacent(timeline, gap_threshold=0.5)
    assert len(merged) == 2


def test_merge_does_not_collapse_different_speaker():
    timeline = [
        {"start": 0.0, "end": 3.0, "speaker": "spk_0"},
        {"start": 3.0, "end": 6.0, "speaker": "spk_1"},
    ]
    assert merge_adjacent(timeline) == timeline


def test_merge_empty():
    assert merge_adjacent([]) == []


def test_merge_does_not_mutate_input():
    timeline = [
        {"start": 0.0, "end": 3.0, "speaker": "spk_0"},
        {"start": 3.0, "end": 6.0, "speaker": "spk_0"},
    ]
    snapshot = [dict(t) for t in timeline]
    merge_adjacent(timeline)
    assert timeline == snapshot


if __name__ == "__main__":
    import sys

    failures = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
                print(f"  PASS {name}")
            except AssertionError as e:
                failures += 1
                print(f"  FAIL {name}: {e}")
    print(f"\n{'ALL PASS' if failures == 0 else str(failures) + ' FAILED'}")
    sys.exit(1 if failures else 0)
