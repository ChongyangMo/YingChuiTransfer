"""Windows 端编译、杀旧进程、替换程序并重启的部署模块。"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import time
from pathlib import Path

from runner import log, run_streamed

ROOT = Path(__file__).resolve().parents[2]
BUILD_CONFIG_PATH = ROOT / "windows" / "build.json"
PROJECT_PATH = ROOT / "windows" / "QuickTransfer.csproj"
TARGET_PROCESS_NAMES = ("QuickTransfer.exe", "QuickTransfer.Desktop.exe")


def load_build_config() -> dict:
    if not BUILD_CONFIG_PATH.is_file():
        raise FileNotFoundError(f"未找到 Windows 构建配置文件：{BUILD_CONFIG_PATH}")
    return json.loads(BUILD_CONFIG_PATH.read_text(encoding="utf-8"))


def is_quicktransfer_running() -> bool:
    for name in TARGET_PROCESS_NAMES:
        result = subprocess.run(
            ["tasklist", "/FI", f"IMAGENAME eq {name}", "/NH"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        if name.lower() in result.stdout.lower():
            return True
    return False


def stop_running_windows_app(tag: str) -> bool:
    was_running = is_quicktransfer_running()
    if was_running:
        log(tag, "检测到旧版快传正在运行，正在强制结束旧进程")
    else:
        log(tag, "正在清理可能残留的旧版快传进程")

    for name in TARGET_PROCESS_NAMES:
        subprocess.run(
            ["taskkill", "/F", "/IM", name],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )

    deadline = time.monotonic() + 8.0
    while time.monotonic() < deadline:
        if not is_quicktransfer_running():
            break
        time.sleep(0.2)
    return was_running


def move_to_recycle_bin(path: Path) -> bool:
    escaped = str(path).replace("'", "''")
    ps_script = (
        "Add-Type -AssemblyName Microsoft.VisualBasic; "
        f"[Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile('{escaped}', "
        "'OnlyErrorDialogs', 'SendToRecycleBin')"
    )
    result = subprocess.run(
        ["powershell", "-NoProfile", "-Command", ps_script],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    return result.returncode == 0 and not path.exists()


def replace_executable(source_exe: Path, target_exe: Path, tag: str) -> None:
    target_exe.parent.mkdir(parents=True, exist_ok=True)
    temp_target = target_exe.with_name(f".{target_exe.name}.new")
    if temp_target.exists():
        temp_target.unlink()
    shutil.copy2(source_exe, temp_target)

    last_error: Exception | None = None
    for attempt in range(1, 6):
        try:
            if target_exe.exists():
                try:
                    os.replace(temp_target, target_exe)
                    return
                except PermissionError:
                    stop_running_windows_app(tag)
                    time.sleep(0.4)
                    if target_exe.exists():
                        try:
                            target_exe.unlink()
                        except PermissionError:
                            move_to_recycle_bin(target_exe)
            os.replace(temp_target, target_exe)
            return
        except Exception as error:
            last_error = error
            log(tag, f"替换程序遇到文件占用（第 {attempt}/5 次重试）：{error}")
            stop_running_windows_app(tag)
            time.sleep(0.5)

    if temp_target.exists():
        try:
            temp_target.unlink()
        except OSError:
            pass
    raise RuntimeError(f"替换目标程序失败：{target_exe}（{last_error}）")


def launch_windows_app(target_exe: Path, tag: str) -> None:
    log(tag, f"正在启动新版 Windows 快传：{target_exe}")
    creationflags = (
        getattr(subprocess, "DETACHED_PROCESS", 0x00000008)
        | getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0x00000200)
    )
    subprocess.Popen(
        [str(target_exe)],
        cwd=str(target_exe.parent),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        creationflags=creationflags,
        close_fds=True,
    )


def deploy_windows(
    *,
    configuration: str = "Release",
    skip_core: bool = False,
    launch_app: bool = True,
    tag: str = "Windows",
) -> dict:
    started = time.perf_counter()
    cfg = load_build_config()
    cargo = str(cfg.get("cargo", "")).strip()
    dotnet = str(cfg.get("dotnet", "")).strip()
    toolchain = str(cfg.get("toolchain", "")).strip()

    if not skip_core:
        if not cargo or not Path(cargo).is_file():
            raise FileNotFoundError(f"未找到 Cargo 可执行文件：{cargo}")
        cargo_cmd = [cargo]
        if toolchain:
            cargo_cmd.append(f"+{toolchain}")
        cargo_cmd.extend(["build", "--release"])
        log(tag, "开始编译 Rust 共享传输核心")
        run_streamed(cargo_cmd, tag=tag, cwd=ROOT / "core")
    else:
        log(tag, "已跳过 Rust 核心编译")

    if not dotnet or not Path(dotnet).is_file():
        raise FileNotFoundError(f"未找到 dotnet 可执行文件：{dotnet}")

    staging_dir = ROOT / "build" / "windows" / "x64" / f".staging-{configuration}"
    if staging_dir.exists():
        shutil.rmtree(staging_dir, ignore_errors=True)
    staging_dir.mkdir(parents=True, exist_ok=True)

    log(tag, f"开始发布 Windows 原生客户端（{configuration}）")
    publish_cmd = [
        dotnet,
        "publish",
        str(PROJECT_PATH),
        "-c",
        configuration,
        "-r",
        "win-x64",
        "--self-contained",
        "true",
        "-o",
        str(staging_dir),
    ]
    run_streamed(publish_cmd, tag=tag, cwd=ROOT)

    built_exe = staging_dir / "QuickTransfer.Desktop.exe"
    if not built_exe.is_file():
        built_exe = staging_dir / "QuickTransfer.exe"
    if not built_exe.is_file():
        raise FileNotFoundError(f"未找到发布后的可执行文件：{staging_dir}")

    output_dir = ROOT / "build" / "windows" / "x64" / configuration
    target_exe = output_dir / "QuickTransfer.exe"

    stop_running_windows_app(tag)
    log(tag, f"正在替换新版程序到：{target_exe}")
    replace_executable(built_exe, target_exe, tag)

    stale_desktop_exe = output_dir / "QuickTransfer.Desktop.exe"
    if stale_desktop_exe.exists():
        try:
            stale_desktop_exe.unlink()
        except OSError:
            pass

    shutil.rmtree(staging_dir, ignore_errors=True)

    if launch_app:
        launch_windows_app(target_exe, tag)

    elapsed = time.perf_counter() - started
    log(tag, f"Windows 端更新部署完成，耗时 {elapsed:.1f} 秒")
    return {
        "status": "updated",
        "exe": str(target_exe),
        "elapsed": elapsed,
    }
