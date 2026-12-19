"""PyInstaller entry point for the standalone PC executable."""

from aves_desktop.__main__ import main


if __name__ == "__main__":
    raise SystemExit(main())
