"""鹰锤快传全平台（Windows / macOS / iOS）一键并行更新部署主入口。"""

from __future__ import annotations

import argparse
import concurrent.futures
import sys
import time
from collections.abc import Callable
from pathlib import Path

CURRENT_DIR = Path(__file__).resolve().parent
if str(CURRENT_DIR) not in sys.path:
    sys.path.insert(0, str(CURRENT_DIR))

from apple_deployer import deploy_apple
from runner import configure_console, log
from windows_deployer import deploy_windows


def main() -> int:
    configure_console()
    parser = argparse.ArgumentParser(description="鹰锤快传一键更新 Windows 与 Apple 各端并部署到在线设备")
    parser.add_argument(
        "--target",
        choices=["all", "windows", "apple", "mac", "ios"],
        default="all",
        help="更新目标：all（全平台并行）/ windows / apple / mac / ios",
    )
    parser.add_argument("--configuration", choices=["Debug", "Release"], default="Release", help="构建配置")
    parser.add_argument("--host", default=None, help="手动指定 Mac 地址")
    parser.add_argument("--skip-core", action="store_true", help="Windows 端跳过 Rust 核心编译")
    parser.add_argument("--skip-sync", action="store_true", help="Apple 端跳过源码同步")
    parser.add_argument("--no-launch", action="store_true", help="更新后不自动启动应用")
    parser.add_argument("--strict", action="store_true", help="严格模式：任意目标设备不在线时直接视为失败")
    args = parser.parse_args()

    started = time.perf_counter()
    title_map = {
        "all": "Windows + Apple 全平台并行更新部署",
        "windows": "Windows 端单独更新部署",
        "apple": "Apple 全端（macOS + iOS）更新部署",
        "mac": "macOS 端单独更新部署",
        "ios": "iOS 端单独更新部署",
    }
    log("总控", f"================ 开始执行：{title_map[args.target]} ================")

    only_online = not args.strict and args.target == "all"
    tasks: list[tuple[str, Callable[[], dict]]] = []

    if args.target in ("all", "windows"):
        tasks.append(
            (
                "Windows",
                lambda: deploy_windows(
                    configuration=args.configuration,
                    skip_core=args.skip_core,
                    launch_app=not args.no_launch,
                    tag="Windows",
                ),
            )
        )

    if args.target in ("all", "apple", "mac", "ios"):
        apple_target = "all" if args.target in ("all", "apple") else args.target
        tasks.append(
            (
                "Apple",
                lambda: deploy_apple(
                    apple_target=apple_target,
                    configuration=args.configuration,
                    manual_host=args.host,
                    skip_sync=args.skip_sync,
                    only_online=only_online,
                    launch_apps=not args.no_launch,
                    tag="Apple",
                ),
            )
        )

    results: dict[str, dict] = {}
    errors: dict[str, str] = {}

    if len(tasks) == 1:
        name, fn = tasks[0]
        try:
            results[name] = fn()
        except Exception as exc:
            errors[name] = str(exc)
            log(name, f"更新失败：{exc}")
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(tasks)) as pool:
            future_map = {pool.submit(fn): name for name, fn in tasks}
            for future in concurrent.futures.as_completed(future_map):
                name = future_map[future]
                try:
                    results[name] = future.result()
                except Exception as exc:
                    errors[name] = str(exc)
                    log(name, f"更新失败：{exc}")

    total_elapsed = time.perf_counter() - started
    log("总控", "==================== 更新部署汇总 ====================")
    if "Windows" in results:
        r = results["Windows"]
        log("总控", f"Windows 成功：已替换并启动 {r['exe']}（耗时 {r['elapsed']:.1f} 秒）")
    elif "Windows" in errors:
        log("总控", f"Windows 失败：{errors['Windows']}")

    if "Apple" in results:
        r = results["Apple"]
        if r.get("status") == "skipped":
            log("总控", f"Apple   跳过：{r.get('reason')}（耗时 {r['elapsed']:.1f} 秒）")
        else:
            log("总控", f"Apple   成功：已通过 {r.get('host')} 部署目标 {r.get('target')}（耗时 {r['elapsed']:.1f} 秒）")
    elif "Apple" in errors:
        log("总控", f"Apple   失败：{errors['Apple']}")

    log("总控", f"总耗时：{total_elapsed:.1f} 秒")
    if errors:
        log("总控", "存在更新失败项，请查看上方日志定位原因")
        return 1
    log("总控", "一键更新部署全部完成")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
