"""SQLite library, classification result and tag storage for the PC edition."""

from __future__ import annotations

import json
import os
import re
import sqlite3
import threading
import time
from pathlib import Path
from typing import Iterable, Sequence

from .translations import Translations

_TAG_SPLIT_RE = re.compile(r"[,，;；\n]+")


def default_settings() -> dict:
    cpu = os.cpu_count() or 4
    return {
        "display_language": "zh",
        "batch_size": 8,
        "max_threads": min(8, max(1, cpu)),
        "general_threshold": 0.35,
        "character_threshold": 0.7,
        "max_characters": 3,
        "max_general_tags": 25,
        "include_general": True,
        "only_characters": False,
        "skip_tagged": True,
    }


class LibraryStore:
    """Thread-safe wrapper around one SQLite connection, caches and tag edits."""

    def __init__(
        self,
        db_path: Path | str,
        thumbs_dir: Path | str,
        previews_dir: Path | str,
        translations: Translations | None = None,
    ) -> None:
        self.db_path = Path(db_path)
        self.thumbs_dir = Path(thumbs_dir)
        self.previews_dir = Path(previews_dir)
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self.thumbs_dir.mkdir(parents=True, exist_ok=True)
        self.previews_dir.mkdir(parents=True, exist_ok=True)
        self.translations = translations or Translations()
        self._lock = threading.RLock()
        self.conn = sqlite3.connect(str(self.db_path), check_same_thread=False, timeout=30)
        self.conn.row_factory = sqlite3.Row
        self.conn.execute("PRAGMA foreign_keys = ON")
        self.conn.execute("PRAGMA journal_mode = WAL")
        self.conn.execute("PRAGMA synchronous = NORMAL")
        self._init_schema()

    def _init_schema(self) -> None:
        with self._lock:
            self.conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS settings (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS libraries (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    path TEXT NOT NULL,
                    path_key TEXT NOT NULL UNIQUE,
                    name TEXT NOT NULL,
                    added_at REAL NOT NULL,
                    last_scan REAL
                );
                CREATE TABLE IF NOT EXISTS images (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    library_id INTEGER NOT NULL REFERENCES libraries(id) ON DELETE CASCADE,
                    path TEXT NOT NULL,
                    relative_path TEXT NOT NULL DEFAULT '',
                    name TEXT NOT NULL,
                    size INTEGER NOT NULL DEFAULT 0,
                    mtime REAL NOT NULL DEFAULT 0,
                    width INTEGER,
                    height INTEGER,
                    tagged_at REAL,
                    model TEXT,
                    elapsed_ms REAL,
                    error TEXT,
                    needs_review INTEGER NOT NULL DEFAULT 0,
                    UNIQUE(library_id, path)
                );
                CREATE INDEX IF NOT EXISTS idx_images_library ON images(library_id);
                CREATE INDEX IF NOT EXISTS idx_images_mtime ON images(library_id, mtime DESC);
                CREATE INDEX IF NOT EXISTS idx_images_tagged ON images(library_id, tagged_at);
                CREATE TABLE IF NOT EXISTS tags (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    image_id INTEGER NOT NULL REFERENCES images(id) ON DELETE CASCADE,
                    kind TEXT NOT NULL,
                    name TEXT NOT NULL,
                    name_zh TEXT,
                    score REAL,
                    source TEXT NOT NULL DEFAULT 'manual',
                    created_at REAL NOT NULL,
                    UNIQUE(image_id, kind, name)
                );
                CREATE INDEX IF NOT EXISTS idx_tags_image ON tags(image_id);
                CREATE INDEX IF NOT EXISTS idx_tags_kind_name ON tags(kind, name, image_id);
                """
            )
            self.conn.commit()

    def close(self) -> None:
        with self._lock:
            self.conn.close()

    # ------------------------------------------------------------------ settings
    def get_setting(self, key: str, default=None):
        with self._lock:
            row = self.conn.execute("SELECT value FROM settings WHERE key = ?", (key,)).fetchone()
        if row is None:
            return default
        try:
            return json.loads(row["value"])
        except Exception:  # noqa: BLE001
            return row["value"]

    def set_setting(self, key: str, value) -> None:
        with self._lock:
            self._set_setting_unlocked(key, value)
            self.conn.commit()

    def _set_setting_unlocked(self, key: str, value) -> None:
        self.conn.execute(
            "INSERT INTO settings(key, value) VALUES(?, ?) "
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            (key, json.dumps(value, ensure_ascii=False)),
        )

    def get_settings(self) -> dict:
        result = default_settings()
        for key in list(result):
            result[key] = self.get_setting(key, result[key])
        return result

    def update_settings(self, payload: dict) -> dict:
        current = default_settings()
        cpu = os.cpu_count() or 4
        updates: dict = {}
        for key, value in payload.items():
            if key == "display_language":
                updates[key] = "en" if str(value).lower() == "en" else "zh"
            elif key in ("include_general", "only_characters", "skip_tagged"):
                updates[key] = bool(value)
            elif key in ("batch_size", "max_threads", "max_characters", "max_general_tags"):
                number = int(value)
                if key == "batch_size":
                    number = max(1, min(32, number))
                elif key == "max_threads":
                    number = max(1, min(cpu, number))
                elif key == "max_characters":
                    number = max(1, min(10, number))
                else:
                    number = max(0, min(100, number))
                updates[key] = number
            elif key in ("general_threshold", "character_threshold"):
                number = float(value)
                if key == "general_threshold":
                    number = max(0.05, min(0.95, number))
                else:
                    number = max(0.5, min(0.99, number))
                updates[key] = round(number, 3)
        with self._lock:
            for key, value in updates.items():
                if key in current:
                    self._set_setting_unlocked(key, value)
            self.conn.commit()
        return self.get_settings()

    # ------------------------------------------------------------------ libraries
    @staticmethod
    def _library_dict(row: sqlite3.Row | dict) -> dict:
        keys = row.keys()
        return {
            "id": int(row["id"]),
            "path": row["path"],
            "name": row["name"],
            "added_at": row["added_at"],
            "last_scan": row["last_scan"],
            "image_count": int(row["image_count"]) if "image_count" in keys else 0,
            "tagged_count": int(row["tagged_count"]) if "tagged_count" in keys else 0,
        }

    def upsert_library(self, path: Path | str) -> dict:
        absolute = Path(path).resolve()
        path_text = str(absolute)
        path_key = os.path.normcase(path_text)
        name = absolute.name or path_text
        now = time.time()
        with self._lock:
            row = self.conn.execute("SELECT id FROM libraries WHERE path_key = ?", (path_key,)).fetchone()
            if row is None:
                cursor = self.conn.execute(
                    "INSERT INTO libraries(path, path_key, name, added_at) VALUES(?, ?, ?, ?)",
                    (path_text, path_key, name, now),
                )
                library_id = int(cursor.lastrowid)
            else:
                library_id = int(row["id"])
                self.conn.execute("UPDATE libraries SET name = ? WHERE id = ?", (name, library_id))
            self.conn.commit()
        return self.get_library(library_id)

    def _library_select(self) -> str:
        return (
            "SELECT l.*, "
            "(SELECT COUNT(*) FROM images i WHERE i.library_id = l.id) AS image_count, "
            "(SELECT COUNT(*) FROM images i WHERE i.library_id = l.id AND i.tagged_at IS NOT NULL) AS tagged_count "
            "FROM libraries l"
        )

    def list_libraries(self) -> list[dict]:
        with self._lock:
            rows = self.conn.execute(self._library_select() + " ORDER BY l.added_at DESC, l.id DESC").fetchall()
        return [self._library_dict(row) for row in rows]

    def get_library(self, library_id: int | None) -> dict | None:
        if library_id is None:
            return None
        with self._lock:
            row = self.conn.execute(self._library_select() + " WHERE l.id = ?", (int(library_id),)).fetchone()
        return self._library_dict(row) if row else None

    def delete_library(self, library_id: int) -> bool:
        with self._lock:
            library = self.get_library(library_id)
            if not library:
                return False
            ids = [int(r["id"]) for r in self.conn.execute("SELECT id FROM images WHERE library_id = ?", (int(library_id),))]
            self.conn.execute("DELETE FROM libraries WHERE id = ?", (int(library_id),))
            self.conn.commit()
        for image_id in ids:
            self._remove_cache(image_id)
        return True

    def replace_library_files(self, library_id: int, files: Sequence[dict]) -> dict:
        added = updated = changed = removed = 0
        with self._lock:
            existing_rows = self.conn.execute(
                "SELECT id, path, size, mtime, relative_path, name FROM images WHERE library_id = ?",
                (int(library_id),),
            ).fetchall()
            existing = {row["path"]: row for row in existing_rows}
            seen: set[str] = set()
            cache_clear: list[int] = []
            now = time.time()
            for item in files:
                path = item["path"]
                seen.add(path)
                old = existing.get(path)
                if old is not None:
                    file_changed = (
                        int(item["size"]) != int(old["size"])
                        or abs(float(item["mtime"]) - float(old["mtime"])) > 0.5
                    )
                    if file_changed:
                        self.conn.execute(
                            "UPDATE images SET relative_path=?, name=?, size=?, mtime=?, "
                            "width=NULL, height=NULL, tagged_at=NULL, model=NULL, elapsed_ms=NULL, "
                            "error=NULL, needs_review=0 WHERE id=?",
                            (
                                item["relative_path"],
                                item["name"],
                                int(item["size"]),
                                float(item["mtime"]),
                                int(old["id"]),
                            ),
                        )
                        self.conn.execute("DELETE FROM tags WHERE image_id = ?", (int(old["id"]),))
                        cache_clear.append(int(old["id"]))
                        changed += 1
                    elif old["relative_path"] != item["relative_path"] or old["name"] != item["name"]:
                        self.conn.execute(
                            "UPDATE images SET relative_path=?, name=? WHERE id=?",
                            (item["relative_path"], item["name"], int(old["id"])),
                        )
                        updated += 1
                else:
                    self.conn.execute(
                        "INSERT INTO images(library_id, path, relative_path, name, size, mtime) "
                        "VALUES(?, ?, ?, ?, ?, ?)",
                        (
                            int(library_id),
                            path,
                            item["relative_path"],
                            item["name"],
                            int(item["size"]),
                            float(item["mtime"]),
                        ),
                    )
                    added += 1

            stale_ids = [int(row["id"]) for path, row in existing.items() if path not in seen]
            for start in range(0, len(stale_ids), 400):
                chunk = stale_ids[start : start + 400]
                placeholders = ",".join("?" for _ in chunk)
                self.conn.execute(f"DELETE FROM images WHERE id IN ({placeholders})", chunk)
            self.conn.execute("UPDATE libraries SET last_scan = ? WHERE id = ?", (now, int(library_id)))
            self.conn.commit()
            cache_clear.extend(stale_ids)
            removed = len(stale_ids)
        for image_id in cache_clear:
            self._remove_cache(image_id)
        return {
            "total": len(files),
            "added": added,
            "updated": updated,
            "changed": changed,
            "removed": removed,
        }

    def _remove_cache(self, image_id: int) -> None:
        for folder, name in ((self.thumbs_dir, f"{image_id}.jpg"), (self.previews_dir, f"{image_id}.jpg")):
            try:
                path = folder / name
                if path.exists():
                    path.unlink()
            except OSError:
                pass

    # ------------------------------------------------------------------ images/tags
    def get_image_row(self, image_id: int) -> dict | None:
        with self._lock:
            row = self.conn.execute("SELECT * FROM images WHERE id = ?", (int(image_id),)).fetchone()
        return dict(row) if row else None

    def set_image_dimensions(self, image_id: int, width: int, height: int) -> None:
        with self._lock:
            self.conn.execute(
                "UPDATE images SET width=?, height=? WHERE id=? AND (width IS NOT ? OR height IS NOT ?)",
                (int(width), int(height), int(image_id), int(width), int(height)),
            )
            self.conn.commit()

    def images_for_job(self, library_id: int, *, skip_tagged: bool = True) -> list[dict]:
        sql = "SELECT id, library_id, path, name FROM images WHERE library_id = ?"
        params: list = [int(library_id)]
        if skip_tagged:
            sql += " AND tagged_at IS NULL"
        sql += " ORDER BY id ASC"
        with self._lock:
            rows = self.conn.execute(sql, params).fetchall()
        return [dict(row) for row in rows]

    def mark_image_error(self, image_id: int, message: str) -> None:
        with self._lock:
            self.conn.execute("UPDATE images SET error = ? WHERE id = ?", (message[:500], int(image_id)))
            self.conn.commit()

    def apply_result(
        self,
        image_id: int,
        result: dict,
        elapsed_ms: float,
        *,
        only_characters: bool = False,
    ) -> None:
        now = time.time()
        with self._lock:
            with self.conn:
                self.conn.execute("DELETE FROM tags WHERE image_id = ? AND source = 'ai'", (int(image_id),))
                for item in result.get("characters", []):
                    self._insert_ai_tag(int(image_id), "character", item, now)
                for item in result.get("review_characters", []):
                    self._insert_ai_tag(int(image_id), "review_character", item, now)
                if not only_characters:
                    for item in result.get("series", []):
                        self._insert_ai_tag(int(image_id), "series", item, now)
                    rating = result.get("rating")
                    if rating:
                        self._insert_ai_tag(int(image_id), "rating", rating, now)
                    for item in result.get("general", []):
                        self._insert_ai_tag(int(image_id), "general", item, now)
                self.conn.execute(
                    "UPDATE images SET tagged_at=?, model=?, elapsed_ms=?, error=NULL, needs_review=? WHERE id=?",
                    (
                        now,
                        "wd-convnext-v3-q8-256",
                        round(float(elapsed_ms), 3),
                        1 if result.get("review_characters") else 0,
                        int(image_id),
                    ),
                )

    def _insert_ai_tag(self, image_id: int, kind: str, item: dict, created_at: float) -> None:
        name = str(item.get("name") or "").strip()
        if not name:
            return
        name_zh = item.get("name_zh")
        score = item.get("score")
        self.conn.execute(
            "INSERT OR IGNORE INTO tags(image_id, kind, name, name_zh, score, source, created_at) "
            "VALUES(?, ?, ?, ?, ?, 'ai', ?)",
            (
                image_id,
                kind,
                name,
                str(name_zh).strip() if name_zh else None,
                float(score) if score is not None else None,
                created_at,
            ),
        )

    @staticmethod
    def _tag_dict(row: sqlite3.Row) -> dict:
        return {
            "id": int(row["id"]),
            "image_id": int(row["image_id"]),
            "kind": row["kind"],
            "name": row["name"],
            "name_zh": row["name_zh"],
            "score": row["score"],
            "source": row["source"],
            "created_at": row["created_at"],
        }

    def _tags_for_image(self, image_id: int) -> list[dict]:
        rows = self.conn.execute(
            "SELECT * FROM tags WHERE image_id = ? "
            "ORDER BY CASE kind WHEN 'character' THEN 0 WHEN 'review_character' THEN 1 "
            "WHEN 'series' THEN 2 WHEN 'rating' THEN 3 ELSE 4 END, "
            "COALESCE(score, -1) DESC, name COLLATE NOCASE ASC",
            (int(image_id),),
        ).fetchall()
        return [self._tag_dict(row) for row in rows]

    def _group_tags(self, tags: list[dict]) -> dict:
        out = {
            "characters": [],
            "review_characters": [],
            "series": [],
            "rating": [],
            "general": [],
        }
        for tag in tags:
            if tag["kind"] == "character":
                out["characters"].append(tag)
            elif tag["kind"] == "review_character":
                out["review_characters"].append(tag)
            elif tag["kind"] == "series":
                out["series"].append(tag)
            elif tag["kind"] == "rating":
                out["rating"].append(tag)
            else:
                out["general"].append(tag)
        return out

    def _image_dict(self, row: sqlite3.Row, tags: list[dict]) -> dict:
        data = dict(row)
        grouped = self._group_tags(tags)
        data["tagged"] = bool(data.get("tagged_at"))
        data["needs_review"] = bool(data.get("needs_review"))
        data["tags"] = grouped
        data["tag_count"] = len(tags)
        return data

    def query_images(
        self,
        library_id: int,
        *,
        character: str | None = None,
        q: str | None = None,
        status: str = "all",
        sort: str = "mtime",
        page: int = 1,
        limit: int = 48,
    ) -> dict:
        page = max(1, int(page))
        limit = max(1, min(200, int(limit)))
        where = ["i.library_id = ?"]
        params: list = [int(library_id)]
        if character:
            where.append(
                "EXISTS (SELECT 1 FROM tags t WHERE t.image_id = i.id AND t.kind = 'character' AND t.name = ?)"
            )
            params.append(character)
        if status == "tagged":
            where.append("i.tagged_at IS NOT NULL")
        elif status == "untagged":
            where.append("i.tagged_at IS NULL")
        needle = (q or "").strip()
        if needle:
            like = f"%{needle.lower()}%"
            where.append(
                "(lower(i.name) LIKE ? OR EXISTS ("
                "SELECT 1 FROM tags t WHERE t.image_id = i.id AND ("
                "lower(t.name) LIKE ? OR lower(COALESCE(t.name_zh, '')) LIKE ?)))"
            )
            params.extend([like, like, like])
        where_sql = " AND ".join(where)
        order_map = {
            "mtime": "i.mtime DESC, i.id DESC",
            "name": "i.name COLLATE NOCASE ASC, i.id ASC",
            "tagged": "COALESCE(i.tagged_at, 0) DESC, i.id DESC",
        }
        order_sql = order_map.get(sort, order_map["mtime"])
        with self._lock:
            total = int(
                self.conn.execute(f"SELECT COUNT(*) FROM images i WHERE {where_sql}", params).fetchone()[0]
            )
            rows = self.conn.execute(
                f"SELECT i.* FROM images i WHERE {where_sql} ORDER BY {order_sql} LIMIT ? OFFSET ?",
                [*params, limit, (page - 1) * limit],
            ).fetchall()
            ids = [int(row["id"]) for row in rows]
            tag_map: dict[int, list[dict]] = {image_id: [] for image_id in ids}
            if ids:
                placeholders = ",".join("?" for _ in ids)
                tag_rows = self.conn.execute(
                    f"SELECT * FROM tags WHERE image_id IN ({placeholders}) "
                    "ORDER BY CASE kind WHEN 'character' THEN 0 WHEN 'review_character' THEN 1 "
                    "WHEN 'series' THEN 2 WHEN 'rating' THEN 3 ELSE 4 END, "
                    "COALESCE(score, -1) DESC, name COLLATE NOCASE ASC",
                    ids,
                ).fetchall()
                for tag_row in tag_rows:
                    tag_map[int(tag_row["image_id"])].append(self._tag_dict(tag_row))
            items = [self._image_dict(row, tag_map[int(row["id"])]) for row in rows]
        return {
            "items": items,
            "total": total,
            "page": page,
            "page_size": limit,
            "has_more": (page - 1) * limit + len(items) < total,
        }

    def get_image_detail(self, image_id: int) -> dict | None:
        with self._lock:
            row = self.conn.execute(
                "SELECT i.*, l.path AS library_path, l.name AS library_name "
                "FROM images i JOIN libraries l ON l.id = i.library_id WHERE i.id = ?",
                (int(image_id),),
            ).fetchone()
            if not row:
                return None
            tags = self._tags_for_image(int(image_id))
        return self._image_dict(row, tags)

    # ------------------------------------------------------------------ manual edits
    def add_manual_tags(
        self,
        image_ids: Iterable[int],
        raw_text: str,
        translations: Translations | None = None,
    ) -> dict:
        tr = translations or self.translations
        parts = [part.strip() for part in _TAG_SPLIT_RE.split(raw_text or "") if part.strip()]
        if not parts:
            raise ValueError("先输入至少一个标签")
        parsed: list[tuple[str, str, str | None]] = []
        seen: set[tuple[str, str]] = set()
        for part in parts[:80]:
            kind, name, name_zh = tr.parse_manual(part)
            key = (kind, name.lower())
            if key not in seen:
                seen.add(key)
                parsed.append((kind, name, name_zh))
        if not parsed:
            raise ValueError("没有可添加的标签")
        ids: list[int] = []
        for raw_id in image_ids:
            try:
                value = int(raw_id)
            except (TypeError, ValueError):
                continue
            if value not in ids:
                ids.append(value)
        if not ids:
            raise ValueError("没有选中的图片")
        now = time.time()
        applied_images = 0
        applied_tags = 0
        with self._lock:
            with self.conn:
                for image_id in ids:
                    exists = self.conn.execute("SELECT 1 FROM images WHERE id = ?", (image_id,)).fetchone()
                    if not exists:
                        continue
                    applied_images += 1
                    for kind, name, name_zh in parsed:
                        existing = self.conn.execute(
                            "SELECT id FROM tags WHERE image_id = ? AND kind = ? AND lower(name) = lower(?)",
                            (image_id, kind, name),
                        ).fetchone()
                        if existing:
                            self.conn.execute(
                                "UPDATE tags SET source = 'manual', name_zh = COALESCE(?, name_zh) WHERE id = ?",
                                (name_zh, int(existing["id"])),
                            )
                        else:
                            self.conn.execute(
                                "INSERT INTO tags(image_id, kind, name, name_zh, score, source, created_at) "
                                "VALUES(?, ?, ?, ?, NULL, 'manual', ?)",
                                (image_id, kind, name, name_zh, now),
                            )
                        applied_tags += 1
        return {"images": applied_images, "tags_added": applied_tags}

    def _refresh_needs_review(self, image_id: int) -> None:
        self.conn.execute(
            "UPDATE images SET needs_review = CASE WHEN EXISTS("
            "SELECT 1 FROM tags WHERE image_id = ? AND kind = 'review_character') THEN 1 ELSE 0 END WHERE id = ?",
            (int(image_id), int(image_id)),
        )

    def rename_tag(self, tag_id: int, raw_value: str, translations: Translations | None = None) -> dict:
        tr = translations or self.translations
        kind, name, name_zh = tr.parse_manual(raw_value)
        with self._lock:
            row = self.conn.execute("SELECT * FROM tags WHERE id = ?", (int(tag_id),)).fetchone()
            if not row:
                raise ValueError("标签不存在或已被删除")
            image_id = int(row["image_id"])
            with self.conn:
                if row["kind"] == kind and row["name"].lower() == name.lower():
                    self.conn.execute(
                        "UPDATE tags SET name_zh = COALESCE(?, name_zh), source = 'manual' WHERE id = ?",
                        (name_zh, int(tag_id)),
                    )
                else:
                    conflict = self.conn.execute(
                        "SELECT id FROM tags WHERE image_id = ? AND kind = ? AND lower(name) = lower(?) AND id != ?",
                        (image_id, kind, name, int(tag_id)),
                    ).fetchone()
                    if conflict:
                        self.conn.execute("DELETE FROM tags WHERE id = ?", (int(tag_id),))
                        self.conn.execute(
                            "UPDATE tags SET source = 'manual', name_zh = COALESCE(?, name_zh) WHERE id = ?",
                            (name_zh, int(conflict["id"])),
                        )
                    else:
                        self.conn.execute(
                            "UPDATE tags SET kind = ?, name = ?, name_zh = ?, source = 'manual' WHERE id = ?",
                            (kind, name, name_zh, int(tag_id)),
                        )
                self._refresh_needs_review(image_id)
                self.conn.commit()
        detail = self.get_image_detail(image_id)
        assert detail is not None
        return detail

    def delete_tag(self, tag_id: int) -> dict:
        with self._lock:
            row = self.conn.execute("SELECT image_id FROM tags WHERE id = ?", (int(tag_id),)).fetchone()
            if not row:
                raise ValueError("标签不存在或已被删除")
            image_id = int(row["image_id"])
            with self.conn:
                self.conn.execute("DELETE FROM tags WHERE id = ?", (int(tag_id),))
                self._refresh_needs_review(image_id)
                self.conn.commit()
        detail = self.get_image_detail(image_id)
        assert detail is not None
        return detail

    def promote_review_tag(self, tag_id: int) -> dict:
        with self._lock:
            row = self.conn.execute("SELECT * FROM tags WHERE id = ?", (int(tag_id),)).fetchone()
            if not row:
                raise ValueError("候选角色不存在")
            if row["kind"] != "review_character":
                raise ValueError("这个标签不是待确认角色")
            image_id = int(row["image_id"])
            with self.conn:
                conflict = self.conn.execute(
                    "SELECT id FROM tags WHERE image_id = ? AND kind = 'character' AND lower(name) = lower(?)",
                    (image_id, row["name"]),
                ).fetchone()
                if conflict:
                    self.conn.execute("DELETE FROM tags WHERE id = ?", (int(tag_id),))
                    self.conn.execute("UPDATE tags SET source = 'manual' WHERE id = ?", (int(conflict["id"]),))
                else:
                    self.conn.execute(
                        "UPDATE tags SET kind = 'character', source = 'manual' WHERE id = ?",
                        (int(tag_id),),
                    )
                self._refresh_needs_review(image_id)
                self.conn.commit()
        detail = self.get_image_detail(image_id)
        assert detail is not None
        return detail

    def clear_image_ai_tags(self, image_id: int) -> dict:
        with self._lock:
            with self.conn:
                self.conn.execute(
                    "DELETE FROM tags WHERE image_id = ? AND source = 'ai'", (int(image_id),)
                )
                self.conn.execute(
                    "UPDATE images SET tagged_at=NULL, model=NULL, elapsed_ms=NULL, error=NULL, needs_review=0 WHERE id=?",
                    (int(image_id),),
                )
                self.conn.commit()
        detail = self.get_image_detail(image_id)
        if detail is None:
            raise ValueError("图片不存在")
        return detail

    def clear_library_ai_tags(self, library_id: int) -> int:
        with self._lock:
            ids = [
                int(row["id"])
                for row in self.conn.execute(
                    "SELECT id FROM images WHERE library_id = ?", (int(library_id),)
                ).fetchall()
            ]
            if not ids:
                return 0
            deleted = 0
            for start in range(0, len(ids), 400):
                chunk = ids[start : start + 400]
                placeholders = ",".join("?" for _ in chunk)
                cursor = self.conn.execute(
                    f"DELETE FROM tags WHERE source = 'ai' AND image_id IN ({placeholders})", chunk
                )
                deleted += int(cursor.rowcount or 0)
                self.conn.execute(
                    f"UPDATE images SET tagged_at=NULL, model=NULL, elapsed_ms=NULL, error=NULL, needs_review=0 "
                    f"WHERE id IN ({placeholders})",
                    chunk,
                )
            self.conn.commit()
            return deleted

    # ------------------------------------------------------------------ overview
    def library_overview(self, library_id: int) -> dict | None:
        library = self.get_library(library_id)
        if not library:
            return None
        with self._lock:
            stats = self.conn.execute(
                "SELECT COUNT(*) AS total, "
                "COALESCE(SUM(CASE WHEN tagged_at IS NOT NULL THEN 1 ELSE 0 END), 0) AS tagged, "
                "COALESCE(SUM(CASE WHEN error IS NOT NULL THEN 1 ELSE 0 END), 0) AS failed "
                "FROM images WHERE library_id = ?",
                (int(library_id),),
            ).fetchone()
            character_count = int(
                self.conn.execute(
                    "SELECT COUNT(DISTINCT t.name) FROM tags t JOIN images i ON i.id = t.image_id "
                    "WHERE i.library_id = ? AND t.kind = 'character'",
                    (int(library_id),),
                ).fetchone()[0]
            )
            char_rows = self.conn.execute(
                "SELECT t.name, MAX(t.name_zh) AS name_zh, COUNT(DISTINCT t.image_id) AS count, "
                "(SELECT t2.image_id FROM tags t2 JOIN images i2 ON i2.id = t2.image_id "
                " WHERE i2.library_id = ? AND t2.kind = 'character' AND t2.name = t.name "
                " ORDER BY COALESCE(t2.score, 0) DESC, t2.image_id ASC LIMIT 1) AS sample_image_id "
                "FROM tags t JOIN images i ON i.id = t.image_id "
                "WHERE i.library_id = ? AND t.kind = 'character' "
                "GROUP BY t.name ORDER BY count DESC, t.name COLLATE NOCASE ASC LIMIT 80",
                (int(library_id), int(library_id)),
            ).fetchall()
            series_rows = self.conn.execute(
                "SELECT t.name, MAX(t.name_zh) AS name_zh, COUNT(DISTINCT t.image_id) AS count "
                "FROM tags t JOIN images i ON i.id = t.image_id "
                "WHERE i.library_id = ? AND t.kind = 'series' "
                "GROUP BY t.name ORDER BY count DESC, t.name COLLATE NOCASE ASC LIMIT 30",
                (int(library_id),),
            ).fetchall()
        total = int(stats["total"])
        tagged = int(stats["tagged"])
        return {
            "library": library,
            "total": total,
            "tagged": tagged,
            "untagged": max(0, total - tagged),
            "failed": int(stats["failed"]),
            "character_count": character_count,
            "top_characters": [
                {
                    "name": row["name"],
                    "name_zh": row["name_zh"],
                    "count": int(row["count"]),
                    "sample_image_id": int(row["sample_image_id"])
                    if row["sample_image_id"] is not None
                    else None,
                }
                for row in char_rows
            ],
            "top_series": [
                {"name": row["name"], "name_zh": row["name_zh"], "count": int(row["count"])}
                for row in series_rows
            ],
        }


__all__ = ["LibraryStore", "default_settings"]
