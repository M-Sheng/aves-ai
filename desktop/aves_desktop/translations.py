"""Character/general tag translations and shared display helpers."""

from __future__ import annotations

import json
import re
import unicodedata
from pathlib import Path

_SUFFIX_RE = re.compile(r"\s*[（(]([^()（）]*)[)）]\s*$")
_MANUAL_KIND_RE = re.compile(
    r"^(角色|人物|character|作品|系列|series|分级|rating)\s*[|｜:：]\s*(.+)$", re.I
)
_CJK_RE = re.compile(r"[\u3400-\u9fff\uf900-\ufaff]")


def squeeze(text: str) -> str:
    """Lowercase/NFKC squash used to match series names."""
    return "".join(
        ch for ch in unicodedata.normalize("NFKC", text).lower() if ch.isalnum()
    )


def split_suffix(key: str) -> tuple[str, str]:
    """Split ``name_(series)`` into ``(name, series)``."""
    match = _SUFFIX_RE.search(key)
    if not match:
        return key.strip(), ""
    base = key[: match.start()].rstrip().rstrip("_").strip()
    return base, match.group(1).strip()


def prettify(key: str) -> str:
    """Port of the phone app's WD14 key prettifier."""
    base, _series = split_suffix(key)
    words = [word for word in base.replace("_", " ").strip().split() if word]
    rendered: list[str] = []
    for word in words:
        if len(word) <= 2 or not word.isascii() or not word.isalpha():
            rendered.append(word)
        else:
            rendered.append(word[0].upper() + word[1:].lower())
    return " ".join(rendered)


def has_cjk(text: str) -> bool:
    return bool(_CJK_RE.search(text))


class Translations:
    """Chinese/English lookup tables shared by inference and manual tag editing."""

    def __init__(self, path: Path | str | None = None) -> None:
        self.path = (
            Path(path)
            if path
            else Path(__file__).resolve().parent / "data" / "character_zh.json"
        )
        raw = json.loads(self.path.read_text(encoding="utf-8"))
        self.character_en_to_zh: dict[str, str] = raw.get("character_en_to_zh", {})
        self.character_zh_to_en: dict[str, str] = raw.get("character_zh_to_en", {})
        self.general_raw_to_zh: dict[str, str] = raw.get("general_raw_to_zh", {})
        self.general_zh_to_en: dict[str, str] = raw.get("general_zh_to_en", {})
        self.series_squeezed_to_zh: dict[str, str] = raw.get(
            "series_squeezed_to_zh", {}
        )
        self._character_en_lower = {k.lower(): k for k in self.character_en_to_zh}
        self._character_zh_lower = {k.lower(): v for k, v in self.character_zh_to_en.items()}
        self._general_zh_lower = {k.lower(): v for k, v in self.general_zh_to_en.items()}

    def character_zh(self, name: str) -> str | None:
        if not name:
            return None
        exact = self.character_en_to_zh.get(name)
        if exact:
            return exact
        base, _ = split_suffix(name)
        return self.character_en_to_zh.get(base)

    def canonical_character(self, text: str) -> tuple[str, str | None]:
        """Return ``(canonical English display name, Chinese name or None)``."""
        value = text.strip()
        if not value:
            return value, None
        lowered = value.lower()
        if lowered in self._character_zh_lower:
            english_display = self._character_zh_lower[lowered]
            canonical = self._character_en_lower.get(english_display.lower(), english_display)
            return canonical, self.character_zh(canonical) or value
        if lowered in self._character_en_lower:
            canonical = self._character_en_lower[lowered]
            return canonical, self.character_zh(canonical)
        return value, self.character_zh(value)

    def general_zh(self, raw_key: str) -> str | None:
        return self.general_raw_to_zh.get(raw_key)

    def series_zh(self, raw_series_key: str) -> str | None:
        if not raw_series_key:
            return None
        direct = self.series_squeezed_to_zh.get(raw_series_key)
        if direct:
            return direct
        return self.series_squeezed_to_zh.get(squeeze(raw_series_key))

    def parse_manual(self, raw_text: str) -> tuple[str, str, str | None]:
        """Parse one manually entered tag into ``(kind, canonical name, Chinese display)``."""
        value = raw_text.strip()
        if not value:
            raise ValueError("标签名不能为空")
        if any(ch in value for ch in ("\n", "\r", ";")):
            raise ValueError("一个标签里不能包含分号或换行")
        match = _MANUAL_KIND_RE.match(value)
        if match:
            prefix = match.group(1).lower()
            leaf = match.group(2).strip()
            if prefix in ("角色", "人物", "character"):
                canonical, zh = self.canonical_character(leaf)
                return "character", canonical, zh
            if prefix in ("作品", "系列", "series"):
                return "series", leaf, leaf
            return "rating", leaf, leaf

        lowered = value.lower()
        if lowered in self._general_zh_lower:
            raw = self._general_zh_lower[lowered]
            return "general", prettify(raw), self.general_raw_to_zh.get(raw, value)
        if value in self.general_raw_to_zh:
            return "general", prettify(value), self.general_raw_to_zh[value]
        if lowered in self._character_zh_lower:
            english_display = self._character_zh_lower[lowered]
            canonical = self._character_en_lower.get(english_display.lower(), english_display)
            return "character", canonical, self.character_zh(canonical) or value
        return "general", value, value if has_cjk(value) else None


__all__ = ["Translations", "has_cjk", "prettify", "split_suffix", "squeeze"]
