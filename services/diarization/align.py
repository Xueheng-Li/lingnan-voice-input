"""Pure, I/O-free speaker alignment helpers.

This module contains the testable core of the diarization service:

- `align_speakers(segments, timeline)`: assign each client transcript segment a
  speaker id by MAX total time-overlap with the speaker timeline. Non-destructive
  (text is never seen here — only time ranges). Zero-overlap -> "unknown".
- `merge_adjacent(timeline)`: collapse consecutive same-speaker turns (small gap)
  into a cleaner timeline for display. Does NOT affect alignment, which uses the
  finer-grained un-merged timeline for accuracy.

No imports beyond the standard library. No globals. No I/O.
"""

from __future__ import annotations

UNKNOWN_SPEAKER = "unknown"


def _overlap(a_start: float, a_end: float, b_start: float, b_end: float) -> float:
    """Length of the intersection of [a_start,a_end] and [b_start,b_end] (>= 0)."""
    return max(0.0, min(a_end, b_end) - max(a_start, b_start))


def _spk_index(speaker: str) -> tuple:
    """Sort key for deterministic tie-break: numeric for spk_<n>, else lexical.

    Returns (0, n) for "spk_<n>" so spk_0 < spk_1 < spk_10, and (1, speaker)
    for any other id so they sort after the numbered ones, lexically.
    """
    if isinstance(speaker, str) and speaker.startswith("spk_"):
        tail = speaker[4:]
        if tail.isdigit():
            return (0, int(tail))
    return (1, str(speaker))


def align_speakers(segments: list[dict], timeline: list[dict]) -> list[dict]:
    """Assign a speaker to each transcript segment by max total time-overlap.

    Args:
        segments: list of {"index": int, "start": float, "end": float}.
        timeline: list of {"start": float, "end": float, "speaker": str}.

    Returns:
        list of {"index": int, "speaker": str} — one per input segment, in the
        same order. "speaker" is a "spk_<n>" id, or "unknown" when the segment
        overlaps no timeline turn (or has zero/negative duration).

    Algorithm:
        For each segment, sum overlap duration with every timeline turn grouped
        by speaker; pick the speaker with the largest TOTAL overlap (a segment
        may span several turns). Deterministic tie-break: lowest speaker id
        (spk_0 < spk_1 < ... < spk_10 numerically; non-numbered ids sort after,
        lexically). No overlap -> "unknown".
    """
    out: list[dict] = []
    for seg in segments:
        idx = seg.get("index")
        s0 = float(seg.get("start", 0.0))
        s1 = float(seg.get("end", 0.0))

        if s1 <= s0:
            out.append({"index": idx, "speaker": UNKNOWN_SPEAKER})
            continue

        totals: dict[str, float] = {}
        for turn in timeline:
            spk = turn.get("speaker")
            if spk is None:
                continue
            ov = _overlap(s0, s1, float(turn["start"]), float(turn["end"]))
            if ov > 0.0:
                totals[spk] = totals.get(spk, 0.0) + ov

        if not totals:
            out.append({"index": idx, "speaker": UNKNOWN_SPEAKER})
            continue

        # Largest total overlap; tie-break on lowest speaker id (deterministic).
        # Totals are SUMMED floats, so a true 50/50 tie need not be bit-equal
        # (e.g. 0.1+0.1 vs 0.2). Compare within an epsilon so the documented
        # "lowest id wins" rule actually fires on near-ties instead of being
        # decided by float rounding.
        max_ov = max(totals.values())
        eps = 1e-9
        candidates = [spk for spk, ov in totals.items() if max_ov - ov <= eps]
        chosen = min(candidates, key=_spk_index)
        out.append({"index": idx, "speaker": chosen})

    return out


def merge_adjacent(timeline: list[dict], gap_threshold: float = 0.5) -> list[dict]:
    """Collapse consecutive same-speaker turns into a cleaner timeline.

    Args:
        timeline: chronological list of {"start","end","speaker"}.
        gap_threshold: merge two same-speaker turns only if the gap between the
            previous end and the next start is < this many seconds.

    Returns:
        A new list with consecutive same-speaker turns merged. Input is not
        mutated. Order is preserved (assumes input is chronological).
    """
    if not timeline:
        return []

    merged: list[dict] = [dict(timeline[0])]
    for turn in timeline[1:]:
        prev = merged[-1]
        same = turn.get("speaker") == prev.get("speaker")
        gap = float(turn["start"]) - float(prev["end"])
        if same and gap < gap_threshold:
            prev["end"] = max(float(prev["end"]), float(turn["end"]))
        else:
            merged.append(dict(turn))
    return merged
