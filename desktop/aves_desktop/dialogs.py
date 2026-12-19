"""Native desktop helpers: folder picker and reveal-in-Explorer."""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path


def choose_folder_dialog() -> str:
    """Open the native Windows folder picker (PowerShell Forms fallback on other OS)."""
    if os.name == "nt":
        script = (
            "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8;"
            "Add-Type -AssemblyName System.Windows.Forms;"
            "$owner=New-Object System.Windows.Forms.Form;"
            "$owner.TopMost=$true;$owner.ShowInTaskbar=$false;$owner.Opacity=0;$owner.Show();"
            "$d=New-Object System.Windows.Forms.FolderBrowserDialog;"
            "$d.Description='选择存放二次元美图的文件夹';"
            "$d.ShowNewFolderButton=$false;"
            "if($d.ShowDialog($owner) -eq [System.Windows.Forms.DialogResult]::OK)"
            "{[Console]::Out.WriteLine($d.SelectedPath)};"
            "$owner.Close();"
        )
        creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
        try:
            result = subprocess.run(
                [
                    "powershell.exe",
                    "-NoProfile",
                    "-STA",
                    "-Command",
                    script,
                ],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=300,
                creationflags=creationflags,
            )
            if result.returncode == 0:
                lines = [line.strip() for line in result.stdout.splitlines() if line.strip()]
                return lines[-1] if lines else ""
        except Exception:  # noqa: BLE001
            pass
    try:
        import tkinter as tk
        from tkinter import filedialog

        root = tk.Tk()
        root.withdraw()
        root.attributes("-topmost", True)
        selected = filedialog.askdirectory(title="选择存放二次元美图的文件夹")
        root.destroy()
        return selected or ""
    except Exception:  # noqa: BLE001
        return ""


def reveal_in_folder(path: Path | str) -> None:
    """Show a file selected in Windows Explorer or the platform file manager."""
    target = Path(path).resolve()
    if os.name == "nt":
        subprocess.Popen(["explorer", "/select,", str(target)])
    elif sys.platform == "darwin":
        subprocess.Popen(["open", "-R", str(target)])
    else:
        subprocess.Popen(["xdg-open", str(target.parent)])


__all__ = ["choose_folder_dialog", "reveal_in_folder"]
