"""Background batch classification job with progress, ETA and instant stop."""

from __future__ import annotations

import concurrent.futures
import logging
import threading
import time
from pathlib import Path
from typing import TYPE_CHECKING

from PIL import Image

from .tagger import INPUT_SHAPE_LABEL, preprocess_image

if TYPE_CHECKING:
    from .app import DesktopApp

log = logging.getLogger("aves_desktop.job")


def _load_preprocessed(path_text: str) -> tuple:
    try:
        with Image.open(Path(path_text)) as image:
            return preprocess_image(image), None
    except Exception as exc:  # noqa: BLE001
        return None, str(exc)


class TaggingJob:
    """Only one classification run can be active at a time."""

    def __init__(self, app: "DesktopApp") -> None:
        self.app = app
        self._lock = threading.RLock()
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self._state = "idle"
        self._library_id: int | None = None
        self._total = 0
        self._done = 0
        self._saved = 0
        self._character_hits = 0
        self._empty = 0
        self._failed = 0
        self._current_file = ""
        self._batch_size = 8
        self._model = INPUT_SHAPE_LABEL
        self._started_at: float | None = None
        self._finished_at: float | None = None
        self._message = "等待开始"
        self._error: str | None = None

    @property
    def running(self) -> bool:
        with self._lock:
            return self._state in ("running", "stopping")

    def snapshot(self) -> dict:
        with self._lock:
            if self._started_at is not None:
                end = self._finished_at if self._finished_at is not None else time.time()
                elapsed = max(0.0, end - self._started_at)
            else:
                elapsed = 0.0
            speed = (self._done / elapsed) if elapsed > 0 and self._done > 0 else 0.0
            remaining = max(0, self._total - self._done)
            eta = (remaining / speed) if speed > 0 and remaining > 0 else 0.0
            return {
                "state": self._state,
                "library_id": self._library_id,
                "total": self._total,
                "done": self._done,
                "saved": self._saved,
                "character_hits": self._character_hits,
                "empty": self._empty,
                "failed": self._failed,
                "current_file": self._current_file,
                "batch_size": self._batch_size,
                "model": self._model,
                "started_at": self._started_at,
                "finished_at": self._finished_at,
                "elapsed": round(elapsed, 2),
                "speed": round(speed, 2),
                "eta": round(eta, 2) if eta else 0.0,
                "message": self._message,
                "error": self._error,
            }

    def start(self, library_id: int) -> dict:
        with self._lock:
            if self._state in ("running", "stopping"):
                raise RuntimeError("已有识别任务正在运行")
            settings = self.app.store.get_settings()
            images = self.app.store.images_for_job(
                library_id, skip_tagged=bool(settings.get("skip_tagged", True))
            )
            self._stop.clear()
            self._library_id = int(library_id)
            self._total = len(images)
            self._done = 0
            self._saved = 0
            self._character_hits = 0
            self._empty = 0
            self._failed = 0
            self._current_file = ""
            self._batch_size = int(settings.get("batch_size", 8))
            self._model = INPUT_SHAPE_LABEL
            self._started_at = time.time()
            self._finished_at = None
            self._error = None
            self._message = "正在准备本机模型…"
            self._state = "running"
            self._thread = threading.Thread(
                target=self._worker,
                args=(images,),
                name="aves-tagging-job",
                daemon=True,
            )
            self._thread.start()
        return self.snapshot()

    def request_stop(self) -> dict:
        with self._lock:
            if self._state == "running":
                self._state = "stopping"
                self._message = "当前批次完成后停止…"
            self._stop.set()
        return self.snapshot()

    def _set(self, **values) -> None:
        with self._lock:
            for key, value in values.items():
                setattr(self, f"_{key}", value)

    def _finish(self, state: str, message: str, error: str | None = None) -> None:
        with self._lock:
            self._state = state
            self._message = message
            self._error = error
            self._finished_at = time.time()

    def _worker(self, images: list[dict]) -> None:
        settings = self.app.store.get_settings()
        batch_size = max(1, min(32, int(settings.get("batch_size", 8))))
        threads = max(1, int(settings.get("max_threads", 8)))
        character_threshold = float(settings.get("character_threshold", 0.7))
        general_threshold = float(settings.get("general_threshold", 0.35))
        max_characters = int(settings.get("max_characters", 3))
        max_general_tags = int(settings.get("max_general_tags", 25))
        only_characters = bool(settings.get("only_characters", False))

        if not images:
            self._finish("done", "没有需要识别的图片")
            return

        try:
            tagger = self.app.ensure_tagger(threads)
            self._set(message="正在本机识别二次元美图…")
            decode_workers = max(1, min(4, threads, batch_size))
            with concurrent.futures.ThreadPoolExecutor(
                max_workers=decode_workers, thread_name_prefix="aves-decode"
            ) as pool:
                for start in range(0, len(images), batch_size):
                    if self._stop.is_set():
                        break
                    slice_rows = images[start : start + batch_size]
                    self._set(current_file=slice_rows[-1]["name"])
                    batch_started = time.perf_counter()
                    results = list(pool.map(_load_preprocessed, [row["path"] for row in slice_rows]))

                    valid_arrays: list = []
                    valid_rows: list[dict] = []
                    failed_rows: list[tuple[dict, str]] = []
                    for row, (array, error) in zip(slice_rows, results):
                        if array is None:
                            failed_rows.append((row, error or "无法读取图片"))
                        else:
                            valid_rows.append(row)
                            valid_arrays.append(array)

                    for row, error in failed_rows:
                        self.app.store.mark_image_error(row["id"], error)
                    self._set(failed=self._failed + len(failed_rows))

                    if valid_arrays:
                        import numpy as np

                        batch_tensor = np.stack(valid_arrays, axis=0)
                        raw_scores, infer_ms = tagger.infer_arrays(batch_tensor)
                        batch_elapsed_ms = (time.perf_counter() - batch_started) * 1000.0
                        per_image_ms = batch_elapsed_ms / max(1, len(valid_rows))
                        saved_now = 0
                        char_hits_now = 0
                        empty_now = 0
                        for row, score_row in zip(valid_rows, raw_scores):
                            parsed = tagger.parse_scores(
                                score_row,
                                threshold=general_threshold,
                                character_threshold=character_threshold,
                                review_threshold=0.5,
                                max_characters=max_characters,
                                max_general_tags=max_general_tags,
                                include_general=not only_characters,
                            )
                            self.app.store.apply_result(
                                int(row["id"]),
                                parsed,
                                per_image_ms,
                                only_characters=only_characters,
                            )
                            has_characters = bool(parsed["characters"])
                            has_any = has_characters or bool(parsed["review_characters"])
                            if not only_characters:
                                has_any = has_any or bool(
                                    parsed["general"] or parsed["series"] or parsed["rating"]
                                )
                            if has_characters:
                                char_hits_now += 1
                            if has_any:
                                saved_now += 1
                            else:
                                empty_now += 1
                        log.debug(
                            "batch of %d finished in %.1f ms (infer %.1f ms)",
                            len(valid_rows),
                            batch_elapsed_ms,
                            infer_ms,
                        )
                        self._set(
                            saved=self._saved + saved_now,
                            character_hits=self._character_hits + char_hits_now,
                            empty=self._empty + empty_now,
                        )

                    self._set(done=self._done + len(slice_rows))
                    if self._stop.is_set():
                        break

            if self._stop.is_set():
                self._finish(
                    "cancelled",
                    f"已停止，保留已完成的 {self._saved} 张分类结果",
                )
            else:
                self._finish(
                    "done",
                    f"识别完成：{self._saved} 张已分类，{self._character_hits} 张识别人物",
                )
        except Exception as exc:  # noqa: BLE001
            log.exception("tagging job failed")
            self._finish("error", "识别任务失败", str(exc))


__all__ = ["TaggingJob"]
