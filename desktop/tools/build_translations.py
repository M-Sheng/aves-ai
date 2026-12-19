"""Regenerate aves_desktop/data/character_zh.json from the app's curated tables."""

from __future__ import annotations

import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DART = ROOT / "aves" / "lib" / "model" / "ai_tag_zh.g.dart"
OLD_JSON = ROOT / "src" / "albumcat" / "data" / "tag_zh.json"
OUT = ROOT / "desktop" / "aves_desktop" / "data" / "character_zh.json"


def parse_dart_map(text: str, name: str) -> dict[str, str]:
    match = re.search(rf"const Map<String, String> {name} = <String, String>\{{(.*?)\n\}};", text, re.S)
    if not match:
        raise SystemExit(f"map not found: {name}")
    result: dict[str, str] = {}
    pattern = r'^\s*("(?:\\.|[^"\\])*")\s*:\s*("(?:\\.|[^"\\])*")\s*,?\s*$'
    for qk, qv in re.findall(pattern, match.group(1), re.M):
        result[json.loads(qk)] = json.loads(qv)
    return result


def main() -> int:
    dart = DART.read_text(encoding="utf-8")
    old = json.loads(OLD_JSON.read_text(encoding="utf-8"))
    general_raw_to_zh: dict[str, str] = {}
    general_zh_to_en: dict[str, str] = {}
    ambiguous: set[str] = set()
    for raw, info in old.get("tags", {}).items():
        if info.get("k") != "g":
            continue
        zh = info.get("n", "").strip()
        if not zh:
            continue
        general_raw_to_zh[raw] = zh
        if zh in general_zh_to_en and general_zh_to_en[zh].lower() != raw.lower():
            ambiguous.add(zh)
        else:
            general_zh_to_en[zh] = raw
    for zh in ambiguous:
        general_zh_to_en.pop(zh, None)
    series = {
        key: info["n"]
        for key, info in old.get("series", {}).items()
        if isinstance(info, dict) and info.get("n")
    }
    payload = {
        "character_en_to_zh": parse_dart_map(dart, "aiCharacterTagZh"),
        "character_zh_to_en": parse_dart_map(dart, "aiCharacterTagEnglish"),
        "general_raw_to_zh": general_raw_to_zh,
        "general_zh_to_en": general_zh_to_en,
        "series_squeezed_to_zh": series,
    }
    OUT.write_text(json.dumps(payload, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    print(f"wrote {OUT} ({OUT.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
