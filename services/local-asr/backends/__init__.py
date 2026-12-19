"""Explicit allowlist. Optional runtimes are imported only on the model thread."""
import os
import platform
from pathlib import Path

from . import cpu_backend, mlx_backend, sherpa_backend, transformers_backend
from .base import Backend


def select_backend(name: str) -> Backend:
    name = name.strip().lower()
    if name == "auto":
        if platform.system() == "Darwin" and platform.machine().lower() in {"arm64", "aarch64"}:
            return mlx_backend
        if platform.system() in {"Linux", "Windows"} and transformers_backend.gpu_available():
            return transformers_backend
        if cpu_backend.model_env not in os.environ and (
            os.getenv(sherpa_backend.model_env) or Path(sherpa_backend.default_repo).is_dir()
        ):
            return sherpa_backend
        return cpu_backend
    if name == "mlx":
        return mlx_backend
    if name == "transformers":
        return transformers_backend
    if name == "sherpa":
        return sherpa_backend
    if name == "cpu":
        return cpu_backend
    raise ValueError("Invalid ASR_BACKEND. Choose auto, mlx, transformers, sherpa or cpu.")
