"""Recursive image-folder scanner for the PC edition."""

from __future__ import annotations

import os
from pathlib import Path

IMAGE_EXTENSIONS = {
    ".jpg",
    ".jpeg",
    ".jfif",
    ".png",
    ".webp",
    ".bmp",
    ".gif",
    ".tif",
    ".tiff",
    ".avif",
}

SKIP_DIRS = {
    ".git",
    ".svn",
    ".hg",
    "node_modules",
    "__pycache__",
    "$RECYCLE.BIN",
    "System Volume Information",
    "@eaDir",
    "#recycle",
}


def normalize_library_path(raw_path: str) -> Path:
    value = raw_path.strip().strip('"').strip("'")
    if not value:
        raise ValueError("还没有填写文件夹路径")
    candidate = Path(os.path.expandvars(value)).expanduser()
    try:
        candidate = candidate.resolve()
    except OSError as exc:
        raise ValueError(f"无法访问这个路径：{raw_path}") from exc
    if not candidate.exists():
        raise ValueError(f"文件夹不存在：{candidate}")
    if not candidate.is_dir():
        raise ValueError("请选择一个文件夹，而不是单个文件")
    return candidate


def scan_folder(root: Path | str) -> list[dict]:
    """Return metadata for all supported images below ``root``.

    Original files are only stat-ed; nothing is written or moved.
    """
    root_path = Path(root).resolve()
    if not root_path.is_dir():
        raise ValueError(f"文件夹不存在：{root_path}")
    results: list[dict] = []
    for current, dirnames, filenames in os.walk(root_path, followlinks=False):
        dirnames[:] = [
            name
            for name in dirnames
            if not name.startswith(".") and name not in SKIP_DIRS
        ]
        for filename in filenames:
            if filename.startswith("."):
                continue
            suffix = os.path.splitext(filename)[1].lower()
            if suffix not in IMAGE_EXTENSIONS:
                continue
            full_path = Path(current) / filename
            try:
                stat = full_path.stat()
            except OSError:
                continue
            if not full_path.is_file() or stat.st_size <= 0:
                continue
            results.append(
                {
                    "path": str(full_path),
                    "relative_path": os.path.relpath(full_path, root_path),
                    "name": filename,
                    "size": stat.st_size,
                    "mtime": stat.st_mtime,
                }
            )
    results.sort(key=lambda row: (row["relative_path"].lower(), row["name"].lower()))
    return results


__all__ = ["IMAGE_EXTENSIONS", "normalize_library_path", "scan_folder"]
