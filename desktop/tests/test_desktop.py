from __future__ import annotations

import http.cookiejar
import json
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

import pytest
from PIL import Image

DESKTOP_DIR = Path(__file__).resolve().parents[1]
if str(DESKTOP_DIR) not in sys.path:
    sys.path.insert(0, str(DESKTOP_DIR))

from aves_desktop.app import DesktopApp, create_server, session_url
from aves_desktop.dialogs import FolderDialogError
from aves_desktop.image_cache import ImageCache
from aves_desktop.scanner import scan_folder
from aves_desktop.store import LibraryStore
from aves_desktop.tagger import Wd14Tagger, preprocess_image
from aves_desktop.translations import Translations, prettify

MODEL_DIR = DESKTOP_DIR / "models"
MODEL_PRESENT = (MODEL_DIR / "wd_convnext_v3_q8_256.onnx").is_file() and (
    MODEL_DIR / "wd_convnext_v3_tags.csv"
).is_file()


def _make_images(folder: Path, count: int = 2) -> None:
    folder.mkdir(parents=True, exist_ok=True)
    for index in range(count):
        Image.new("RGB", (320, 420), (90 + index * 40, 70 + index * 25, 160)).save(
            folder / f"image_{index}.jpg", quality=90
        )


def test_prettify_and_translations() -> None:
    assert prettify("power_(chainsaw_man)") == "Power"
    assert prettify("hakurei_reimu_(touhou)") == "Hakurei Reimu"
    tr = Translations()
    kind, name, zh = tr.parse_manual("角色|初音未来")
    assert (kind, name, zh) == ("character", "Hatsune Miku", "初音未来")
    assert tr.character_zh("Power") == "帕瓦"
    assert tr.general_zh("long_hair")


def test_store_filter_and_manual_edits(tmp_path: Path) -> None:
    library_dir = tmp_path / "library"
    _make_images(library_dir)
    data_dir = tmp_path / "data"
    store = LibraryStore(
        data_dir / "library.db",
        data_dir / "thumbs",
        data_dir / "previews",
    )
    lib = store.upsert_library(library_dir)
    files = scan_folder(library_dir)
    summary = store.replace_library_files(lib["id"], files)
    assert summary["total"] == 2
    rows = store.images_for_job(lib["id"], skip_tagged=False)
    first_id, second_id = rows[0]["id"], rows[1]["id"]

    result = {
        "characters": [{"name": "Hatsune Miku", "name_zh": "初音未来", "score": 0.96}],
        "review_characters": [{"name": "Power", "name_zh": "帕瓦", "score": 0.61}],
        "series": [{"name": "Vocaloid", "name_zh": None, "score": 0.96}],
        "rating": {"name": "轻微", "name_zh": "轻微", "score": 0.72},
        "general": [{"name": "Long Hair", "name_zh": "长发", "score": 0.88}],
    }
    store.apply_result(first_id, result, 92.0)
    overview = store.library_overview(lib["id"])
    assert overview is not None and overview["tagged"] == 1
    assert overview["top_characters"][0]["name"] == "Hatsune Miku"

    by_character = store.query_images(lib["id"], character="Hatsune Miku")
    assert by_character["total"] == 1 and by_character["items"][0]["id"] == first_id
    by_chinese_search = store.query_images(lib["id"], q="初音")
    assert by_chinese_search["total"] == 1

    added = store.add_manual_tags([second_id], "角色|初音未来；可爱")
    assert added["images"] == 1
    detail = store.get_image_detail(second_id)
    assert detail is not None
    manual_char = detail["tags"]["characters"][0]
    assert manual_char["name"] == "Hatsune Miku" and manual_char["source"] == "manual"
    manual_general = next(tag for tag in detail["tags"]["general"] if tag["name"] == "可爱")

    renamed = store.rename_tag(manual_general["id"], "手动测试")
    assert any(tag["name"] == "手动测试" for tag in renamed["tags"]["general"])
    deleted = store.delete_tag(manual_general["id"])
    assert all(tag["name"] != "手动测试" for tag in deleted["tags"]["general"])

    cleared = store.clear_image_ai_tags(first_id)
    assert cleared["tagged"] is False and cleared["tag_count"] == 0

    previews = ImageCache(store, data_dir / "thumbs", data_dir / "previews")
    assert previews.thumbnail_bytes(first_id)[:2] == b"\xff\xd8"
    assert previews.preview_bytes(first_id)[:2] == b"\xff\xd8"
    store.close()


def test_preprocess_shape() -> None:
    tensor = preprocess_image(Image.new("RGBA", (600, 300), (100, 120, 140, 128)))
    assert tensor.shape == (256, 256, 3)
    assert tensor.dtype == "float32"


def test_folder_picker_api_returns_path_and_visible_error(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    import aves_desktop.app as app_module

    app = DesktopApp(data_dir=tmp_path / "data", model_dir=tmp_path / "models")
    server = create_server(app, port=0)
    thread = threading.Thread(
        target=server.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True
    )
    thread.start()
    base = f"http://127.0.0.1:{app.port}"
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))

    def choose_folder() -> dict:
        request = urllib.request.Request(
            base + "/api/dialog/choose-folder",
            data=b"{}",
            method="POST",
            headers={"Content-Type": "application/json", "X-Aves-Client": "desktop"},
        )
        with opener.open(request, timeout=10) as response:
            return json.loads(response.read().decode("utf-8"))

    expected = str(tmp_path / "二次元美图")
    try:
        with opener.open(session_url(app), timeout=10) as response:
            response.read()
        monkeypatch.setattr(app_module, "choose_folder_dialog", lambda: expected)
        assert choose_folder() == {"ok": True, "path": expected}

        def fail_picker() -> str:
            raise FolderDialogError("文件夹选择器测试失败")

        monkeypatch.setattr(app_module, "choose_folder_dialog", fail_picker)
        with pytest.raises(urllib.error.HTTPError) as caught:
            choose_folder()
        assert caught.value.code == 400
        error_payload = json.loads(caught.value.read().decode("utf-8"))
        assert error_payload["ok"] is False
        assert "文件夹选择器测试失败" in error_payload["error"]
    finally:
        server.shutdown()
        server.server_close()
        app.cleanup()


@pytest.mark.skipif(not MODEL_PRESENT, reason="local 256px ConvNeXt model is not present")
def test_model_scores_shape() -> None:
    tagger = Wd14Tagger(
        MODEL_DIR / "wd_convnext_v3_q8_256.onnx",
        MODEL_DIR / "wd_convnext_v3_tags.csv",
        threads=2,
    ).load(warmup=False)
    scores, elapsed = tagger.infer_batch([Image.new("RGB", (300, 300), (180, 100, 140))])
    assert scores.shape == (1, 10861)
    assert elapsed >= 0
    parsed = tagger.parse_scores(scores[0])
    assert set(parsed) >= {"characters", "review_characters", "series", "rating", "general"}


@pytest.mark.skipif(not MODEL_PRESENT, reason="local 256px ConvNeXt model is not present")
def test_http_api_flow(tmp_path: Path) -> None:
    library_dir = tmp_path / "library"
    _make_images(library_dir, 2)
    app = DesktopApp(data_dir=tmp_path / "data", model_dir=MODEL_DIR)
    server = create_server(app, port=0)
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
    thread.start()
    base = f"http://127.0.0.1:{app.port}"
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))

    def call(method: str, path: str, body: dict | None = None):
        data = None if body is None else json.dumps(body).encode("utf-8")
        request = urllib.request.Request(base + path, data=data, method=method)
        if body is not None:
            request.add_header("Content-Type", "application/json")
        if method != "GET":
            request.add_header("X-Aves-Client", "desktop")
        with opener.open(request, timeout=30) as response:
            raw = response.read()
            content_type = response.headers.get("Content-Type", "")
            return response.status, json.loads(raw) if "json" in content_type else raw

    try:
        with opener.open(session_url(app), timeout=30) as response:
            assert "Aves AI Desktop" in response.read().decode("utf-8")
        _, boot = call("GET", "/api/bootstrap")
        assert boot["model"]["installed"] is True
        assert boot["model"]["tag_count"] == 10861
        _, opened = call("POST", "/api/library/open", {"path": str(library_dir)})
        library_id = opened["active_library_id"]
        assert opened["scan"]["total"] == 2

        _, started = call(
            "POST",
            "/api/job/start",
            {"library_id": library_id, "batch_size": 2, "max_threads": 2},
        )
        for _ in range(100):
            _, response = call("GET", "/api/job")
            job = response["job"]
            if job["state"] not in ("running", "stopping"):
                break
            time.sleep(0.15)
        assert job["state"] == "done" and job["done"] == 2 and job["failed"] == 0

        _, image_response = call("GET", f"/api/images?library_id={library_id}&page=1&limit=48")
        image_id = image_response["items"][0]["id"]
        _, detail = call("GET", f"/api/image/{image_id}")
        assert detail["image"]["tagged"] is True

        call("POST", "/api/tags/add", {"image_ids": [image_id], "tags": "角色|初音未来"})
        _, detail = call("GET", f"/api/image/{image_id}")
        assert any(tag["name"] == "Hatsune Miku" for tag in detail["image"]["tags"]["characters"])
        _, thumb = call("GET", f"/api/thumb/{image_id}")
        assert thumb[:2] == b"\xff\xd8"

        call("DELETE", f"/api/image/{image_id}/ai-tags")
        _, detail = call("GET", f"/api/image/{image_id}")
        assert detail["image"]["tagged"] is False
        assert any(tag["name"] == "Hatsune Miku" for tag in detail["image"]["tags"]["characters"])
        call("POST", "/api/shutdown", {})
    finally:
        server.shutdown()
        server.server_close()
        app.cleanup()
