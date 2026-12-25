from __future__ import annotations

import argparse
import os
import pathlib
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
LAUNCH_LABEL = "com.chongyang.quicktransfer.build"


def log(message: str) -> None:
    print(f"[Mac构建] {message}", flush=True)


def run_checked(command: list[str], cwd: pathlib.Path | None = None) -> None:
    process = subprocess.run(command, cwd=cwd or ROOT)
    if process.returncode != 0:
        raise RuntimeError(f"命令执行失败（退出码 {process.returncode}）：{' '.join(command)}")


def update_mac(configuration: str, install_app: pathlib.Path, launch_mac: bool) -> None:
    log(f"开始构建 macOS 客户端（{configuration}）")
    run_checked(["/usr/bin/python3", str(ROOT / "scripts/build.py"), "mac", "--configuration", configuration])

    built_app = ROOT / "build" / "Build" / "Products" / configuration / "QuickTransferMac.app"
    if not built_app.exists():
        raise FileNotFoundError(f"未找到编译产物：{built_app}")

    log("正在关闭运行中的旧版 Mac 快传")
    subprocess.run(["pkill", "-x", "QuickTransferMac"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(0.5)

    install_app.parent.mkdir(parents=True, exist_ok=True)
    staging_app = install_app.parent / f".{install_app.name}.staging"
    if staging_app.exists():
        shutil.rmtree(staging_app)

    log(f"正在安装新版 Mac 客户端到：{install_app}")
    run_checked(["ditto", str(built_app), str(staging_app)])
    if install_app.exists():
        shutil.rmtree(install_app)
    staging_app.rename(install_app)

    if launch_mac:
        log("正在启动新版 Mac 快传")
        subprocess.run(["open", "-a", str(install_app)], check=False)
    log("macOS 客户端更新完成")


def detect_ios_device(preferred_udid: str, allow_missing: bool = False) -> str | None:
    result = subprocess.run(
        ["xcrun", "devicectl", "list", "devices"],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if result.returncode != 0:
        if allow_missing:
            log(f"检测 iPhone 设备异常，已跳过 iOS 部署：{result.stderr.strip() or result.stdout.strip()}")
            return None
        raise RuntimeError(f"检测 iPhone 设备失败：{result.stderr.strip() or result.stdout.strip()}")

    connected_devices: list[tuple[str, str]] = []
    for line in result.stdout.splitlines():
        if "physical" not in line or "(UDID)" not in line:
            continue
        if "connected" not in line and "available" not in line:
            continue
        match = re.search(r"([0-9A-Fa-f-]{16,})\s+\(UDID\)", line)
        if not match:
            continue
        udid = match.group(1)
        name = line.split(udid)[0].strip()
        connected_devices.append((udid, name))

    for udid, name in connected_devices:
        if udid.lower() == preferred_udid.lower():
            log(f"已检测到目标 iPhone：{name}（{udid}）")
            return udid

    if connected_devices:
        udid, name = connected_devices[0]
        log(f"未匹配到预设 UDID，改用已连接设备：{name}（{udid}）")
        return udid

    if allow_missing:
        log("未检测到在线 iPhone，已跳过 iOS 部署")
        return None
    raise RuntimeError("未检测到已连接的真机 iPhone，请检查数据线连接或确认 Wi-Fi 调试配对状态后重试")


def build_ios_in_desktop_session(configuration: str, device_udid: str) -> pathlib.Path:
    work_dir = ROOT / "work"
    work_dir.mkdir(parents=True, exist_ok=True)
    log_path = work_dir / "ios-desktop-build.log"
    err_path = work_dir / "ios-desktop-build-errors.log"
    exit_path = work_dir / "ios-update-exit.txt"
    runner_path = work_dir / "ios-update-runner.sh"
    plist_path = work_dir / "desktop-build.plist"

    for old in (log_path, err_path, exit_path):
        if old.exists():
            old.unlink()

    runner_script = (
        "#!/bin/sh\n"
        f"cd '{ROOT}' || exit 1\n"
        f"/usr/bin/python3 '{ROOT / 'scripts/build.py'}' ios --configuration '{configuration}' --device '{device_udid}'\n"
        "CODE=$?\n"
        f"printf '%s\\n' \"$CODE\" > '{exit_path}'\n"
        "exit $CODE\n"
    )
    runner_path.write_text(runner_script, encoding="utf-8")
    runner_path.chmod(runner_path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

    gui_domain = f"gui/{os.getuid()}"
    subprocess.run(
        ["launchctl", "bootout", f"{gui_domain}/{LAUNCH_LABEL}"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )

    plist_data = {
        "Label": LAUNCH_LABEL,
        "ProgramArguments": ["/bin/sh", str(runner_path)],
        "WorkingDirectory": str(ROOT),
        "RunAtLoad": True,
        "LimitLoadToSessionType": "Aqua",
        "StandardOutPath": str(log_path),
        "StandardErrorPath": str(err_path),
    }
    plist_path.write_bytes(plistlib.dumps(plist_data))

    log(f"正在 Mac 桌面会话中启动 iOS 签名构建（{configuration}）")
    run_checked(["launchctl", "bootstrap", gui_domain, str(plist_path)])

    deadline = time.monotonic() + 900
    last_heartbeat = time.monotonic()
    printed_markers: set[str] = set()
    try:
        while time.monotonic() < deadline:
            if log_path.exists():
                content = log_path.read_text(encoding="utf-8", errors="replace")
                for marker in ("编译传输核心", "Xcode 工程已生成", "编译原生客户端", "BUILD SUCCEEDED", "编译完成"):
                    if marker in content and marker not in printed_markers:
                        printed_markers.add(marker)
                        log(f"iOS 构建进度：{marker}")
            if exit_path.exists():
                raw = exit_path.read_text(encoding="utf-8", errors="replace").strip()
                if raw:
                    code = int(raw)
                    if code != 0:
                        if log_path.exists():
                            all_lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
                            error_lines = [line for line in all_lines if "error:" in line]
                            for line in error_lines[:30]:
                                print(line, flush=True)
                            for line in all_lines[-20:]:
                                print(line, flush=True)
                        if err_path.exists():
                            for line in err_path.read_text(encoding="utf-8", errors="replace").splitlines()[-20:]:
                                print(line, file=sys.stderr, flush=True)
                        raise RuntimeError(f"iOS 签名构建失败，退出码：{code}")
                    break
            if time.monotonic() - last_heartbeat >= 15:
                log("iOS 签名构建进行中，请稍候...")
                last_heartbeat = time.monotonic()
            time.sleep(1.5)
        else:
            raise RuntimeError("iOS 签名构建超时（超过 15 分钟），请检查 Mac 桌面是否弹出钥匙串授权框")
    finally:
        subprocess.run(
            ["launchctl", "bootout", f"{gui_domain}/{LAUNCH_LABEL}"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

    built_app = ROOT / "build" / "Build" / "Products" / f"{configuration}-iphoneos" / "QuickTransferiOS.app"
    if not built_app.exists():
        raise FileNotFoundError(f"未找到 iOS 编译产物：{built_app}")
    return built_app


def update_ios(
    configuration: str,
    preferred_device: str,
    bundle_id: str,
    launch_ios: bool,
    skip_if_offline: bool = False,
) -> None:
    device_udid = detect_ios_device(preferred_device, allow_missing=skip_if_offline)
    if device_udid is None:
        return
    built_app = build_ios_in_desktop_session(configuration, device_udid)

    log("正在将新版快传安装到 iPhone")
    run_checked(["xcrun", "devicectl", "device", "install", "app", "--device", device_udid, str(built_app)])
    log("iPhone 安装成功")

    if launch_ios:
        log("正在尝试在 iPhone 上启动新版快传")
        result = subprocess.run(
            ["xcrun", "devicectl", "device", "process", "launch", "--device", device_udid, "--terminate-existing", bundle_id],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        if result.returncode == 0:
            log("已在 iPhone 上启动新版快传")
        else:
            log("iPhone 安装已完成，但设备当前可能处于锁屏状态未能自动拉起，请在手机上手动打开快传")


def main() -> int:
    parser = argparse.ArgumentParser(description="在 Mac 上构建并更新 Mac 与 iOS 快传客户端")
    parser.add_argument("--target", choices=["all", "mac", "ios"], default="all")
    parser.add_argument("--configuration", choices=["Debug", "Release"], default="Release")
    parser.add_argument("--mac-app", default="/Users/chongyang/Applications/QuickTransfer.app")
    parser.add_argument("--ios-device", default="00008150-000215CC0E78401C")
    parser.add_argument("--ios-bundle-id", default="com.chongyang.quicktransfer.ios")
    parser.add_argument("--no-launch-mac", action="store_true")
    parser.add_argument("--no-launch-ios", action="store_true")
    parser.add_argument("--skip-offline-ios", action="store_true")
    args = parser.parse_args()

    try:
        if args.target in ("all", "mac"):
            update_mac(args.configuration, pathlib.Path(args.mac_app), not args.no_launch_mac)
        if args.target in ("all", "ios"):
            update_ios(
                args.configuration,
                args.ios_device,
                args.ios_bundle_id,
                not args.no_launch_ios,
                skip_if_offline=args.skip_offline_ios,
            )
        return 0
    except Exception as error:
        log(f"执行失败：{error}")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
