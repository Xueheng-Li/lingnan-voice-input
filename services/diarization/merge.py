"""Speaker diarization post-processing helpers:

1. Solo-segment CAM++ complete-linkage cross-slot merge for Nemotron 3
   (verified in task 2468: raises 5-meeting agreement from 81.61% -> 91.33%
   and far-field course Q&A P2 from 84.66% -> 91.48%, zero false merges across
   cos_thr in [0.65, 0.80]):
   - `subtract_overlaps`: remove all intervals where any other speaker is active
     so embeddings are extracted ONLY from strictly solo speech.
   - `extract_solo_centroids`: compute L2-normalized CAM++ centroids from up to
     `max_segs` longest solo clips per speaker slot.
   - `complete_linkage_merge`: agglomerative complete-linkage clustering where
     two clusters merge ONLY when ALL cross-cluster centroid pairs satisfy
     cosine >= cos_thr (default 0.70). Single-linkage chaining is forbidden.

2. Hybrid fallback helpers (MOSS-Transcribe-Diarize 5-min blocks + CAM++
   cross-block Hungarian/exclusive stitching) preserving the existing
   production Hybrid path for one-click rollback.
"""

from __future__ import annotations

import collections
import re
import time
from typing import Any

import numpy as np

DEFAULT_MERGE_COS_THR = 0.70
DEFAULT_MIN_SOLO_S = 1.0
DEFAULT_MAX_SOLO_SEGS = 20
DEFAULT_MAX_CLIP_S = 4.0
DEFAULT_MIN_CLIP_S = 1.5
DEFAULT_GHOST_MIN_S = 1.0

# Hybrid (MOSS + CAM++) stitching constants
HYBRID_BLOCK_S = 300.0
HYBRID_MIN_BLOCK_S = 60.0
HYBRID_COS_THR = 0.55
HYBRID_MARGIN = 0.05
HYBRID_WIN_S = 1.5
HYBRID_HOP_S = 0.75

_MOSS_SEG_RE = re.compile(r"\[(\d+(?:\.\d+)?)\]\[(S\d+)\](.*?)\[(\d+(?:\.\d+)?)\]", re.S)


def subtract_overlaps(
    target_segs: list[dict],
    other_segs: list[dict],
    min_solo_s: float = DEFAULT_MIN_SOLO_S,
) -> list[tuple[float, float]]:
    """Return solo sub-intervals of `target_segs` with all `other_segs` removed.

    Only intervals of length >= `min_solo_s` seconds are kept.
    """
    other_sorted = sorted(
        (float(s["start"]), float(s["end"]))
        for s in other_segs
        if float(s["end"]) > float(s["start"])
    )
    solo: list[tuple[float, float]] = []
    for s in target_segs:
        s0, s1 = float(s["start"]), float(s["end"])
        if s1 <= s0:
            continue
        cur: list[tuple[float, float]] = [(s0, s1)]
        for oa, ob in other_sorted:
            if ob <= s0:
                continue
            if oa >= s1:
                break
            nxt: list[tuple[float, float]] = []
            for a, b in cur:
                if ob <= a or oa >= b:
                    nxt.append((a, b))
                else:
                    if oa > a:
                        nxt.append((a, oa))
                    if ob < b:
                        nxt.append((ob, b))
            cur = nxt
            if not cur:
                break
        for a, b in cur:
            if b - a >= min_solo_s - 1e-9:
                solo.append((a, b))
    return solo


def extract_solo_centroids(
    extractor: Any,
    wav_path: str,
    segs: list[dict],
    *,
    max_segs: int = DEFAULT_MAX_SOLO_SEGS,
    min_solo_s: float = DEFAULT_MIN_SOLO_S,
    max_clip_s: float = DEFAULT_MAX_CLIP_S,
    min_clip_s: float = DEFAULT_MIN_CLIP_S,
) -> tuple[dict[str, np.ndarray], dict[str, float], float]:
    """Extract L2-normalized CAM++ centroids strictly from solo intervals."""
    import soundfile as sf

    t0 = time.perf_counter()
    by_spk: dict[str, list[dict]] = collections.defaultdict(list)
    dur_by_spk: dict[str, float] = collections.Counter()
    for s in segs:
        start, end = float(s["start"]), float(s["end"])
        if end <= start:
            continue
        spk = str(s["speaker"])
        by_spk[spk].append(s)
        dur_by_spk[spk] += end - start

    centroids: dict[str, np.ndarray] = {}
    if not by_spk:
        return centroids, dict(dur_by_spk), time.perf_counter() - t0

    with sf.SoundFile(str(wav_path)) as f:
        sr = int(f.samplerate)
        total_frames = len(f)
        min_samples = int(min_clip_s * sr)
        for spk, s_list in by_spk.items():
            others = [x for k, v in by_spk.items() if k != spk for x in v]
            solo = subtract_overlaps(s_list, others, min_solo_s=min_solo_s)
            if not solo:
                continue
            solo.sort(key=lambda x: -(x[1] - x[0]))
            picked = solo[:max_segs]
            embs: list[np.ndarray] = []
            for a, b in picked:
                b = min(b, a + max_clip_s)
                start_frame = max(0, min(total_frames, int(a * sr)))
                n_frames = max(0, min(total_frames - start_frame, int((b - a) * sr)))
                if n_frames <= 0:
                    continue
                f.seek(start_frame)
                wav = f.read(n_frames, dtype="float32", always_2d=True).mean(axis=1)
                if wav.size == 0:
                    continue
                if wav.size < min_samples:
                    wav = np.pad(wav, (0, min_samples - wav.size))
                st = extractor.create_stream()
                st.accept_waveform(sr, wav.tolist())
                st.input_finished()
                if extractor.is_ready(st):
                    v = np.asarray(extractor.compute(st), dtype=np.float32)
                    nrm = float(np.linalg.norm(v))
                    if nrm > 0.0:
                        embs.append(v / nrm)
            if embs:
                c = np.mean(embs, axis=0)
                c_norm = float(np.linalg.norm(c))
                if c_norm > 0.0:
                    centroids[spk] = (c / c_norm).astype(np.float32)

    return centroids, dict(dur_by_spk), time.perf_counter() - t0


def complete_linkage_merge(
    segs: list[dict],
    centroids: dict[str, np.ndarray],
    dur_by_spk: dict[str, float],
    *,
    cos_thr: float = DEFAULT_MERGE_COS_THR,
    ghost_min_s: float = DEFAULT_GHOST_MIN_S,
) -> tuple[list[dict], list[dict]]:
    """Complete-linkage agglomerative merge on solo-segment CAM++ centroids.

    Two clusters merge ONLY if every cross-cluster pair of members has a
    centroid and cosine similarity >= `cos_thr`. Speakers without a centroid
    are never merged (cannot act as single-linkage bridges); ultra-short ghost
    slots (< `ghost_min_s` total duration and without a centroid) are dropped.
    """
    if not segs:
        return [], []

    spks = sorted(dur_by_spk.keys(), key=lambda x: (-dur_by_spk[x], x))
    clusters: list[list[str]] = [[s] for s in spks]

    def cl_cos(c1: list[str], c2: list[str]) -> float:
        vals: list[float] = []
        for a in c1:
            ca = centroids.get(a)
            if ca is None:
                return -1.0
            for b in c2:
                cb = centroids.get(b)
                if cb is None:
                    return -1.0
                vals.append(float(np.dot(ca, cb)))
        return min(vals) if vals else -1.0

    merges: list[dict] = []
    while True:
        best_sc = cos_thr - 1e-9
        best_i = -1
        best_j = -1
        for i in range(len(clusters)):
            for j in range(i + 1, len(clusters)):
                sc = cl_cos(clusters[i], clusters[j])
                if sc > best_sc:
                    best_sc = sc
                    best_i = i
                    best_j = j
        if best_i < 0:
            break
        rep_i = max(clusters[best_i], key=lambda s: (dur_by_spk.get(s, 0.0), s))
        rep_j = max(clusters[best_j], key=lambda s: (dur_by_spk.get(s, 0.0), s))
        kept, dropped = (
            (rep_i, rep_j)
            if (dur_by_spk.get(rep_i, 0.0), rep_i) >= (dur_by_spk.get(rep_j, 0.0), rep_j)
            else (rep_j, rep_i)
        )
        merges.append({
            "kept": kept,
            "merged": dropped,
            "cosine": round(best_sc, 4),
        })
        clusters[best_i] = clusters[best_i] + clusters[best_j]
        clusters.pop(best_j)

    spk_map: dict[str, str] = {}
    for cl in clusters:
        rep = max(cl, key=lambda s: (dur_by_spk.get(s, 0.0), s))
        for s in cl:
            spk_map[s] = rep

    # Drop ultra-tiny ghost slots (< ghost_min_s total duration and no centroid),
    # but never wipe out all speakers on trivially short clips.
    def _is_ghost(spk: str) -> bool:
        return dur_by_spk.get(spk, 0.0) < ghost_min_s and spk not in centroids

    has_non_ghost = any(not _is_ghost(str(s["speaker"])) for s in segs if str(s["speaker"]) in spk_map)
    out = [
        {**s, "speaker": spk_map[str(s["speaker"])]}
        for s in segs
        if str(s["speaker"]) in spk_map and (not has_non_ghost or not _is_ghost(str(s["speaker"])))
    ]
    return out, merges


# ---------------------------------------------------------------------------
# Hybrid fallback helpers (MOSS 5-min blocks + CAM++ cross-block stitching)
# ---------------------------------------------------------------------------

def parse_moss_output(raw: str, duration: float) -> list[dict]:
    """Parse MOSS `[start][S01]text[end]` output into turns `[{start, end, speaker}]`."""
    out: list[dict] = []
    for m in _MOSS_SEG_RE.finditer(raw or ""):
        a, b = float(m[1]), float(m[4])
        if not m[3].strip() or not (0.0 <= a < b <= duration + 1.0):
            continue
        out.append({"start": a, "end": min(b, duration), "speaker": m[2]})
    return out


def plan_moss_blocks(
    duration: float,
    vad_spans: list[tuple[float, float]],
    *,
    block_s: float = HYBRID_BLOCK_S,
    min_block_s: float = HYBRID_MIN_BLOCK_S,
) -> list[dict]:
    """Split [0, duration] into ~block_s blocks cut at nearest VAD silence midpoints."""
    if duration <= 0.5:
        return []
    inside = sorted((a, b) for a, b in vad_spans if 0.0 <= a < b <= duration + 1e-3)
    gaps = [(a[1] + b[0]) / 2.0 for a, b in zip(inside, inside[1:]) if b[0] > a[1]]
    cuts = [0.0]
    t = block_s
    while t < duration - min_block_s:
        near = [g for g in gaps if cuts[-1] + min_block_s < g < duration - min_block_s]
        c = min(near, key=lambda g: abs(g - t)) if near else t
        if abs(c - t) > block_s / 2.0:
            c = t
        cuts.append(c)
        t = c + block_s
    cuts.append(duration)
    blocks: list[dict] = []
    for a, b in zip(cuts, cuts[1:]):
        if b - a > 0.5:
            blocks.append({"id": f"b{len(blocks) + 1:04d}", "start": round(a, 3), "end": round(b, 3)})
    return blocks


def _robust_centroid(vectors: list[np.ndarray]) -> np.ndarray:
    arr = np.stack(vectors)
    c = arr.mean(axis=0)
    c = c / max(float(np.linalg.norm(c)), 1e-9)
    if len(arr) >= 8:
        sim = arr @ c
        arr = arr[sim >= np.quantile(sim, 0.25)]
        c = arr.mean(axis=0)
        c = c / max(float(np.linalg.norm(c)), 1e-9)
    return c.astype(np.float32)


def _window_spans(start: float, end: float, win_s: float = HYBRID_WIN_S, hop_s: float = HYBRID_HOP_S) -> list[tuple[float, float]]:
    out: list[tuple[float, float]] = []
    length = end - start
    if length <= 0:
        return out
    t = 0.0
    last = 0.0
    while t < length:
        ce = min(t + win_s, length)
        if ce <= last:
            break
        last = ce
        cs = max(0.0, ce - win_s)
        out.append((start + cs, start + ce))
        t += hop_s
    return out


def stitch_hybrid_blocks(
    block_turns: list[dict],
    wav_path: str,
    extractor: Any,
    *,
    cos_thr: float = HYBRID_COS_THR,
    margin: float = HYBRID_MARGIN,
) -> tuple[list[dict], list[dict]]:
    """Stitch block-local MOSS turns into global speaker IDs via CAM++ embeddings.

    Cross-chunk speaker label stitching:
    - Computes robust CAM++ centroid per `(block, speaker)` from 1.5s/0.75s windows.
    - Matches each block's speakers to existing global prototypes via Hungarian
      assignment (`cosine >= cos_thr` and `margin >= margin`).
    - Merges block-mutually-exclusive global prototypes with `cosine >= cos_thr`.
    """
    import soundfile as sf
    from scipy.optimize import linear_sum_assignment

    if not block_turns:
        return [], []

    by_block: dict[str, dict[str, list[dict]]] = collections.defaultdict(
        lambda: collections.defaultdict(list)
    )
    for t in block_turns:
        blk = str(t["block"])
        lab = f"{blk}:{t['speaker']}"
        by_block[blk][lab].append(t)

    # Extract window embeddings grouped by local speaker label.
    local_vecs: dict[str, list[np.ndarray]] = collections.defaultdict(list)
    with sf.SoundFile(str(wav_path)) as f:
        sr = int(f.samplerate)
        total_frames = len(f)
        min_samples = int(HYBRID_WIN_S * sr)
        for t in block_turns:
            lab = f"{t['block']}:{t['speaker']}"
            s0, s1 = float(t["start"]), float(t["end"])
            if s1 <= s0:
                continue
            for a, b in _window_spans(s0, s1):
                st_frame = max(0, min(total_frames, int(a * sr)))
                n_frames = max(0, min(total_frames - st_frame, int((b - a) * sr)))
                if n_frames <= 0:
                    continue
                f.seek(st_frame)
                wav = f.read(n_frames, dtype="float32", always_2d=True).mean(axis=1)
                if wav.size == 0:
                    continue
                if wav.size < min_samples:
                    wav = np.pad(wav, (0, min_samples - wav.size))
                st = extractor.create_stream()
                st.accept_waveform(sr, wav.tolist())
                st.input_finished()
                if extractor.is_ready(st):
                    v = np.asarray(extractor.compute(st), dtype=np.float32)
                    nrm = float(np.linalg.norm(v))
                    if nrm > 0.0:
                        local_vecs[lab].append(v / nrm)

    centers: dict[str, np.ndarray] = {}
    weights: dict[str, int] = {}
    blocks_of: dict[str, set[str]] = collections.defaultdict(set)
    local_to_global: dict[str, str] = {}
    records: list[dict] = []

    for blk in sorted(by_block):
        local: dict[str, tuple[np.ndarray, int]] = {}
        for lab in by_block[blk]:
            vs = local_vecs.get(lab, [])
            if vs:
                local[lab] = (_robust_centroid(vs), len(vs))
        assign: dict[str, str] = {}
        known = sorted(local)
        gids = sorted(g for g in centers if weights.get(g, 0) > 0)
        if known and gids:
            m = np.array([[float(local[k][0] @ centers[g]) for g in gids] for k in known])
            rr, cc = linear_sum_assignment(-m)
            for r, c in zip(rr, cc):
                sc = float(m[r, c])
                alt = np.delete(m[r], c)
                mg = sc - float(alt.max()) if alt.size else 1.0
                if sc >= cos_thr and mg >= margin:
                    assign[known[r]] = gids[c]
                records.append({
                    "block": blk,
                    "local": known[r],
                    "best": gids[c],
                    "cosine": round(sc, 3),
                    "margin": round(mg, 3),
                    "matched": known[r] in assign,
                })
        for lab in sorted(by_block[blk]):
            if lab not in assign:
                g = f"G{len(centers) + 1:02d}"
                assign[lab] = g
                if lab in local:
                    centers[g], weights[g] = local[lab]
                else:
                    centers[g], weights[g] = np.zeros(192, dtype=np.float32), 0
            elif lab in local:
                g = assign[lab]
                v, n = local[lab]
                c = centers[g] * weights[g] + v * n
                centers[g] = (c / max(float(np.linalg.norm(c)), 1e-9)).astype(np.float32)
                weights[g] += n
            blocks_of[assign[lab]].add(blk)
            local_to_global[lab] = assign[lab]

    # Merge mutually-exclusive prototypes (never co-occurring in the same block)
    alias: dict[str, str] = {g: g for g in centers}
    while True:
        roots = sorted({alias[g] for g in centers if weights.get(alias[g], 0) > 0})
        best = None
        for i, a in enumerate(roots):
            for b in roots[i + 1:]:
                if blocks_of[a] & blocks_of[b]:
                    continue
                sc = float(centers[a] @ centers[b])
                if sc >= cos_thr and (best is None or sc > best[0]):
                    best = (sc, a, b)
        if best is None:
            break
        sc, a, b = best
        c = centers[a] * weights[a] + centers[b] * weights[b]
        centers[a] = (c / max(float(np.linalg.norm(c)), 1e-9)).astype(np.float32)
        weights[a] += weights[b]
        blocks_of[a] |= blocks_of[b]
        for g in alias:
            if alias[g] == b:
                alias[g] = a
        records.append({"merge": [a, b], "cosine": round(sc, 3)})

    out: list[dict] = []
    for t in block_turns:
        lab = f"{t['block']}:{t['speaker']}"
        g = alias[local_to_global[lab]]
        out.append({"start": float(t["start"]), "end": float(t["end"]), "speaker": g})
    out.sort(key=lambda x: x["start"])
    return out, records
