"""On-demand thumbnail and preview cache backed by the local image folder."""

from __future__ import annotations

import os
import threading
from pathlib import Path

from PIL import Image, ImageOps, UnidentifiedImageError

from .store import LibraryStore


class ImageCacheError(RuntimeError):
    """The source image could not be found or decoded."""


class ImageCache:
    """Lazily renders small JPEG thumbnails/previews without touching originals."""

    def __init__(self, store: LibraryStore, thumbs_dir: Path, previews_dir: Path) -> None:
        self.store = store
        self.thumbs_dir = Path(thumbs_dir)
        self.previews_dir = Path(previews_dir)
        self.thumbs_dir.mkdir(parents=True, exist_ok=True)
        self.previews_dir.mkdir(parents=True, exist_ok=True)
        self._locks_guard = threading.Lock()
        self._locks: dict[int, threading.Lock] = {}

    def _lock_for(self, image_id: int) -> threading.Lock:
        with self._locks_guard:
            lock = self._locks.get(image_id)
            if lock is None:
                lock = threading.Lock()
                self._locks[image_id] = lock
            return lock

    def _source_row(self, image_id: int) -> dict:
        row = self.store.get_image_row(image_id)
        if not row:
            raise ImageCacheError("图片记录不存在")
        source = Path(row["path"])
        if not source.is_file():
            raise ImageCacheError("原图已不在原位置")
        return row

    @staticmethod
    def _open_rgb(source: Path, max_px: int) -> tuple[Image.Image, int, int]:
        try:
            with Image.open(source) as opened:
                try:
                    opened.draft("RGB", (max_px * 2, max_px * 2))
                except Exception:  # noqa: BLE001 - not every format supports draft
                    pass
                image = ImageOps.exif_transpose(opened)
                original_width, original_height = image.size
                if image.mode in ("RGBA", "LA") or "transparency" in image.info:
                    rgba = image.convert("RGBA")
                    background = Image.new("RGBA", rgba.size, (255, 255, 255, 255))
                    background.alpha_composite(rgba)
                    rgb = background.convert("RGB")
                else:
                    rgb = image.convert("RGB")
                rgb.thumbnail((max_px, max_px), Image.Resampling.LANCZOS)
                return rgb.copy(), int(original_width), int(original_height)
        except (OSError, UnidentifiedImageError) as exc:
            raise ImageCacheError(f"无法解码图片：{exc}") from exc

    def ensure_dimensions(self, image_id: int) -> tuple[int | None, int | None]:
        row = self._source_row(image_id)
        if row.get("width") and row.get("height"):
            return int(row["width"]), int(row["height"])
        source = Path(row["path"])
        try:
            with Image.open(source) as opened:
                width, height = opened.size
                orientation = opened.getexif().get(274, 1)
                if orientation in (5, 6, 7, 8):
                    width, height = height, width
        except (OSError, UnidentifiedImageError, ValueError):
            return None, None
        self.store.set_image_dimensions(image_id, width, height)
        return int(width), int(height)

    def _render(self, image_id: int, destination: Path, max_px: int, quality: int) -> Path:
        with self._lock_for(image_id):
            if destination.exists() and destination.stat().st_size > 0:
                return destination
            row = self._source_row(image_id)
            source = Path(row["path"])
            rgb, original_width, original_height = self._open_rgb(source, max_px)
            self.store.set_image_dimensions(image_id, original_width, original_height)
            destination.parent.mkdir(parents=True, exist_ok=True)
            temp = destination.with_name(
                f"{destination.name}.{os.getpid()}.{threading.get_ident()}.tmp"
            )
            try:
                rgb.save(temp, format="JPEG", quality=quality, optimize=True)
                os.replace(temp, destination)
            finally:
                try:
                    if temp.exists():
                        temp.unlink()
                except OSError:
                    pass
            return destination

    def ensure_thumbnail(self, image_id: int) -> Path:
        return self._render(image_id, self.thumbs_dir / f"{int(image_id)}.jpg", 520, 84)

    def ensure_preview(self, image_id: int) -> Path:
        return self._render(image_id, self.previews_dir / f"{int(image_id)}.jpg", 1600, 88)

    def thumbnail_bytes(self, image_id: int) -> bytes:
        return self.ensure_thumbnail(image_id).read_bytes()

    def preview_bytes(self, image_id: int) -> bytes:
        return self.ensure_preview(image_id).read_bytes()


__all__ = ["ImageCache", "ImageCacheError"]
