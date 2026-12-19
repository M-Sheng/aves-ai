"""Locate, download and prepare the standalone 256px ConvNeXt model."""

from __future__ import annotations

import csv
import logging
import os
import shutil
import threading
import time
import urllib.request
from pathlib import Path
from typing import Callable

from .paths import model_candidate_dirs

log = logging.getLogger("aves_desktop.model")

MODEL_FINAL_NAME = "wd_convnext_v3_q8_256.onnx"
RAW_MODEL_NAME = "wd-convnext-tagger-v3-quint8.onnx"
TAGS_FINAL_NAME = "wd_convnext_v3_tags.csv"
MODEL_BYTES = 111_103_266
TAGS_BYTES = 308_468
PATCH_OFFSET = 111_030_031

ORIGINAL_INPUT_SHAPE = bytes(
    [
        0x0A, 0x0C, 0x12, 0x0A, 0x62, 0x61, 0x74, 0x63, 0x68, 0x5F, 0x73, 0x69,
        0x7A, 0x65, 0x0A, 0x03, 0x08, 0xC0, 0x03, 0x0A, 0x03, 0x08, 0xC0, 0x03,
        0x0A, 0x02, 0x08, 0x03,
    ]
)
TARGET_INPUT_SHAPE = bytes(
    [
        0x0A, 0x0C, 0x12, 0x0A, 0x62, 0x61, 0x74, 0x63, 0x68, 0x5F, 0x73, 0x69,
        0x7A, 0x65, 0x0A, 0x03, 0x08, 0x80, 0x02, 0x0A, 0x03, 0x08, 0x80, 0x02,
        0x0A, 0x02, 0x08, 0x03,
    ]
)

_MODEL_COMMIT = "f574b1b7c24a41b275fa0169f5a6905402f58870"
_TAGS_COMMIT = "d39e46de298d27340111b64965e20b8185c407e6"
MODEL_SOURCES = [
    f"https://hf-mirror.com/Smashinfries/wd-convnext-tagger-v3-onnx-mobile/resolve/{_MODEL_COMMIT}/{RAW_MODEL_NAME}?download=true",
    f"https://huggingface.co/Smashinfries/wd-convnext-tagger-v3-onnx-mobile/resolve/{_MODEL_COMMIT}/{RAW_MODEL_NAME}?download=true",
]
TAGS_SOURCES = [
    f"https://hf-mirror.com/SmilingWolf/wd-convnext-tagger-v3/resolve/{_TAGS_COMMIT}/selected_tags.csv?download=true",
    f"https://huggingface.co/SmilingWolf/wd-convnext-tagger-v3/resolve/{_TAGS_COMMIT}/selected_tags.csv?download=true",
]


class ModelInstallError(RuntimeError):
    """Model download or preparation failed."""


def patch_model_file(path: Path | str) -> None:
    """Patch the pinned ONNX model input shape from 448x448 to 256x256 in place."""
    model_path = Path(path)
    if model_path.stat().st_size != MODEL_BYTES:
        raise ModelInstallError("模型文件大小不正确，可能下载不完整")
    with model_path.open("r+b") as handle:
        handle.seek(PATCH_OFFSET)
        current = handle.read(len(ORIGINAL_INPUT_SHAPE))
        if current == TARGET_INPUT_SHAPE:
            return
        if current != ORIGINAL_INPUT_SHAPE:
            raise ModelInstallError("模型结构与当前版本不匹配")
        handle.seek(PATCH_OFFSET)
        handle.write(TARGET_INPUT_SHAPE)


def prepare_model_copy(source: Path | str, destination: Path | str) -> Path:
    """Copy a downloaded model to ``destination`` and make it compatible with 256px input."""
    dst = Path(destination)
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(Path(source), dst)
    patch_model_file(dst)
    return dst


class ModelManager:
    """Finds a bundled model or downloads one into the per-user data folder."""

    def __init__(
        self,
        data_dir: Path | str,
        explicit_dir: Path | str | None = None,
        *,
        open_timeout: float = 30.0,
    ) -> None:
        self.data_dir = Path(data_dir)
        self.explicit_dir = Path(explicit_dir) if explicit_dir else None
        self.open_timeout = open_timeout
        self._lock = threading.RLock()
        self._progress: dict = {
            "state": "idle",
            "percent": 0.0,
            "message": "",
            "error": None,
            "received": 0,
            "total": 0,
        }
        self._worker: threading.Thread | None = None
        self._tag_count_cache: dict[tuple[str, int], int] = {}

    def candidate_dirs(self) -> list[Path]:
        return model_candidate_dirs(self.data_dir, self.explicit_dir)

    def find_installed(self) -> tuple[Path, Path] | None:
        for directory in self.candidate_dirs():
            model = directory / MODEL_FINAL_NAME
            tags = directory / TAGS_FINAL_NAME
            try:
                if (
                    model.is_file()
                    and tags.is_file()
                    and model.stat().st_size == MODEL_BYTES
                    and tags.stat().st_size == TAGS_BYTES
                ):
                    return model, tags
            except OSError:
                continue
        return None

    def installed_paths(self) -> tuple[Path, Path]:
        paths = self.find_installed()
        if paths is None:
            raise ModelInstallError("电脑模型还没有安装，请先在设置中下载，或运行内置模型版本")
        return paths

    def tag_count(self) -> int:
        paths = self.find_installed()
        if paths is None:
            return 0
        _model, tags_path = paths
        key = (str(tags_path), tags_path.stat().st_mtime_ns)
        if key in self._tag_count_cache:
            return self._tag_count_cache[key]
        count = 0
        with tags_path.open("r", encoding="utf-8-sig", newline="") as handle:
            reader = csv.DictReader(handle)
            for row in reader:
                if (row.get("name") or "").strip():
                    count += 1
        self._tag_count_cache[key] = count
        return count

    def status(self) -> dict:
        paths = self.find_installed()
        with self._lock:
            progress = dict(self._progress)
            worker_alive = bool(self._worker and self._worker.is_alive())
        if paths is not None:
            model_path, tags_path = paths
            progress["state"] = "ready"
            progress["percent"] = 100.0
            progress["message"] = "模型已就绪，可完全离线识别"
            progress["error"] = None
            return {
                "installed": True,
                "ready": True,
                "model_name": "WD14 ConvNeXt v3 QUInt8",
                "input_size": 256,
                "tag_count": self.tag_count(),
                "model_dir": str(model_path.parent),
                "model_path": str(model_path),
                "tags_path": str(tags_path),
                "model_bytes": MODEL_BYTES,
                "backend": "CPU",
                "downloading": False,
                "progress": progress,
            }
        return {
            "installed": False,
            "ready": False,
            "model_name": "WD14 ConvNeXt v3 QUInt8",
            "input_size": 256,
            "tag_count": 0,
            "model_dir": str(self.data_dir / "models"),
            "model_path": str(self.data_dir / "models" / MODEL_FINAL_NAME),
            "tags_path": str(self.data_dir / "models" / TAGS_FINAL_NAME),
            "model_bytes": MODEL_BYTES,
            "backend": "CPU",
            "downloading": worker_alive,
            "progress": progress,
        }

    def start_install(self) -> dict:
        with self._lock:
            if self.find_installed() is not None:
                return self.status()
            if self._worker is not None and self._worker.is_alive():
                return self.status()
            self._progress = {
                "state": "downloading",
                "percent": 0.0,
                "message": "正在连接模型源…",
                "error": None,
                "received": 0,
                "total": MODEL_BYTES,
            }
            self._worker = threading.Thread(
                target=self._install_worker,
                name="aves-model-install",
                daemon=True,
            )
            self._worker.start()
            return self.status()

    def _set_progress(self, **updates) -> None:
        with self._lock:
            self._progress.update(updates)

    def _install_worker(self) -> None:
        target_dir = self.data_dir / "models"
        target_dir.mkdir(parents=True, exist_ok=True)
        model_final = target_dir / MODEL_FINAL_NAME
        tags_final = target_dir / TAGS_FINAL_NAME
        model_tmp = target_dir / f"{MODEL_FINAL_NAME}.part"
        tags_tmp = target_dir / f"{TAGS_FINAL_NAME}.part"
        try:
            def model_progress(fraction: float) -> None:
                self._set_progress(
                    state="downloading",
                    percent=round(min(96.0, max(0.0, fraction * 96.0)), 1),
                    message=f"正在下载 WD14 手机同款模型 {fraction * 100:.0f}%",
                    received=int(fraction * MODEL_BYTES),
                    total=MODEL_BYTES,
                )

            self._download_from_sources(MODEL_SOURCES, model_tmp, MODEL_BYTES, model_progress)
            patch_model_file(model_tmp)
            os.replace(model_tmp, model_final)

            def tags_progress(fraction: float) -> None:
                self._set_progress(
                    state="downloading",
                    percent=round(96.0 + min(4.0, max(0.0, fraction * 4.0)), 1),
                    message=f"正在下载中文标签表 {fraction * 100:.0f}%",
                    received=int(fraction * TAGS_BYTES),
                    total=TAGS_BYTES,
                )

            self._download_from_sources(TAGS_SOURCES, tags_tmp, TAGS_BYTES, tags_progress)
            os.replace(tags_tmp, tags_final)
            self._set_progress(
                state="ready",
                percent=100.0,
                message="模型安装完成，本机可完全离线识别",
                error=None,
                received=MODEL_BYTES,
                total=MODEL_BYTES,
            )
        except Exception as exc:  # noqa: BLE001
            log.exception("model install failed")
            for partial in (model_tmp, tags_tmp):
                try:
                    if partial.exists():
                        partial.unlink()
                except OSError:
                    pass
            self._set_progress(
                state="error",
                percent=0.0,
                message="模型下载失败",
                error=str(exc),
            )

    def _download_from_sources(
        self,
        sources: list[str],
        destination: Path,
        expected_bytes: int,
        progress: Callable[[float], None],
    ) -> None:
        errors: list[str] = []
        for source in sources:
            try:
                self._download_file(source, destination, expected_bytes, progress)
                return
            except Exception as exc:  # noqa: BLE001
                errors.append(f"{source}: {exc}")
                try:
                    if destination.exists():
                        destination.unlink()
                except OSError:
                    pass
        raise ModelInstallError("；".join(errors) if errors else "没有可用的模型下载地址")

    def _download_file(
        self,
        url: str,
        destination: Path,
        expected_bytes: int,
        progress: Callable[[float], None],
    ) -> None:
        request = urllib.request.Request(
            url,
            headers={"User-Agent": "AvesAIDesktop/1.0 (+https://github.com/M-Sheng/aves-ai)"},
        )
        started = time.time()
        with urllib.request.urlopen(request, timeout=self.open_timeout) as response:
            total = expected_bytes
            header_length = response.headers.get("Content-Length")
            if header_length and header_length.isdigit():
                total = int(header_length)
            if total and total != expected_bytes:
                # Mirror metadata can be stale; still download and verify byte count below.
                total = expected_bytes
            received = 0
            last_report = 0.0
            with destination.open("wb") as handle:
                while True:
                    chunk = response.read(1024 * 1024)
                    if not chunk:
                        break
                    handle.write(chunk)
                    received += len(chunk)
                    now = time.time()
                    if now - last_report >= 0.12:
                        progress(min(1.0, received / expected_bytes))
                        last_report = now
            progress(1.0)
        actual = destination.stat().st_size
        if actual != expected_bytes:
            raise ModelInstallError(
                f"下载文件大小不正确：期望 {expected_bytes} 字节，实际 {actual} 字节"
            )
        elapsed = time.time() - started
        log.info("downloaded %s (%d bytes in %.1fs)", destination.name, actual, elapsed)


__all__ = [
    "MODEL_BYTES",
    "MODEL_FINAL_NAME",
    "RAW_MODEL_NAME",
    "TAGS_BYTES",
    "TAGS_FINAL_NAME",
    "ModelInstallError",
    "ModelManager",
    "patch_model_file",
    "prepare_model_copy",
]
