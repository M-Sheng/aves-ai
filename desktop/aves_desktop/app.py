"""Local-only HTTP application for the standalone PC edition."""

from __future__ import annotations

import hmac
import json
import logging
import mimetypes
import os
import re
import secrets
import threading
import time
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import TYPE_CHECKING
from urllib.parse import parse_qs, quote, unquote, urlparse

from . import APP_NAME, __version__
from .dialogs import choose_folder_dialog, reveal_in_folder
from .image_cache import ImageCache, ImageCacheError
from .job import TaggingJob
from .model_manager import ModelManager
from .paths import default_data_dir, ensure_data_dirs, resource_dir
from .scanner import normalize_library_path, scan_folder
from .store import LibraryStore
from .tagger import Wd14Tagger
from .translations import Translations

if TYPE_CHECKING:
    from .tagger import Wd14Tagger as TaggerType

log = logging.getLogger("aves_desktop.app")

_API_IMAGE_RE = re.compile(r"^/api/image/(\d+)$")
_API_THUMB_RE = re.compile(r"^/api/thumb/(\d+)$")
_API_PREVIEW_RE = re.compile(r"^/api/preview/(\d+)$")
_API_TAG_RE = re.compile(r"^/api/tags/(\d+)$")
_API_REVIEW_PROMOTE_RE = re.compile(r"^/api/tags/review/(\d+)/promote$")
_API_IMAGE_AI_TAGS_RE = re.compile(r"^/api/image/(\d+)/ai-tags$")


class ApiError(Exception):
    def __init__(self, message: str, status: int = 400) -> None:
        super().__init__(message)
        self.message = message
        self.status = int(status)


class DesktopApp:
    """Owns the database, model manager, image cache and one background job."""

    def __init__(
        self,
        data_dir: Path | str | None = None,
        model_dir: Path | str | None = None,
        provider: str | None = None,
    ) -> None:
        self.data_dir = Path(data_dir).expanduser().resolve() if data_dir else default_data_dir()
        ensure_data_dirs(self.data_dir)
        self.thumbs_dir = self.data_dir / "thumbs"
        self.previews_dir = self.data_dir / "previews"
        self.translations = Translations()
        self.store = LibraryStore(
            self.data_dir / "library.db",
            self.thumbs_dir,
            self.previews_dir,
            self.translations,
        )
        self.image_cache = ImageCache(self.store, self.thumbs_dir, self.previews_dir)
        self.model_manager = ModelManager(self.data_dir, explicit_dir=model_dir)
        self.provider = (provider or os.environ.get("AVES_DESKTOP_PROVIDER", "cpu")).strip().lower()
        self.session_token = secrets.token_urlsafe(32)
        self.host = "127.0.0.1"
        self.port = 0
        self.server: AppServer | None = None
        self._tagger_lock = threading.RLock()
        self.tagger: TaggerType | None = None
        self.job = TaggingJob(self)

    def app_info(self) -> dict:
        return {
            "name": APP_NAME,
            "version": __version__,
            "data_dir": str(self.data_dir),
            "cpu_count": os.cpu_count() or 4,
            "provider": self.provider,
        }

    def model_status(self) -> dict:
        status = self.model_manager.status()
        tagger = self.tagger
        if tagger is not None and tagger.loaded:
            status["backend"] = tagger.backend
            status["loaded"] = True
            status["threads"] = tagger.threads
        else:
            status["loaded"] = False
        return status

    def resolve_active_library_id(self, requested: int | str | None = None) -> int | None:
        libraries = self.store.list_libraries()
        ids = {int(item["id"]) for item in libraries}
        if requested is not None:
            try:
                candidate = int(requested)
            except (TypeError, ValueError):
                candidate = -1
            if candidate in ids:
                return candidate
        stored = self.store.get_setting("active_library_id")
        try:
            stored_id = int(stored) if stored is not None else None
        except (TypeError, ValueError):
            stored_id = None
        if stored_id in ids:
            return stored_id
        return int(libraries[0]["id"]) if libraries else None

    def bootstrap(self, library_id: int | str | None = None) -> dict:
        active = self.resolve_active_library_id(library_id)
        if active is not None:
            if self.store.get_setting("active_library_id") != active:
                self.store.set_setting("active_library_id", active)
        overview = self.store.library_overview(active) if active is not None else None
        return {
            "ok": True,
            "app": self.app_info(),
            "model": self.model_status(),
            "settings": self.store.get_settings(),
            "libraries": self.store.list_libraries(),
            "active_library_id": active,
            "overview": overview,
            "job": self.job.snapshot(),
        }

    def open_library(self, raw_path: str) -> tuple[int, dict]:
        path = normalize_library_path(str(raw_path or ""))
        library = self.store.upsert_library(path)
        files = scan_folder(path)
        summary = self.store.replace_library_files(int(library["id"]), files)
        self.store.set_setting("active_library_id", int(library["id"]))
        return int(library["id"]), summary

    def scan_library(self, library_id: int) -> tuple[int, dict]:
        library = self.store.get_library(library_id)
        if not library:
            raise ApiError("图库不存在", 404)
        path = normalize_library_path(library["path"])
        summary = self.store.replace_library_files(int(library_id), scan_folder(path))
        return int(library_id), summary

    def ensure_tagger(self, threads: int = 8) -> TaggerType:
        threads = max(1, int(threads))
        with self._tagger_lock:
            model_path, tags_path = self.model_manager.installed_paths()
            current = self.tagger
            if (
                current is not None
                and current.loaded
                and current.model_path == model_path
                and current.tags_path == tags_path
                and current.threads == threads
                and current.requested_provider == self.provider
            ):
                return current
            if current is not None:
                current.close()
            tagger = Wd14Tagger(
                model_path,
                tags_path,
                threads=threads,
                provider=self.provider,
                translations=self.translations,
            )
            tagger.load(warmup=True)
            self.tagger = tagger
            return tagger

    def detail_with_dims(self, image_id: int) -> dict:
        detail = self.store.get_image_detail(image_id)
        if detail is None:
            raise ApiError("图片不存在", 404)
        if not detail.get("width") or not detail.get("height"):
            self.image_cache.ensure_dimensions(image_id)
            detail = self.store.get_image_detail(image_id) or detail
        return detail

    def reveal_image(self, image_id: int) -> None:
        row = self.store.get_image_row(image_id)
        if not row:
            raise ApiError("图片不存在", 404)
        reveal_in_folder(row["path"])

    def cleanup(self) -> None:
        try:
            self.job.request_stop()
        except Exception:  # noqa: BLE001
            pass
        with self._tagger_lock:
            if self.tagger is not None:
                self.tagger.close()
                self.tagger = None
        try:
            self.store.close()
        except Exception:  # noqa: BLE001
            pass


class AppRequestHandler(BaseHTTPRequestHandler):
    """Serves the local single-page UI and JSON API on loopback only."""

    protocol_version = "HTTP/1.1"
    server_version = "AvesDesktop/1.0"

    @property
    def app(self) -> DesktopApp:
        return self.server.app  # type: ignore[attr-defined]

    def log_message(self, format: str, *args) -> None:  # noqa: A002
        log.debug("%s - %s", self.address_string(), format % args)

    def _send_bytes(
        self,
        status: int,
        data: bytes,
        content_type: str,
        headers: dict[str, str] | None = None,
    ) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if data:
            self.wfile.write(data)

    def _send_json(self, status: int, payload: dict) -> None:
        data = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        self._send_bytes(status, data, "application/json; charset=utf-8", {"Cache-Control": "no-store"})

    def _send_text(self, status: int, text: str, content_type: str = "text/plain; charset=utf-8") -> None:
        self._send_bytes(status, text.encode("utf-8"), content_type, {"Cache-Control": "no-store"})

    def _read_json(self) -> dict:
        length_text = self.headers.get("Content-Length", "0")
        try:
            length = int(length_text)
        except ValueError as exc:
            raise ApiError("请求长度不正确", 400) from exc
        if length > 2_000_000:
            raise ApiError("请求内容过大", 413)
        if length <= 0:
            return {}
        raw = self.rfile.read(length)
        try:
            payload = json.loads(raw.decode("utf-8"))
        except Exception as exc:  # noqa: BLE001
            raise ApiError("请求内容不是合法 JSON", 400) from exc
        if not isinstance(payload, dict):
            raise ApiError("请求内容必须是 JSON 对象", 400)
        return payload

    def _cookie_token(self) -> str:
        header = self.headers.get("Cookie", "")
        if not header:
            return ""
        cookie = SimpleCookie()
        try:
            cookie.load(header)
        except Exception:  # noqa: BLE001
            return ""
        morsel = cookie.get("aves_desktop_session")
        return morsel.value if morsel else ""

    def _authorized(self) -> bool:
        token = self._cookie_token()
        return bool(token) and hmac.compare_digest(token, self.app.session_token)

    def _require_api(self) -> None:
        if not self._authorized():
            raise ApiError("本机会话已失效，请重新启动 Aves AI Desktop。", 403)

    def _require_client(self) -> None:
        if self.headers.get("X-Aves-Client") != "desktop":
            raise ApiError("缺少本机客户端标记", 403)

    def _serve_index(self, query: dict[str, list[str]]) -> None:
        index = resource_dir() / "data" / "index.html"
        headers = {
            "Cache-Control": "no-store",
            "X-Frame-Options": "DENY",
            "Content-Security-Policy": (
                "default-src 'self'; img-src 'self' data: blob:; "
                "style-src 'self' 'unsafe-inline'; script-src 'self'; connect-src 'self'"
            ),
        }
        if self._authorized():
            self._send_bytes(200, index.read_bytes(), "text/html; charset=utf-8", headers)
            return
        token = (query.get("token") or [""])[0]
        if token and hmac.compare_digest(token, self.app.session_token):
            self.send_response(302)
            self.send_header(
                "Set-Cookie",
                f"aves_desktop_session={self.app.session_token}; HttpOnly; SameSite=Strict; Path=/; Max-Age=86400",
            )
            self.send_header("Location", "/")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self._send_text(
            403,
            "本机会话未授权。请重新运行 Aves AI Desktop，使用应用打开的本机页面。",
        )

    def _serve_static(self, path: str) -> None:
        relative = unquote(path[len("/static/") :]).lstrip("/")
        base = (resource_dir() / "data").resolve()
        try:
            target = (base / relative).resolve()
            target.relative_to(base)
        except (ValueError, OSError):
            raise ApiError("资源路径无效", 403)
        if not target.is_file():
            raise ApiError("资源不存在", 404)
        mime = mimetypes.guess_type(str(target))[0] or "application/octet-stream"
        if target.suffix == ".js":
            mime = "text/javascript; charset=utf-8"
        elif target.suffix in (".css", ".html", ".svg"):
            mime = mime.split(";")[0] + "; charset=utf-8"
        self._send_bytes(200, target.read_bytes(), mime, {"Cache-Control": "no-cache"})

    def _api_images(self, query: dict[str, list[str]]) -> dict:
        library_raw = (query.get("library_id") or [""])[0]
        library_id = self.app.resolve_active_library_id(library_raw or None)
        limit_text = (query.get("limit") or ["48"])[0]
        page_text = (query.get("page") or ["1"])[0]
        try:
            limit = max(1, min(96, int(limit_text)))
            page = max(1, int(page_text))
        except ValueError:
            limit, page = 48, 1
        if library_id is None:
            return {"ok": True, "items": [], "total": 0, "page": 1, "page_size": limit, "has_more": False}
        result = self.app.store.query_images(
            library_id,
            character=(query.get("character") or [""])[0].strip() or None,
            q=(query.get("q") or [""])[0].strip() or None,
            status=(query.get("status") or ["all"])[0].strip(),
            sort=(query.get("sort") or ["mtime"])[0].strip(),
            page=page,
            limit=limit,
        )
        result["ok"] = True
        return result

    def do_GET(self) -> None:  # noqa: N802
        try:
            parsed = urlparse(self.path)
            path = unquote(parsed.path)
            query = parse_qs(parsed.query)
            if path == "/":
                self._serve_index(query)
                return
            if path == "/favicon.ico":
                self._send_bytes(204, b"", "image/x-icon")
                return
            if path.startswith("/static/"):
                self._serve_static(path)
                return
            self._require_api()
            if path == "/api/bootstrap":
                payload = self.app.bootstrap((query.get("library_id") or [None])[0])
                self._send_json(200, payload)
                return
            if path == "/api/images":
                self._send_json(200, self._api_images(query))
                return
            if path == "/api/model/status":
                self._send_json(200, {"ok": True, "model": self.app.model_status()})
                return
            if path == "/api/job":
                self._send_json(200, {"ok": True, "job": self.app.job.snapshot()})
                return
            if path == "/api/settings":
                self._send_json(200, {"ok": True, "settings": self.app.store.get_settings()})
                return
            match = _API_IMAGE_RE.match(path)
            if match:
                self._send_json(200, {"ok": True, "image": self.app.detail_with_dims(int(match.group(1)))})
                return
            match = _API_THUMB_RE.match(path)
            if match:
                data = self.app.image_cache.thumbnail_bytes(int(match.group(1)))
                self._send_bytes(200, data, "image/jpeg", {"Cache-Control": "no-store"})
                return
            match = _API_PREVIEW_RE.match(path)
            if match:
                data = self.app.image_cache.preview_bytes(int(match.group(1)))
                self._send_bytes(200, data, "image/jpeg", {"Cache-Control": "no-store"})
                return
            raise ApiError("接口不存在", 404)
        except ApiError as exc:
            self._send_json(exc.status, {"ok": False, "error": exc.message})
        except ImageCacheError as exc:
            self._send_json(404, {"ok": False, "error": str(exc)})
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:  # noqa: BLE001
            log.exception("GET failed: %s", self.path)
            self._send_json(500, {"ok": False, "error": f"本机服务出错：{exc}"})

    def _handle_write_error(self, exc: Exception) -> None:
        if isinstance(exc, ApiError):
            self._send_json(exc.status, {"ok": False, "error": exc.message})
        elif isinstance(exc, ImageCacheError):
            self._send_json(404, {"ok": False, "error": str(exc)})
        elif isinstance(exc, (BrokenPipeError, ConnectionResetError)):
            return
        elif isinstance(exc, (ValueError, RuntimeError)):
            self._send_json(400, {"ok": False, "error": str(exc)})
        else:
            log.exception("write request failed: %s", getattr(self, "path", "?"))
            self._send_json(500, {"ok": False, "error": f"本机服务出错：{exc}"})

    def do_POST(self) -> None:  # noqa: N802
        try:
            self._require_api()
            self._require_client()
            path = unquote(urlparse(self.path).path)
            body = self._read_json()

            if path == "/api/dialog/choose-folder":
                self._send_json(200, {"ok": True, "path": choose_folder_dialog()})
                return
            if path == "/api/library/open":
                library_id, summary = self.app.open_library(str(body.get("path") or ""))
                payload = self.app.bootstrap(library_id)
                payload["scan"] = summary
                self._send_json(200, payload)
                return
            if path == "/api/library/scan":
                library_id = int(body.get("library_id") or 0)
                library_id, summary = self.app.scan_library(library_id)
                payload = self.app.bootstrap(library_id)
                payload["scan"] = summary
                self._send_json(200, payload)
                return
            if path == "/api/library/activate":
                library_id = int(body.get("library_id") or 0)
                if not self.app.store.get_library(library_id):
                    raise ApiError("图库不存在", 404)
                self.app.store.set_setting("active_library_id", library_id)
                self._send_json(200, self.app.bootstrap(library_id))
                return
            if path == "/api/library/delete":
                library_id = int(body.get("library_id") or 0)
                self.app.store.delete_library(library_id)
                self._send_json(200, self.app.bootstrap())
                return
            if path == "/api/library/clear-ai":
                if body.get("confirm") is not True and body.get("confirm") != "CLEAR":
                    raise ApiError("需要确认后才能清空 AI 分类", 400)
                library_id = int(body.get("library_id") or self.app.resolve_active_library_id() or 0)
                deleted = self.app.store.clear_library_ai_tags(library_id)
                payload = self.app.bootstrap(library_id)
                payload["deleted"] = deleted
                self._send_json(200, payload)
                return
            if path == "/api/tags/add":
                image_ids = body.get("image_ids") or []
                if not isinstance(image_ids, list):
                    raise ApiError("image_ids 必须是数组", 400)
                result = self.app.store.add_manual_tags(image_ids, str(body.get("tags") or ""))
                self._send_json(200, {"ok": True, **result})
                return
            if path == "/api/job/start":
                self.app.store.update_settings(body)
                library_id = int(body.get("library_id") or self.app.resolve_active_library_id() or 0)
                if not self.app.store.get_library(library_id):
                    raise ApiError("请先打开一个美图文件夹", 400)
                if self.app.model_manager.find_installed() is None:
                    raise ApiError("电脑模型尚未安装，请先在设置中下载模型", 409)
                job = self.app.job.start(library_id)
                self._send_json(
                    200,
                    {
                        "ok": True,
                        "job": job,
                        "settings": self.app.store.get_settings(),
                        "library_id": library_id,
                    },
                )
                return
            if path == "/api/job/stop":
                self._send_json(200, {"ok": True, "job": self.app.job.request_stop()})
                return
            if path == "/api/model/install":
                self.app.model_manager.start_install()
                self._send_json(200, {"ok": True, "model": self.app.model_status()})
                return
            if path == "/api/open-folder":
                self.app.reveal_image(int(body.get("image_id") or 0))
                self._send_json(200, {"ok": True})
                return
            if path == "/api/shutdown":
                self.app.job.request_stop()
                server = self.app.server or self.server
                threading.Timer(0.25, server.shutdown).start()
                self._send_json(200, {"ok": True})
                return
            match = _API_REVIEW_PROMOTE_RE.match(path)
            if match:
                detail = self.app.store.promote_review_tag(int(match.group(1)))
                self._send_json(200, {"ok": True, "image": self.app.detail_with_dims(int(detail["id"]))})
                return
            raise ApiError("接口不存在", 404)
        except Exception as exc:  # noqa: BLE001
            self._handle_write_error(exc)

    def do_PUT(self) -> None:  # noqa: N802
        try:
            self._require_api()
            self._require_client()
            path = unquote(urlparse(self.path).path)
            body = self._read_json()
            if path == "/api/settings":
                settings = self.app.store.update_settings(body)
                self._send_json(200, {"ok": True, "settings": settings})
                return
            match = _API_TAG_RE.match(path)
            if match:
                value = str(body.get("value") or body.get("name") or "")
                detail = self.app.store.rename_tag(int(match.group(1)), value)
                self._send_json(200, {"ok": True, "image": self.app.detail_with_dims(int(detail["id"]))})
                return
            raise ApiError("接口不存在", 404)
        except Exception as exc:  # noqa: BLE001
            self._handle_write_error(exc)

    def do_DELETE(self) -> None:  # noqa: N802
        try:
            self._require_api()
            self._require_client()
            path = unquote(urlparse(self.path).path)
            match = _API_TAG_RE.match(path)
            if match:
                detail = self.app.store.delete_tag(int(match.group(1)))
                self._send_json(200, {"ok": True, "image": self.app.detail_with_dims(int(detail["id"]))})
                return
            match = _API_IMAGE_AI_TAGS_RE.match(path)
            if match:
                detail = self.app.store.clear_image_ai_tags(int(match.group(1)))
                self._send_json(200, {"ok": True, "image": self.app.detail_with_dims(int(detail["id"]))})
                return
            raise ApiError("接口不存在", 404)
        except Exception as exc:  # noqa: BLE001
            self._handle_write_error(exc)


class AppServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, server_address, handler_class, app: DesktopApp) -> None:
        self.app = app
        super().__init__(server_address, handler_class)


def create_server(
    app: DesktopApp,
    *,
    host: str = "127.0.0.1",
    port: int = 0,
) -> AppServer:
    """Bind the app on loopback only, falling back to an ephemeral port if busy."""
    try:
        server = AppServer((host, int(port)), AppRequestHandler, app)
    except OSError:
        if int(port) == 0:
            raise
        server = AppServer((host, 0), AppRequestHandler, app)
    app.server = server
    app.port = int(server.server_address[1])
    return server


def session_url(app: DesktopApp) -> str:
    if not app.port:
        raise RuntimeError("服务器尚未启动")
    return f"http://127.0.0.1:{app.port}/?token={quote(app.session_token)}"


__all__ = [
    "ApiError",
    "AppRequestHandler",
    "AppServer",
    "DesktopApp",
    "create_server",
    "session_url",
]
