"""Native desktop helpers: folder picker and reveal-in-Explorer."""

from __future__ import annotations

import logging
import os
import shutil
import subprocess
import sys
from pathlib import Path

log = logging.getLogger(__name__)


class FolderDialogError(RuntimeError):
    """Raised when the system folder chooser cannot be opened."""


def _powershell_executable() -> str | None:
    """Return the absolute Windows PowerShell path when available."""
    if os.name != "nt":
        return None
    system_root = os.environ.get("SystemRoot") or r"C:\Windows"
    candidates = (
        Path(system_root) / "System32" / "WindowsPowerShell" / "v1.0" / "powershell.exe",
        Path(system_root) / "Sysnative" / "WindowsPowerShell" / "v1.0" / "powershell.exe",
    )
    for candidate in candidates:
        if candidate.is_file():
            return str(candidate)
    return shutil.which("powershell.exe") or shutil.which("powershell")


def _choose_folder_powershell() -> str:
    """Open a WinForms folder picker and explicitly promote it above the browser."""
    powershell = _powershell_executable()
    if not powershell:
        raise FolderDialogError("找不到 Windows PowerShell，无法打开系统文件夹选择窗口")
    script = r'''
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
try {
  Add-Type -AssemblyName System.Windows.Forms
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class AvesDialogWin32 {
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int cmd);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  public static void BringToFront(IntPtr handle) {
    SetWindowPos(handle, new IntPtr(-1), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0040);
    ShowWindow(handle, 5);
    SetForegroundWindow(handle);
  }
}
'@
  $owner = New-Object System.Windows.Forms.Form
  $owner.ShowInTaskbar = $false
  $owner.Opacity = 0
  $owner.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
  $owner.Show()
  [AvesDialogWin32]::BringToFront($owner.Handle)
  [System.Windows.Forms.Application]::DoEvents()
  $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
  $dialog.Description = '选择存放二次元美图的文件夹'
  $dialog.ShowNewFolderButton = $true
  try {
    if ($dialog.ShowDialog($owner) -eq [System.Windows.Forms.DialogResult]::OK) {
      [Console]::Out.WriteLine($dialog.SelectedPath)
    }
  } finally {
    $owner.Close()
    $owner.Dispose()
  }
} catch {
  [Console]::Error.WriteLine($_.Exception.Message)
  exit 1
}
'''
    creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    try:
        result = subprocess.run(
            [powershell, "-NoLogo", "-NoProfile", "-NonInteractive", "-STA", "-WindowStyle", "Hidden", "-Command", script],
            capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=1800,
            creationflags=creationflags,
        )
    except subprocess.TimeoutExpired as exc:
        raise FolderDialogError("等待选择文件夹超时") from exc
    except OSError as exc:
        raise FolderDialogError(f"无法启动 Windows PowerShell：{exc}") from exc
    if result.returncode != 0:
        detail = (result.stderr or result.stdout or "").strip().splitlines()
        raise FolderDialogError(detail[-1] if detail else f"PowerShell 退出码 {result.returncode}")
    lines = [line.strip() for line in result.stdout.splitlines() if line.strip()]
    return lines[-1] if lines else ""


def _choose_folder_shell32() -> str:
    """Direct Win32 shell fallback that does not depend on spawning PowerShell."""
    import ctypes
    from ctypes import wintypes

    class BrowseInfoW(ctypes.Structure):
        _fields_ = [
            ("hwndOwner", wintypes.HWND), ("pidlRoot", ctypes.c_void_p),
            ("pszDisplayName", wintypes.LPWSTR), ("lpszTitle", wintypes.LPCWSTR),
            ("ulFlags", wintypes.UINT), ("lpfn", ctypes.c_void_p),
            ("lParam", wintypes.LPARAM), ("iImage", ctypes.c_int),
        ]

    shell32 = ctypes.windll.shell32
    ole32 = ctypes.windll.ole32
    shell32.SHBrowseForFolderW.argtypes = [ctypes.POINTER(BrowseInfoW)]
    shell32.SHBrowseForFolderW.restype = ctypes.c_void_p
    shell32.SHGetPathFromIDListW.argtypes = [ctypes.c_void_p, wintypes.LPWSTR]
    shell32.SHGetPathFromIDListW.restype = wintypes.BOOL
    ole32.CoTaskMemFree.argtypes = [ctypes.c_void_p]
    ole32.CoTaskMemFree.restype = None
    hresult = int(ole32.CoInitializeEx(None, 0x2))
    com_initialized = hresult in (0, 1)
    if hresult < 0 and hresult != -2147417850:
        raise FolderDialogError(f"无法初始化 Windows 文件夹选择器（0x{hresult & 0xFFFFFFFF:08X}）")
    try:
        display_name = ctypes.create_unicode_buffer(32768)
        info = BrowseInfoW(None, None, ctypes.cast(display_name, wintypes.LPWSTR),
                           "选择存放二次元美图的文件夹", 0x51, None, 0, 0)
        pidl = shell32.SHBrowseForFolderW(ctypes.byref(info))
        if not pidl:
            return ""
        try:
            selected = ctypes.create_unicode_buffer(32768)
            if not shell32.SHGetPathFromIDListW(pidl, selected):
                raise FolderDialogError("无法读取所选文件夹路径")
            return selected.value
        finally:
            ole32.CoTaskMemFree(pidl)
    finally:
        if com_initialized:
            ole32.CoUninitialize()


def choose_folder_dialog() -> str:
    """Open a native folder picker and always bring it above the browser window."""
    if os.name == "nt":
        errors: list[str] = []
        try:
            return _choose_folder_powershell()
        except Exception as exc:  # noqa: BLE001
            errors.append(f"PowerShell 选择器：{exc}")
            log.warning("PowerShell folder picker failed: %s", str(exc)[:300])
        try:
            return _choose_folder_shell32()
        except Exception as exc:  # noqa: BLE001
            errors.append(f"系统选择器：{exc}")
            log.warning("Win32 folder picker failed: %s", str(exc)[:300])
        raise FolderDialogError("无法打开系统文件夹选择窗口：" + "；".join(errors))
    try:
        import tkinter as tk
        from tkinter import filedialog

        root = tk.Tk()
        root.withdraw()
        root.attributes("-topmost", True)
        selected = filedialog.askdirectory(title="选择存放二次元美图的文件夹")
        root.destroy()
        return selected or ""
    except Exception as exc:  # noqa: BLE001
        raise FolderDialogError(f"无法打开系统文件夹选择窗口：{exc}") from exc


def reveal_in_folder(path: Path | str) -> None:
    """Show a file selected in Windows Explorer or the platform file manager."""
    target = Path(path).resolve()
    if os.name == "nt":
        subprocess.Popen(["explorer", "/select,", str(target)])
    elif sys.platform == "darwin":
        subprocess.Popen(["open", "-R", str(target)])
    else:
        subprocess.Popen(["xdg-open", str(target.parent)])


__all__ = ["FolderDialogError", "choose_folder_dialog", "reveal_in_folder"]
