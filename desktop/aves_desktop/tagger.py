"""WD14 ConvNeXt v3 QUInt8 (256px) inference for the standalone desktop app."""

from __future__ import annotations

import csv
import logging
import os
import re
import threading
import time
from pathlib import Path
from typing import Sequence

import numpy as np
import onnxruntime as ort
from PIL import Image, ImageOps

from .translations import Translations, prettify, split_suffix

log = logging.getLogger("aves_desktop.tagger")

INPUT_SIZE = 256
CATEGORY_CHARACTER = 4
CATEGORY_RATING = 9
MODEL_SIZE = 256
INPUT_SHAPE_LABEL = "WD14 ConvNeXt v3 QUInt8"

_RATING_LABELS = {
    "explicit": "R18",
    "questionable": "敏感",
    "sensitive": "轻微",
}


class TaggerError(RuntimeError):
    """Raised when the local model cannot be loaded or run."""


def preprocess_image(image: Image.Image) -> np.ndarray:
    """Convert a PIL image to the phone model's 256px BGR float32 NHWC tensor."""
    try:
        image = ImageOps.exif_transpose(image)
    except Exception:  # noqa: BLE001 - malformed EXIF should not kill inference
        pass

    if image.mode in ("RGBA", "LA") or "transparency" in image.info:
        rgba = image.convert("RGBA")
        background = Image.new("RGBA", rgba.size, (255, 255, 255, 255))
        background.alpha_composite(rgba)
        rgb = background.convert("RGB")
    else:
        rgb = image.convert("RGB")

    width, height = rgb.size
    if width <= 0 or height <= 0:
        raise ValueError("图片尺寸无效")
    scale = min(INPUT_SIZE / width, INPUT_SIZE / height)
    new_width = max(1, round(width * scale))
    new_height = max(1, round(height * scale))
    resized = rgb.resize((new_width, new_height), Image.Resampling.LANCZOS)
    square = Image.new("RGB", (INPUT_SIZE, INPUT_SIZE), (255, 255, 255))
    square.paste(resized, ((INPUT_SIZE - new_width) // 2, (INPUT_SIZE - new_height) // 2))
    array = np.asarray(square, dtype=np.float32)[:, :, ::-1]
    return np.ascontiguousarray(array)


class Wd14Tagger:
    """Owns one ONNX Runtime session and converts raw scores to structured tags."""

    def __init__(
        self,
        model_path: Path | str,
        tags_path: Path | str,
        *,
        threads: int = 8,
        provider: str = "cpu",
        translations: Translations | None = None,
    ) -> None:
        self.model_path = Path(model_path)
        self.tags_path = Path(tags_path)
        self.threads = max(1, int(threads))
        self.requested_provider = (provider or "cpu").lower()
        self.translations = translations or Translations()
        self._lock = threading.RLock()
        self.session: ort.InferenceSession | None = None
        self.input_name = ""
        self.backend = "CPU"
        self.tags: list[str] = []
        self.categories: list[int] = []
        self.character_indices: list[int] = []
        self.rating_indices: list[int] = []
        self.general_indices: list[int] = []

    @property
    def loaded(self) -> bool:
        return self.session is not None

    @property
    def tag_count(self) -> int:
        return len(self.tags)

    def load(self, *, warmup: bool = True) -> "Wd14Tagger":
        with self._lock:
            if self.session is not None:
                return self
            if not self.model_path.exists():
                raise TaggerError(f"找不到模型：{self.model_path}")
            if not self.tags_path.exists():
                raise TaggerError(f"找不到标签表：{self.tags_path}")

            tags: list[str] = []
            categories: list[int] = []
            with self.tags_path.open("r", encoding="utf-8-sig", newline="") as handle:
                reader = csv.DictReader(handle)
                for row in reader:
                    name = (row.get("name") or "").strip()
                    if not name:
                        continue
                    tags.append(name)
                    categories.append(int((row.get("category") or "0").strip()))
            if not tags:
                raise TaggerError("标签表为空，模型文件可能不完整")

            options = ort.SessionOptions()
            options.intra_op_num_threads = self.threads
            options.inter_op_num_threads = 1
            options.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
            options.log_severity_level = 3
            try:
                options.execution_mode = ort.ExecutionMode.ORT_SEQUENTIAL
            except Exception:  # noqa: BLE001
                pass

            available = set(ort.get_available_providers())
            providers = ["CPUExecutionProvider"]
            backend = "CPU"
            if self.requested_provider in ("dml", "directml") and "DmlExecutionProvider" in available:
                providers = ["DmlExecutionProvider", "CPUExecutionProvider"]
                backend = "DirectML"
            elif self.requested_provider == "cuda" and "CUDAExecutionProvider" in available:
                providers = ["CUDAExecutionProvider", "CPUExecutionProvider"]
                backend = "CUDA"

            session = ort.InferenceSession(
                str(self.model_path),
                sess_options=options,
                providers=providers,
            )
            self.session = session
            self.input_name = session.get_inputs()[0].name
            self.backend = backend
            self.tags = tags
            self.categories = categories
            self.character_indices = [i for i, c in enumerate(categories) if c == CATEGORY_CHARACTER]
            self.rating_indices = [i for i, c in enumerate(categories) if c == CATEGORY_RATING]
            self.general_indices = [
                i for i, c in enumerate(categories) if c not in (CATEGORY_CHARACTER, CATEGORY_RATING)
            ]
            if warmup:
                self.infer_arrays(np.full((1, INPUT_SIZE, INPUT_SIZE, 3), 255, dtype=np.float32))
            log.info(
                "WD14 loaded: tags=%d backend=%s input=%s",
                len(tags),
                backend,
                session.get_inputs()[0].shape,
            )
            return self

    def close(self) -> None:
        with self._lock:
            session = self.session
            self.session = None
            if session is not None:
                try:
                    session = None
                except Exception:  # noqa: BLE001
                    pass

    def infer_arrays(self, batch: np.ndarray) -> tuple[np.ndarray, float]:
        """Run one batch of preprocessed ``(N, 256, 256, 3)`` float arrays."""
        with self._lock:
            if self.session is None:
                raise TaggerError("模型尚未加载")
            if batch.ndim != 4 or batch.shape[1:] != (INPUT_SIZE, INPUT_SIZE, 3):
                raise ValueError(f"输入形状不正确：{batch.shape}")
            started = time.perf_counter()
            output = self.session.run(None, {self.input_name: np.ascontiguousarray(batch, dtype=np.float32)})
            elapsed_ms = (time.perf_counter() - started) * 1000.0
            scores = np.asarray(output[0], dtype=np.float32)
            if scores.ndim == 1:
                scores = scores[None, :]
            if scores.shape[1] != len(self.tags):
                raise TaggerError(
                    f"模型输出 {scores.shape[1]} 个分数，与标签表 {len(self.tags)} 个不一致"
                )
            return scores, elapsed_ms

    def infer_batch(self, images: Sequence[Image.Image]) -> tuple[np.ndarray, float]:
        arrays = np.stack([preprocess_image(image) for image in images], axis=0)
        return self.infer_arrays(arrays)

    def parse_scores(
        self,
        scores: np.ndarray,
        *,
        threshold: float = 0.35,
        character_threshold: float = 0.7,
        review_threshold: float = 0.5,
        max_characters: int = 3,
        max_general_tags: int = 25,
        include_general: bool = True,
        translations: Translations | None = None,
    ) -> dict:
        """Turn one score vector into characters, review candidates, series, rating and tags."""
        tr = translations or self.translations
        score_vec = np.asarray(scores, dtype=np.float32).reshape(-1)
        if score_vec.shape[0] != len(self.tags):
            raise ValueError("分数数量与标签表不一致")

        character_threshold = max(float(review_threshold), float(character_threshold))
        max_characters = max(1, int(max_characters))

        char_candidates: list[tuple[float, int, str]] = []
        for index in self.character_indices:
            score = float(score_vec[index])
            if score >= review_threshold:
                char_candidates.append((score, index, self.tags[index]))
        char_candidates.sort(key=lambda item: item[0], reverse=True)

        characters: list[dict] = []
        selected_names: set[str] = set()
        for score, _index, raw_key in char_candidates:
            if score < character_threshold:
                break
            name = prettify(raw_key)
            lowered = name.lower()
            if not name or lowered in selected_names:
                continue
            selected_names.add(lowered)
            characters.append(
                {
                    "name": name,
                    "name_zh": tr.character_zh(name),
                    "score": round(score, 4),
                    "raw_key": raw_key,
                }
            )
            if len(characters) >= max_characters:
                break

        review_characters: list[dict] = []
        seen_review: set[str] = set()
        for score, _index, raw_key in char_candidates:
            if score >= character_threshold:
                continue
            name = prettify(raw_key)
            lowered = name.lower()
            if not name or lowered in selected_names or lowered in seen_review:
                continue
            seen_review.add(lowered)
            review_characters.append(
                {
                    "name": name,
                    "name_zh": tr.character_zh(name),
                    "score": round(score, 4),
                    "raw_key": raw_key,
                }
            )
            if len(review_characters) >= 3:
                break

        series: list[dict] = []
        seen_series: set[str] = set()
        for char in characters:
            _base, raw_series = split_suffix(char["raw_key"])
            if not raw_series:
                continue
            series_name = prettify(raw_series)
            lowered = series_name.lower()
            if not series_name or lowered in seen_series:
                continue
            seen_series.add(lowered)
            series.append(
                {
                    "name": series_name,
                    "name_zh": tr.series_zh(raw_series),
                    "score": char["score"],
                    "raw_key": raw_series,
                }
            )

        rating: dict | None = None
        best_rating = ("", 0.0)
        for index in self.rating_indices:
            value = float(score_vec[index])
            if value > best_rating[1]:
                best_rating = (self.tags[index], value)
        if best_rating[0] and best_rating[1] >= 0.5:
            label = _RATING_LABELS.get(best_rating[0])
            if label:
                rating = {"name": label, "name_zh": label, "score": round(best_rating[1], 4), "raw_key": best_rating[0]}

        general: list[dict] = []
        if include_general:
            raw_general: list[tuple[float, str]] = []
            for index in self.general_indices:
                score = float(score_vec[index])
                if score >= threshold:
                    raw_general.append((score, self.tags[index]))
            raw_general.sort(key=lambda item: item[0], reverse=True)
            seen_general: set[str] = set()
            for score, raw_key in raw_general:
                name = prettify(raw_key)
                if not name or name.lower() in seen_general:
                    continue
                seen_general.add(name.lower())
                general.append(
                    {
                        "name": name,
                        "name_zh": tr.general_zh(raw_key),
                        "score": round(score, 4),
                        "raw_key": raw_key,
                    }
                )
                if len(general) >= max_general_tags:
                    break

        return {
            "characters": characters,
            "review_characters": review_characters,
            "series": series,
            "rating": rating,
            "general": general,
            "needs_review": bool(review_characters),
        }


__all__ = [
    "INPUT_SIZE",
    "MODEL_SIZE",
    "INPUT_SHAPE_LABEL",
    "TaggerError",
    "Wd14Tagger",
    "preprocess_image",
]
