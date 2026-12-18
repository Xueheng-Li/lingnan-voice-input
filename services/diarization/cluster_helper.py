"""Subprocess clustering helper for the CAM++ fallback engine.

Runs 3D-Speaker ClusterBackend (spectral clustering / UMAP+HDBSCAN) in an
isolated process so numba/UMAP never shares a process with PyTorch/sherpa-onnx
or MLX (avoids macOS ARM64 segfaults on long recordings >=2048 windows).

Usage:
    python cluster_helper.py <emb.npy> <labels.npy> [oracle_num]
"""

from __future__ import annotations

import os
import sys

os.environ.setdefault("NUMBA_THREADING_LAYER", "workqueue")
os.environ.setdefault("OMP_NUM_THREADS", "1")

import numpy as np  # noqa: E402


def _patch_umap() -> None:
    try:
        import umap.umap_ as umap_mod
    except Exception:  # noqa: BLE001
        return
    orig = umap_mod.check_array

    def compat(*a, **kw):
        if "force_all_finite" in kw:
            kw["ensure_all_finite"] = kw.pop("force_all_finite")
        return orig(*a, **kw)

    umap_mod.check_array = compat


def main(argv: list[str]) -> int:
    emb = np.load(argv[0])
    out = argv[1]
    k = int(argv[2]) if len(argv) > 2 and argv[2] not in ("", "0") else None
    if emb.shape[0] == 0:
        labels = np.zeros(0, dtype=int)
    else:
        _patch_umap()
        from funasr.models.campplus.cluster_backend import ClusterBackend

        backend = ClusterBackend(merge_thr=0.78)
        if k is not None:
            k = max(1, min(k, emb.shape[0]))
        labels = np.asarray(
            backend(emb.copy(), oracle_num=k) if k is not None else backend(emb.copy()),
            dtype=int,
        )
        # Guard HDBSCAN noise label (-1): if every window is marked noise, collapse to speaker 0.
        if labels.size > 0 and np.all(labels < 0):
            labels = np.zeros_like(labels)
    np.save(out, np.asarray(labels, dtype=int))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
