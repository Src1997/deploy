"""MT5 local collector guard (user-session, no admin privileges required).

Portable copy deployed with the deploy toolbox. Runs in the logged-in desktop
session; checks /health every 60s and restarts the collector if it is down.

Usage:
  pythonw.exe mt5-local-collector-guard.py --root D:\\mt5-local-collector --loop
  python.exe  mt5-local-collector-guard.py --root D:\\mt5-local-collector  # one-shot

Install / scheduled task registration:
  scripts/ops/install-mt5-local-collector.ps1

Notes:
  - Token is read from <root>\\start_collector.bat (single source of truth, never git).
  - NO_PROXY mirrors start_collector.bat so WireGuard internal uploads bypass proxy.
  - Process enumeration uses Toolhelp32 (no tasklist/sc.exe, no GBK decode issues).
  - Named mutex keeps one guard loop per collector root per Windows session.
  - Keep this file ASCII-only (Windows PowerShell / Python on GBK consoles).
"""

from __future__ import annotations

import argparse
import ctypes
import hashlib
import os
import re
import socket
import subprocess
import sys
import time
import urllib.request
from ctypes import wintypes
from datetime import datetime
from pathlib import Path

CREATE_NO_WINDOW = 0x08000000
DETACHED_PROCESS = 0x00000008
CREATE_NEW_PROCESS_GROUP = 0x00000200
ERROR_ALREADY_EXISTS = 183
TH32CS_SNAPPROCESS = 0x00000002
INTERVAL_SEC = 60


class PROCESSENTRY32W(ctypes.Structure):
    _fields_ = [
        ("dwSize", wintypes.DWORD),
        ("cntUsage", wintypes.DWORD),
        ("th32ProcessID", wintypes.DWORD),
        ("th32DefaultHeapID", ctypes.c_size_t),
        ("th32ModuleID", wintypes.DWORD),
        ("cntThreads", wintypes.DWORD),
        ("th32ParentProcessID", wintypes.DWORD),
        ("pcPriClassBase", ctypes.c_long),
        ("dwFlags", wintypes.DWORD),
        ("szExeFile", wintypes.WCHAR * 260),
    ]


def list_processes() -> dict[int, str]:
    """Enumerate processes via Toolhelp32 (no tasklist/sc.exe, no GBK decoding)."""
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    k32.CreateToolhelp32Snapshot.argtypes = [wintypes.DWORD, wintypes.DWORD]
    k32.CreateToolhelp32Snapshot.restype = ctypes.c_void_p
    k32.CloseHandle.argtypes = [ctypes.c_void_p]
    k32.Process32FirstW.argtypes = [ctypes.c_void_p, ctypes.POINTER(PROCESSENTRY32W)]
    k32.Process32FirstW.restype = wintypes.BOOL
    k32.Process32NextW.argtypes = [ctypes.c_void_p, ctypes.POINTER(PROCESSENTRY32W)]
    k32.Process32NextW.restype = wintypes.BOOL
    snap = k32.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
    if not snap or snap == ctypes.c_void_p(-1).value:
        return {}
    try:
        entry = PROCESSENTRY32W()
        entry.dwSize = ctypes.sizeof(entry)
        found: dict[int, str] = {}
        if k32.Process32FirstW(snap, ctypes.byref(entry)):
            while True:
                found[entry.th32ProcessID] = entry.szExeFile.lower()
                if not k32.Process32NextW(snap, ctypes.byref(entry)):
                    break
        return found
    finally:
        k32.CloseHandle(snap)


class Guard:
    def __init__(self, root: Path, port: int = 9099) -> None:
        self.root = root
        self.port = port
        self.py = root / ".venv" / "Scripts" / "python.exe"
        self.bat = root / "start_collector.bat"
        self.log_path = root / "logs" / "guard.log"
        self.out_log = root / "logs" / "guard-start.out.log"
        self.pid_file = root / "logs" / "guard-collector.pid"
        self.health_url = f"http://127.0.0.1:{port}/health"

    def log(self, msg: str) -> None:
        line = f"{datetime.now():%Y-%m-%d %H:%M:%S} {msg}"
        try:
            self.log_path.parent.mkdir(parents=True, exist_ok=True)
            with self.log_path.open("a", encoding="utf-8") as fh:
                fh.write(line + "\n")
        except OSError:
            pass

    def healthy(self) -> bool:
        try:
            with urllib.request.urlopen(self.health_url, timeout=3) as resp:
                return resp.status == 200
        except Exception:
            return False

    def port_open(self) -> bool:
        try:
            with socket.create_connection(("127.0.0.1", self.port), timeout=1):
                return True
        except OSError:
            return False

    def pid_alive(self, pid: int) -> bool:
        return pid in list_processes()

    def terminal_running(self) -> bool:
        return "terminal64.exe" in list_processes().values()

    def read_token(self) -> str:
        try:
            for line in self.bat.read_text(encoding="utf-8", errors="replace").splitlines():
                m = re.match(r"^\s*set\s+MT5_BRIDGE_UPLOADER_TOKEN=(.+?)\s*$", line, re.I)
                if m:
                    return m.group(1).strip()
        except OSError:
            pass
        return ""

    def start_collector(self) -> None:
        token = self.read_token()
        if not token:
            self.log("MISSING token in start_collector.bat")
            return
        env = os.environ.copy()
        # Mirror start_collector.bat: bypass global/clash proxy for WireGuard target.
        env["NO_PROXY"] = "10.10.0.0/24,10.10.0.2,127.0.0.1,localhost,::1"
        env["no_proxy"] = env["NO_PROXY"]
        env["MT5_BRIDGE_UPLOADER_TOKEN"] = token
        self.out_log.parent.mkdir(parents=True, exist_ok=True)
        with self.out_log.open("ab") as out:
            proc = subprocess.Popen(
                [str(self.py), "svc_entry.py", "debug"],
                cwd=str(self.root),
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=out,
                stderr=subprocess.STDOUT,
                creationflags=DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP | CREATE_NO_WINDOW,
                close_fds=True,
            )
        self.pid_file.write_text(str(proc.pid), encoding="ascii")
        self.log(f"STARTED collector pid={proc.pid}")

    def check(self) -> None:
        if self.healthy():
            return
        if self.port_open():
            return  # starting up
        try:
            pid = int(self.pid_file.read_text(encoding="ascii").strip())
            if self.pid_alive(pid):
                return
        except (OSError, ValueError):
            pass
        if not self.terminal_running():
            self.log("SKIP: MT5 terminal64.exe not running; retry next cycle")
            return
        if not self.py.exists():
            self.log(f"MISSING python: {self.py}")
            return
        self.start_collector()


def acquire_single_instance(root: Path) -> None:
    """Keep one guard loop per collector root per Windows session (named mutex)."""
    digest = hashlib.md5(str(root).lower().encode("utf-8")).hexdigest()[:8]
    name = f"Local\\MT5LocalCollectorGuard_{digest}"
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.CreateMutexW.argtypes = [wintypes.LPVOID, wintypes.BOOL, wintypes.LPCWSTR]
    kernel32.CreateMutexW.restype = wintypes.HANDLE
    handle = kernel32.CreateMutexW(None, False, name)
    if ctypes.get_last_error() == ERROR_ALREADY_EXISTS:
        sys.exit(0)
    globals()["_GUARD_MUTEX"] = handle


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=os.environ.get("MT5_LOCAL_COLLECTOR_ROOT", r"D:\mt5-local-collector"),
                    help="collector installation directory")
    ap.add_argument("--port", type=int, default=9099, help="collector /health port")
    ap.add_argument("--loop", action="store_true", help="run forever, checking every 60s")
    args = ap.parse_args()
    root = Path(args.root).resolve()
    acquire_single_instance(root)
    guard = Guard(root, args.port)
    if args.loop:
        guard.log("LOOP START")
        while True:
            try:
                guard.check()
            except Exception as exc:
                guard.log(f"ERROR: {exc}")
            time.sleep(INTERVAL_SEC)
    else:
        guard.check()


if __name__ == "__main__":
    main()
