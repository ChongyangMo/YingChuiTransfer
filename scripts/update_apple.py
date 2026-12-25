from __future__ import annotations

import argparse
import io
import json
import pathlib
import subprocess
import sys
import tarfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
CONFIG_PATH = ROOT / "scripts" / "apple_deploy.json"

SYNC_DIRECTORIES = [
    "apple",
    "core/src",
    "core/include",
    "scripts",
    "QuickTransfer.xcodeproj",
]
SYNC_FILES = [
    "core/Cargo.toml",
    "core/Cargo.lock",
]
EXCLUDED_PARTS = {"__pycache__", ".DS_Store", "xcuserdata"}


def configure_console() -> None:
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")


def log(message: str) -> None:
    print(f"[快传更新] {message}", flush=True)


def load_config() -> dict:
    if not CONFIG_PATH.exists():
        raise FileNotFoundError(f"未找到配置文件：{CONFIG_PATH}")
    return json.loads(CONFIG_PATH.read_text(encoding="utf-8"))


def expand_home(raw_path: str) -> pathlib.Path:
    if raw_path.startswith("~/") or raw_path.startswith("~\\"):
        return pathlib.Path.home() / raw_path[2:]
    return pathlib.Path(raw_path)


def collect_candidate_hosts(config: dict, manual_host: str | None) -> list[str]:
    candidates: list[str] = []
    if manual_host:
        candidates.append(manual_host.strip())
    for host in config.get("hosts", []):
        value = str(host).strip()
        if value and value not in candidates:
            candidates.append(value)

    known_path = expand_home(config.get("known_peers_path", ""))
    if known_path.is_file():
        try:
            peers = json.loads(known_path.read_text(encoding="utf-8"))
            if isinstance(peers, dict):
                for peer in peers.values():
                    if not isinstance(peer, dict):
                        continue
                    if peer.get("mobile") is True:
                        continue
                    host = str(peer.get("host", "")).strip()
                    if host and host not in candidates:
                        candidates.append(host)
        except Exception as error:
            log(f"读取已知设备地址失败，将仅使用配置地址：{error}")
    return candidates


def build_ssh_base(user: str, host: str, identity_file: pathlib.Path, connect_timeout: int = 4) -> list[str]:
    command = [
        "ssh",
        "-o",
        "BatchMode=yes",
        "-o",
        "StrictHostKeyChecking=accept-new",
        "-o",
        f"ConnectTimeout={connect_timeout}",
    ]
    if identity_file.is_file():
        command.extend(["-i", str(identity_file), "-o", "IdentitiesOnly=yes"])
    command.append(f"{user}@{host}")
    return command


def resolve_mac_host(config: dict, manual_host: str | None) -> tuple[str, list[str]]:
    user = str(config["user"]).strip()
    identity_file = expand_home(str(config.get("identity_file", "")))
    candidates = collect_candidate_hosts(config, manual_host)
    if not candidates:
        raise RuntimeError("配置文件中未设置可用的 Mac 地址")

    log(f"正在探测 Mac 连接（候选地址：{', '.join(candidates)}）")
    for host in candidates:
        ssh_base = build_ssh_base(user, host, identity_file, connect_timeout=4)
        result = subprocess.run(
            ssh_base + ["echo ok"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if result.returncode == 0:
            log(f"已连接到 Mac：{user}@{host}")
            return host, build_ssh_base(user, host, identity_file, connect_timeout=10)
    raise RuntimeError(f"无法通过 SSH 连接到 Mac（已尝试：{', '.join(candidates)}），请检查网线或无线局域网连接")


def create_source_archive() -> tuple[bytes, int]:
    buffer = io.BytesIO()
    file_count = 0
    with tarfile.open(fileobj=buffer, mode="w:gz") as archive:
        for rel_file in SYNC_FILES:
            full_path = ROOT / rel_file
            if full_path.is_file():
                archive.add(full_path, arcname=rel_file)
                file_count += 1
        for rel_dir in SYNC_DIRECTORIES:
            base_dir = ROOT / rel_dir
            if not base_dir.exists():
                continue
            for item in sorted(base_dir.rglob("*")):
                if not item.is_file():
                    continue
                if any(part in EXCLUDED_PARTS for part in item.parts):
                    continue
                arcname = item.relative_to(ROOT).as_posix()
                archive.add(item, arcname=arcname)
                file_count += 1
    return buffer.getvalue(), file_count


def sync_sources(ssh_base: list[str], remote_dir: str) -> None:
    log("正在打包本地源码（apple、core、scripts、Xcode 工程）")
    payload, file_count = create_source_archive()
    size_kb = len(payload) / 1024
    log(f"共打包 {file_count} 个文件（{size_kb:.1f} KB），正在同步到 Mac：{remote_dir}")
    clean_dirs = " ".join(f"'{remote_dir}/{d}'" for d in ("apple", "core/src", "core/include", "QuickTransfer.xcodeproj"))
    remote_cmd = f"mkdir -p '{remote_dir}' && rm -rf {clean_dirs} && tar -xzf - -C '{remote_dir}'"
    process = subprocess.run(ssh_base + [remote_cmd], input=payload)
    if process.returncode != 0:
        raise RuntimeError(f"同步源码到 Mac 失败，退出码：{process.returncode}")
    log("源码同步完成")


def run_remote_update(ssh_base: list[str], config: dict, target: str, configuration: str) -> None:
    remote_dir = str(config["remote_dir"]).rstrip("/")
    remote_script = f"{remote_dir}/scripts/mac_update_apple.py"
    remote_args = [
        "/usr/bin/python3",
        "-u",
        remote_script,
        "--target",
        target,
        "--configuration",
        configuration,
        "--mac-app",
        str(config["mac_install_app"]),
        "--ios-device",
        str(config["ios_device"]),
        "--ios-bundle-id",
        str(config["ios_bundle_id"]),
    ]
    if not config.get("launch_mac", True):
        remote_args.append("--no-launch-mac")
    if not config.get("launch_ios", True):
        remote_args.append("--no-launch-ios")

    quoted = " ".join(f"'{arg}'" for arg in remote_args)
    log("开始在 Mac 端执行构建与安装")
    process = subprocess.run(ssh_base + [quoted])
    if process.returncode != 0:
        raise RuntimeError(f"Mac 端更新失败，退出码：{process.returncode}")


def main() -> int:
    configure_console()
    parser = argparse.ArgumentParser(description="从 Windows 同步源码并更新 Mac 与 iOS 快传客户端")
    parser.add_argument("target", nargs="?", choices=["all", "mac", "ios"], default="all")
    parser.add_argument("--host", default=None)
    parser.add_argument("--configuration", choices=["Debug", "Release"], default=None)
    parser.add_argument("--skip-sync", action="store_true")
    args = parser.parse_args()

    try:
        config = load_config()
        configuration = args.configuration or str(config.get("configuration", "Release"))
        _, ssh_base = resolve_mac_host(config, args.host)
        if not args.skip_sync:
            sync_sources(ssh_base, str(config["remote_dir"]))
        else:
            log("已跳过源码同步，直接使用 Mac 现有代码构建")
        run_remote_update(ssh_base, config, args.target, configuration)
        log("全部更新流程已完成")
        return 0
    except Exception as error:
        log(f"更新中断：{error}")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
