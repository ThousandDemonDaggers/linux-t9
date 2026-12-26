#!/usr/bin/env python3
"""Install the Armbian rockchip64 out-of-tree Wi-Fi and Bluetooth drivers."""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

DRIVER_COMMIT = re.compile(
    r"armbian_drivers_ver='commit:([0-9a-f]{40})'",
)

REALTEK_DRIVERS = ("rtl8189es", "rtl8189fs", "rtl8192eu")

COMPAT_PATCHES = (
    "wireless-rtl8189es-set-monitor-channel-6.12.101.patch",
    "wireless-rtl8189fs-set-monitor-channel-6.12.101.patch",
    "wireless-rtl8192eu-Fix-6.6.157.patch",
)


def version_tuple(version: str) -> tuple[int, ...]:
    parts = []
    for item in version.split("."):
        parts.append(int(item))
    return tuple(parts)


def version_ge(version: str, minimum: str) -> bool:
    left = version_tuple(version)
    right = version_tuple(minimum)
    width = max(len(left), len(right))
    left += (0,) * (width - len(left))
    right += (0,) * (width - len(right))
    return left >= right


def drivers_commit(script: Path) -> str:
    match = DRIVER_COMMIT.search(script.read_text(encoding="utf-8"))
    if not match:
        raise SystemExit(f"Armbian drivers commit is missing from {script}")
    return match.group(1)


def run_git(tree: Path, args: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", *args],
        cwd=tree,
        check=False,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )


def apply_patch(tree: Path, patch: Path) -> str:
    if not patch.is_file():
        raise SystemExit(f"Armbian driver patch is missing: {patch}")
    reverse = run_git(tree, ["apply", "--reverse", "--check", str(patch)])
    if reverse.returncode == 0:
        return "already-applied"
    applied = run_git(tree, ["apply", "--whitespace=nowarn", str(patch)])
    if applied.returncode != 0:
        raise SystemExit(f"Armbian driver patch failed: {patch.name}\n{applied.stderr}")
    return "applied"


def replace_tree(src: Path, dest: Path) -> None:
    if not src.exists():
        raise SystemExit(f"Armbian driver source is missing: {src}")
    if dest.exists():
        shutil.rmtree(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(src, dest)


def copy_items(src_dir: Path, dest_dir: Path, names: tuple[str, ...]) -> None:
    if dest_dir.exists():
        shutil.rmtree(dest_dir)
    dest_dir.mkdir(parents=True, exist_ok=True)
    for name in names:
        src = src_dir / name
        if not src.exists():
            raise SystemExit(f"Armbian driver source is missing: {src}")
        dest = dest_dir / name
        if src.is_dir():
            shutil.copytree(src, dest)
        else:
            shutil.copy2(src, dest)


def rewrite(path: Path, pattern: str, repl: str) -> None:
    text = path.read_text(encoding="utf-8", errors="replace")
    path.write_text(re.sub(pattern, repl, text, flags=re.MULTILINE), encoding="utf-8")


def append_once(path: Path, line: str) -> None:
    text = path.read_text(encoding="utf-8")
    if line not in text.splitlines():
        path.write_text(text.rstrip() + "\n" + line + "\n", encoding="utf-8")


def insert_after(path: Path, anchor: str, line: str) -> None:
    text = path.read_text(encoding="utf-8")
    if line in text.splitlines():
        return
    if anchor not in text:
        raise SystemExit(f"{path} is missing {anchor}")
    path.write_text(text.replace(anchor, anchor + "\n" + line, 1), encoding="utf-8")


def install_realtek(tree: Path, drivers: Path) -> None:
    makefile = tree / "drivers/net/wireless/Makefile"
    kconfig = tree / "drivers/net/wireless/Kconfig"
    anchor = 'source "drivers/net/wireless/ti/Kconfig"'
    for chipset in REALTEK_DRIVERS:
        dest = tree / "drivers/net/wireless" / chipset
        copy_items(
            drivers / chipset,
            dest,
            ("core", "hal", "include", "os_dep", "platform", "Makefile", "Kconfig"),
        )
        rewrite(dest / "Kconfig", r"---help---", "help")
        rewrite(dest / "Makefile", r"^CONFIG_RTW_DEBUG.*", "CONFIG_RTW_DEBUG = n")
        symbol = chipset.upper()
        append_once(makefile, f"obj-$(CONFIG_{symbol}) += {chipset}/")
        insert_after(kconfig, anchor, f'source "drivers/net/wireless/{chipset}/Kconfig"')


def install_rtl8852bs(tree: Path, drivers: Path) -> None:
    dest = tree / "drivers/net/wireless/realtek/rtl8852bs"
    copy_items(
        drivers / "rtl8852bs",
        dest,
        ("core", "include", "os_dep", "phl", "platform", "Kconfig", "Makefile", "common.mk"),
    )
    rewrite(dest / "Makefile", r"^CONFIG_RTW_DEBUG.*", "CONFIG_RTW_DEBUG = n")
    rewrite(
        dest / "Makefile",
        r"CONFIG_PLATFORM_ARM_ROCKCHIP = n",
        "CONFIG_PLATFORM_ARM_ROCKCHIP = y",
    )
    append_once(
        tree / "drivers/net/wireless/realtek/Makefile",
        "obj-$(CONFIG_RTL8852BS) += rtl8852bs/",
    )
    insert_after(
        tree / "drivers/net/wireless/realtek/Kconfig",
        'source "drivers/net/wireless/realtek/rtw89/Kconfig"',
        'source "drivers/net/wireless/realtek/rtl8852bs/Kconfig"',
    )


def install_rtl8723ds(tree: Path, drivers: Path) -> None:
    dest = tree / "drivers/net/wireless/rtl8723ds"
    copy_items(
        drivers / "rtl8723ds",
        dest,
        ("core", "hal", "include", "os_dep", "platform", "Makefile", "Kconfig"),
    )
    rewrite(dest / "Kconfig", r"---help---", "help")
    rewrite(dest / "Makefile", r"^CONFIG_RTW_DEBUG.*", "CONFIG_RTW_DEBUG = n")
    append_once(
        tree / "drivers/net/wireless/Makefile",
        "obj-$(CONFIG_RTL8723DS) += rtl8723ds/",
    )
    insert_after(
        tree / "drivers/net/wireless/Kconfig",
        'source "drivers/net/wireless/ti/Kconfig"',
        'source "drivers/net/wireless/rtl8723ds/Kconfig"',
    )


def install_uwe5622(tree: Path, drivers: Path) -> None:
    dest = tree / "drivers/net/wireless/uwe5622"
    copy_items(
        drivers / "uwe5622",
        dest,
        ("tty-sdio", "unisocwcn", "unisocwifi", "Kconfig", "Makefile"),
    )
    append_once(
        tree / "drivers/net/wireless/Makefile",
        "obj-$(CONFIG_SPARD_WLAN_SUPPORT) += uwe5622/",
    )
    insert_after(
        tree / "drivers/net/wireless/Kconfig",
        'source "drivers/net/wireless/ti/Kconfig"',
        'source "drivers/net/wireless/uwe5622/Kconfig"',
    )


def install_swt6621s(tree: Path, drivers: Path) -> None:
    dest = tree / "drivers/net/wireless/swt6621s"
    copy_items(
        drivers / "swt6621s/src",
        dest,
        (
            "Kconfig",
            "Makefile",
            "swt6621s-config.h",
            "include",
            "seekwaveplatform_lite",
            "swt6621s_wifi",
            "swtbt4l",
        ),
    )
    append_once(
        tree / "drivers/net/wireless/Makefile",
        "obj-$(CONFIG_SWT6621S) += swt6621s/",
    )
    insert_after(
        tree / "drivers/net/wireless/Kconfig",
        'source "drivers/net/wireless/ti/Kconfig"',
        'source "drivers/net/wireless/swt6621s/Kconfig"',
    )


def install(tree: Path, drivers: Path, misc: Path, version: str) -> dict:
    report: dict = {"kernel_version": version, "patches": [], "drivers": []}
    if version_ge(version, "5.4"):
        action = apply_patch(tree, misc / "wireless-bring-back-headers.patch")
        report["patches"].append({"patch": "wireless-bring-back-headers.patch", "action": action})

    install_realtek(tree, drivers)
    report["drivers"].extend(REALTEK_DRIVERS)
    for name in COMPAT_PATCHES:
        action = apply_patch(tree, misc / name)
        report["patches"].append({"patch": name, "action": action})

    install_rtl8852bs(tree, drivers)
    report["drivers"].append("rtl8852bs")
    install_rtl8723ds(tree, drivers)
    report["drivers"].append("rtl8723ds")
    if version_ge(version, "5.15"):
        install_uwe5622(tree, drivers)
        report["drivers"].append("uwe5622")
    if version_ge(version, "7.3"):
        install_swt6621s(tree, drivers)
        report["drivers"].append("swt6621s")
    return report


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--drivers-script", type=Path)
    parser.add_argument("--print-commit", action="store_true")
    parser.add_argument("--tree", type=Path)
    parser.add_argument("--drivers", type=Path)
    parser.add_argument("--misc", type=Path)
    parser.add_argument("--version")
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()

    if args.print_commit:
        if args.drivers_script is None:
            raise SystemExit("--drivers-script is required with --print-commit")
        print(drivers_commit(args.drivers_script))
        return

    missing = [
        name
        for name, value in (
            ("--tree", args.tree),
            ("--drivers", args.drivers),
            ("--misc", args.misc),
            ("--version", args.version),
            ("--report", args.report),
        )
        if value is None
    ]
    if missing:
        raise SystemExit("missing arguments: " + ", ".join(missing))

    report = install(args.tree, args.drivers, args.misc, args.version)
    args.report.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print("installed Armbian drivers: " + ", ".join(report["drivers"]))


if __name__ == "__main__":
    try:
        main()
    except BrokenPipeError:
        sys.exit(0)
