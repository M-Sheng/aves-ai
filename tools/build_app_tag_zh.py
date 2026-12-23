#!/usr/bin/env python3
"""Generate the compact Chinese character-name table bundled with Aves.

The service-side ``tag_zh.json`` contains aliases, series metadata and all
categories. The phone only needs a two-way map for the unambiguous character
display names it stores as ``角色|<English name>`` tags.

Ambiguous English or Chinese names are deliberately omitted. Guessing there
would silently show the wrong character for a valid tag.
"""

from __future__ import annotations

import json
import sys
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))

from albumcat.types import prettify  # noqa: E402

SOURCE = ROOT / "src" / "albumcat" / "data" / "tag_zh.json"
OUTPUT = ROOT / "aves" / "lib" / "model" / "ai_tag_zh.g.dart"
OUTPUT_SERIES = ROOT / "aves" / "lib" / "model" / "ai_character_series.g.dart"

# Broad source groups used by the experimental build's character filter. The
# raw `s` field has many spelling variants (`Fate/stay_night`, `Fate/Extra`...),
# so fold them into categories a user can reasonably pick.
SERIES_GROUPS = (
    ("东方Project", ("东方", "touhou")),
    ("原神", ("原神", "genshin")),
    ("蔚蓝档案", ("蔚蓝档案", "blue_archive", "blue archive")),
    ("Fate", ("fate",)),
    ("VOCALOID", ("vocaloid", "初音")),
    ("崩坏3", ("崩坏", "honkai")),
    ("明日方舟", ("明日方舟", "arknights")),
    ("赛马娘", ("赛马娘", "umamusume")),
    ("偶像大师", ("偶像大师", "idolmaster")),
    ("Love Live!", ("love_live", "love live")),
    ("舰队Collection", ("舰队collection", "舰队收藏", "kancolle")),
    ("碧蓝航线", ("碧蓝航线", "azur_lane", "azur lane")),
    ("hololive", ("hololive",)),
    ("宝可梦", ("宝可梦", "pokemon", "pokémon")),
    ("少女前线", ("少女前线", "girls_frontline", "girls' frontline")),
    ("碧蓝幻想", ("碧蓝幻想", "granblue")),
    ("公主连结", ("公主连结", "princess_connect", "princess connect")),
)
SERIES_OTHER = "其他"

# ``prettify`` folds alternate costume/PC-98 tags onto the same base English
# label. Prefer the standard character name for ambiguous pairs users are most
# likely to encounter.
CURATED_ENGLISH_TO_CHINESE = {
    "Alice Margatroid": "爱丽丝·玛格特罗伊德",
    "Himemushi Momoyo": "姬虫百百世",
}


def dart_map(name: str, mapping: dict[str, str]) -> list[str]:
    lines = [f"const Map<String, String> {name} = <String, String>{{"]
    for key in sorted(mapping, key=lambda value: (value.casefold(), value)):
        encoded_key = json.dumps(key, ensure_ascii=False)
        encoded_value = json.dumps(mapping[key], ensure_ascii=False)
        lines.append(f"  {encoded_key}: {encoded_value},")
    lines.append("};")
    return lines


def broad_series(raw: str) -> str:
    value = raw.strip()
    lowered = value.casefold()
    for label, needles in SERIES_GROUPS:
        if any(needle in lowered for needle in needles):
            return label
    return SERIES_OTHER


def chosen_series(groups: set[str]) -> list[str]:
    # Costume/variant tags such as `hatsune_miku_(append)` collapse onto the
    # same display name as the character's canonical `(vocaloid)` tag. Keep
    # the known source groups and only fall back to `其他` when none is known,
    # otherwise almost every character would also match the `其他` filter.
    known = sorted(group for group in groups if group != SERIES_OTHER)
    return known or [SERIES_OTHER]


def dart_list_map(name: str, mapping: dict[str, list[str]]) -> list[str]:
    lines = [f"const Map<String, List<String>> {name} = <String, List<String>>{{"]
    for key in sorted(mapping, key=lambda value: (value.casefold(), value)):
        encoded_key = json.dumps(key, ensure_ascii=False)
        encoded_values = ", ".join(
            json.dumps(value, ensure_ascii=False) for value in mapping[key]
        )
        lines.append(f"  {encoded_key}: [{encoded_values}],")
    lines.append("};")
    return lines


def main() -> int:
    data = json.loads(SOURCE.read_text(encoding="utf-8"))
    english_candidates: dict[str, set[str]] = defaultdict(set)
    chinese_candidates: dict[str, set[str]] = defaultdict(set)
    series_candidates: dict[str, set[str]] = defaultdict(set)

    for key, entry in data.get("tags", {}).items():
        if entry.get("k") != "c":
            continue
        english = prettify(key)
        series = (entry.get("s") or "").strip()
        if series:
            series_candidates[english].add(broad_series(series))
        chinese = (entry.get("n") or "").strip()
        if not chinese:
            continue
        english_candidates[english].add(chinese)
        chinese_candidates[chinese].add(english)

    english_to_chinese = {
        english: next(iter(chinese))
        for english, chinese in english_candidates.items()
        if len(chinese) == 1
    }
    english_to_chinese.update(CURATED_ENGLISH_TO_CHINESE)
    chinese_to_english = {
        chinese: next(iter(english))
        for chinese, english in chinese_candidates.items()
        if len(english) == 1
    }
    chinese_to_english.update(
        {chinese: english for english, chinese in CURATED_ENGLISH_TO_CHINESE.items()}
    )

    lines = [
        "// GENERATED by tools/build_app_tag_zh.py. DO NOT EDIT BY HAND.",
        "// ignore_for_file: prefer_single_quotes",
        "// English display name -> unambiguous Chinese character name.",
        "",
        *dart_map("aiCharacterTagZh", english_to_chinese),
        "",
        "// Chinese character name -> unambiguous English display name.",
        "",
        *dart_map("aiCharacterTagEnglish", chinese_to_english),
        "",
    ]
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    OUTPUT.write_text("\n".join(lines), encoding="utf-8", newline="\n")

    series_lines = [
        "// GENERATED by tools/build_app_tag_zh.py. DO NOT EDIT BY HAND.",
        "// ignore_for_file: prefer_single_quotes",
        "// English display name -> broad source groups it appears in.",
        "",
        *dart_list_map(
            "aiCharacterSeries",
            {english: chosen_series(groups) for english, groups in series_candidates.items()},
        ),
        "",
    ]
    OUTPUT_SERIES.write_text("\n".join(series_lines), encoding="utf-8", newline="\n")
    print(
        f"wrote {OUTPUT.relative_to(ROOT)}: "
        f"{len(english_to_chinese)} English keys, "
        f"{len(chinese_to_english)} Chinese keys; "
        f"skipped {len(english_candidates) - len(english_to_chinese)} ambiguous English names; "
        f"wrote {OUTPUT_SERIES.relative_to(ROOT)}: "
        f"{len(series_candidates)} character series"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
