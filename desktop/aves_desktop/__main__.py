"""Entry point for ``python -m aves_desktop`` and the packaged desktop executable."""

from __future__ import annotations

import argparse
import logging
import os
import sys
import threading
import webbrowser
from pathlib import Path

from . import APP_NAME, __version__
from .app import DesktopApp, create_server, session_url
from .paths import default_data_dir, ensure_data_dirs


def _configure_logging(data_dir: Path, level: str) -> Path:
    log_file = data_dir / "logs" / "aves-desktop.log"
    handlers: list[logging.Handler] = [logging.FileHandler(log_file, encoding="utf-8")]
    if sys.stderr is not None:
        handlers.append(logging.StreamHandler(sys.stderr))
    logging.basicConfig(
        level=getattr(logging, level.upper(), logging.INFO),
        format="%(asctime)s %(levelname)-7s %(name)s: %(message)s",
        handlers=handlers,
    )
    return log_file


def _announce(text: str) -> None:
    if sys.stdout is not None:
        try:
            print(text, flush=True)
        except Exception:  # noqa: BLE001
            pass


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Aves AI Desktop — PC-only anime character classifier")
    parser.add_argument("--data-dir", help="database/cache folder (default: per-user AppData)")
    parser.add_argument("--model-dir", help="folder containing the bundled ConvNeXt model")
    parser.add_argument("--port", type=int, default=8765, help="local loopback port (default: 8765)")
    parser.add_argument("--no-browser", action="store_true", help="do not open the default browser")
    parser.add_argument("--provider", default="cpu", choices=("cpu", "dml", "cuda"))
    parser.add_argument("--log-level", default="INFO", choices=("DEBUG", "INFO", "WARNING", "ERROR"))
    args = parser.parse_args(argv)

    data_dir = Path(args.data_dir).expanduser().resolve() if args.data_dir else default_data_dir()
    ensure_data_dirs(data_dir)
    log_file = _configure_logging(data_dir, args.log_level)
    log = logging.getLogger("aves_desktop")

    try:
        app = DesktopApp(data_dir=data_dir, model_dir=args.model_dir, provider=args.provider)
        server = create_server(app, port=max(0, int(args.port)))
    except Exception as exc:  # noqa: BLE001
        log.exception("startup failed")
        _announce(f"{APP_NAME} 启动失败：{exc}\n日志：{log_file}")
        return 1

    url = session_url(app)
    log.info("%s %s started at %s (data: %s)", APP_NAME, __version__, url, data_dir)
    _announce(f"{APP_NAME} {__version__}")
    _announce(f"仅本机访问：http://127.0.0.1:{app.port}")
    _announce(f"数据目录：{data_dir}")
    _announce("关闭本页面前的“退出程序”按钮，或关闭此窗口即可停止。")

    if not args.no_browser:
        # Give serve_forever a moment to start before the browser requests the page.
        threading.Timer(0.35, lambda: webbrowser.open(url, new=1)).start()

    try:
        server.serve_forever(poll_interval=0.25)
    except KeyboardInterrupt:
        pass
    finally:
        try:
            server.server_close()
        finally:
            app.cleanup()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
