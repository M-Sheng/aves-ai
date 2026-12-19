"""Filesystem locations for the standalone desktop edition."""

from __future__ import annotations

import os
import sys
from pathlib import Path


def is_frozen() -> bool:
    """True when running from a PyInstaller executable."""
    return bool(getattr(sys, "frozen", False))


def package_dir() -> Path:
    """Directory containing the installed ``aves_desktop`` package."""
    return Path(__file__).resolve().parent


def resource_dir() -> Path:
    """Read-only bundled resources (HTML/CSS/JS and translation tables)."""
    if is_frozen():
        bundle = Path(getattr(sys, "_MEIPASS", app_root())) / "aves_desktop"
        if (bundle / "data").is_dir():
            return bundle
    return package_dir()


def app_root() -> Path:
    """Portable app directory: folder next to the executable, or ``desktop/`` in source."""
    if is_frozen():
        return Path(sys.executable).resolve().parent
    return package_dir().parent


def default_data_dir() -> Path:
    """Writable per-user folder for the SQLite library, caches and downloaded model."""
    override = os.environ.get("AVES_DESKTOP_DATA", "").strip()
    if override:
        return Path(override).expanduser().resolve()
    if os.name == "nt":
        base = os.environ.get("LOCALAPPDATA") or str(Path.home() / "AppData" / "Local")
        return Path(base) / "AvesAIDesktop"
    return Path.home() / ".local" / "share" / "aves-ai-desktop"


def ensure_data_dirs(data_dir: Path) -> None:
    """Create all runtime folders if needed."""
    for name in ("models", "thumbs", "previews", "logs"):
        (data_dir / name).mkdir(parents=True, exist_ok=True)


def model_candidate_dirs(data_dir: Path, explicit_dir: Path | str | None = None) -> list[Path]:
    """Return model search locations, most specific first."""
    candidates: list[Path] = []

    def add(path: Path | str | None) -> None:
        if not path:
            return
        try:
            resolved = Path(path).expanduser().resolve()
        except OSError:
            return
        if resolved not in candidates:
            candidates.append(resolved)

    add(os.environ.get("AVES_DESKTOP_MODEL_DIR"))
    add(explicit_dir)
    add(data_dir / "models")
    add(app_root() / "models")
    add(package_dir().parent / "models")
    return candidates


__all__ = [
    "app_root",
    "default_data_dir",
    "ensure_data_dirs",
    "is_frozen",
    "model_candidate_dirs",
    "package_dir",
    "resource_dir",
]
