"""一键更新部署公共执行器与线程安全中文日志。"""

from __future__ import annotations

import subprocess
import sys
import threading
import time
from pathlib import Path

_PRINT_LOCK = threading.Lock()


def configure_console() -> None:
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")


def log(tag: str, message: str) -> None:
    stamp = time.strftime("%H:%M:%S")
    with _PRINT_LOCK:
        print(f"[{stamp}][{tag}] {message}", flush=True)


def run_streamed(
    args: list[str],
    *,
    tag: str,
    cwd: Path | None = None,
) -> None:
    proc = subprocess.Popen(
        args,
        cwd=str(cwd) if cwd else None,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    assert proc.stdout is not None
    tail: list[str] = []
    for raw in proc.stdout:
        line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
        if line:
            log(tag, line)
            tail.append(line)
            if len(tail) > 25:
                tail.pop(0)
    code = proc.wait()
    if code != 0:
        raise RuntimeError(f"命令执行失败（退出码 {code}）：{' '.join(args)}")
