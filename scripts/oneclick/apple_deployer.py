"""Apple 端（macOS 与 iOS）源码同步与在线设备部署模块。"""

from __future__ import annotations

import io
import json
import subprocess
import tarfile
import time
from pathlib import Path

from runner import log, run_streamed

ROOT = Path(__file__).resolve().parents[2]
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


def load_config() -> dict:
    if not CONFIG_PATH.is_file():
        raise FileNotFoundError(f"未找到 Apple 部署配置文件：{CONFIG_PATH}")
    return json.loads(CONFIG_PATH.read_text(encoding="utf-8"))


def expand_home(raw_path: str) -> Path:
    if raw_path.startswith("~/") or raw_path.startswith("~\\"):
        return Path.home() / raw_path[2:]
    return Path(raw_path)


def collect_candidate_hosts(config: dict, manual_host: str | None, tag: str) -> list[str]:
    candidates: list[str] = []
    if manual_host:
        candidates.append(manual_host.strip())
    for host in config.get("hosts", []):
        value = str(host).strip()
        if value and value not in candidates:
            candidates.append(value)

    known_path = expand_home(str(config.get("known_peers_path", "")))
    if known_path.is_file():
        try:
            peers = json.loads(known_path.read_text(encoding="utf-8"))
            if isinstance(peers, dict):
                for peer in peers.values():
                    if not isinstance(peer, dict) or peer.get("mobile") is True:
                        continue
                    host = str(peer.get("host", "")).strip()
                    if host and host not in candidates:
                        candidates.append(host)
        except Exception as error:
            log(tag, f"读取已知设备地址失败，将仅使用配置地址：{error}")
    return candidates


def build_ssh_base(user: str, host: str, identity_file: Path, connect_timeout: int = 4) -> list[str]:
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


def resolve_mac_host(config: dict, manual_host: str | None, tag: str) -> tuple[str | None, list[str] | None, list[str]]:
    user = str(config["user"]).strip()
    identity_file = expand_home(str(config.get("identity_file", "")))
    candidates = collect_candidate_hosts(config, manual_host, tag)
    if not candidates:
        return None, None, []

    log(tag, f"正在探测在线 Mac（候选地址：{', '.join(candidates)}）")
    for host in candidates:
        ssh_base = build_ssh_base(user, host, identity_file, connect_timeout=4)
        result = subprocess.run(
            ssh_base + ["echo ok"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if result.returncode == 0:
            log(tag, f"已连接到在线 Mac：{user}@{host}")
            return host, build_ssh_base(user, host, identity_file, connect_timeout=10), candidates
    return None, None, candidates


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


def sync_sources(ssh_base: list[str], remote_dir: str, tag: str) -> None:
    log(tag, "正在打包最新源码并同步到 Mac（清理远端旧源码目录避免残留文件）")
    payload, file_count = create_source_archive()
    size_kb = len(payload) / 1024
    log(tag, f"共打包 {file_count} 个文件（{size_kb:.1f} KB），目标目录：{remote_dir}")
    clean_dirs = " ".join(f"'{remote_dir}/{d}'" for d in ("apple", "core/src", "core/include", "QuickTransfer.xcodeproj"))
    remote_cmd = f"mkdir -p '{remote_dir}' && rm -rf {clean_dirs} && tar -xzf - -C '{remote_dir}'"
    process = subprocess.run(ssh_base + [remote_cmd], input=payload)
    if process.returncode != 0:
        raise RuntimeError(f"同步源码到 Mac 失败，退出码：{process.returncode}")
    log(tag, "源码同步完成")


def deploy_apple(
    *,
    apple_target: str = "all",
    configuration: str | None = None,
    manual_host: str | None = None,
    skip_sync: bool = False,
    only_online: bool = True,
    launch_apps: bool = True,
    tag: str = "Apple",
) -> dict:
    started = time.perf_counter()
    config = load_config()
    build_config = configuration or str(config.get("configuration", "Release"))
    host, ssh_base, candidates = resolve_mac_host(config, manual_host, tag)

    if ssh_base is None:
        message = f"未检测到在线 Mac（已尝试：{', '.join(candidates) if candidates else '无候选地址'}）"
        if only_online:
            log(tag, f"{message}，已跳过 Apple 端部署")
            return {
                "status": "skipped",
                "reason": message,
                "elapsed": time.perf_counter() - started,
            }
        raise RuntimeError(message)

    remote_dir = str(config["remote_dir"]).rstrip("/")
    if not skip_sync:
        sync_sources(ssh_base, remote_dir, tag)
    else:
        log(tag, "已跳过源码同步，直接使用 Mac 现有源码构建")

    remote_script = f"{remote_dir}/scripts/mac_update_apple.py"
    remote_args = [
        "/usr/bin/python3",
        "-u",
        remote_script,
        "--target",
        apple_target,
        "--configuration",
        build_config,
        "--mac-app",
        str(config["mac_install_app"]),
        "--ios-device",
        str(config["ios_device"]),
        "--ios-bundle-id",
        str(config["ios_bundle_id"]),
    ]
    if only_online and apple_target == "all":
        remote_args.append("--skip-offline-ios")
    if not launch_apps or not config.get("launch_mac", True):
        remote_args.append("--no-launch-mac")
    if not launch_apps or not config.get("launch_ios", True):
        remote_args.append("--no-launch-ios")

    quoted = " ".join(f"'{arg}'" for arg in remote_args)
    log(tag, f"开始在在线 Mac（{host}）执行构建与安装")
    run_streamed(ssh_base + [quoted], tag=tag)

    elapsed = time.perf_counter() - started
    log(tag, f"Apple 端部署流程完成，耗时 {elapsed:.1f} 秒")
    return {
        "status": "updated",
        "host": host,
        "target": apple_target,
        "elapsed": elapsed,
    }
