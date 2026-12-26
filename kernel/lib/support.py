#!/usr/bin/env python3
"""Inventory, patching, and config helpers for the RK3318 kernel build."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

BOARD_CRITICAL = re.compile(
    r"rk3318|rk3328|tm16xx|fd6551|rk3318-box|dtsi-trb|inno-usb3|usb3-reset",
    re.IGNORECASE,
)

REQUIRED_SYMBOLS = {
    "CONFIG_ARCH_ROCKCHIP": "y",
    "CONFIG_STMMAC_ETH": "y",
    "CONFIG_DWMAC_ROCKCHIP": "y",
    "CONFIG_MMC_DW": "y",
    "CONFIG_MMC_DW_ROCKCHIP": "y",
    "CONFIG_BRCMFMAC": "m",
    "CONFIG_BRCMFMAC_SDIO": "y",
    "CONFIG_RTL8189ES": "m",
    "CONFIG_RTL8189FS": "m",
    "CONFIG_RTL8192EU": "m",
    "CONFIG_RTL8723DS": "m",
    "CONFIG_RTL8852BS": "m",
    "CONFIG_SPARD_WLAN_SUPPORT": "y",
    "CONFIG_WLAN_UWE5622": "m",
    "CONFIG_SWT6621S": "m",
    "CONFIG_I2C_GPIO": "y",
    "CONFIG_TM16XX": "y",
    "CONFIG_TM16XX_I2C": "y",
    "CONFIG_LEDS_CLASS": "y",
    "CONFIG_NEW_LEDS": "y",
    "CONFIG_CPUFREQ_DT": "y",
    "CONFIG_ROCKCHIP_THERMAL": "y",
    "CONFIG_MFD_RK8XX_I2C": "y",
    "CONFIG_REGULATOR_RK808": "y",
    "CONFIG_PHY_ROCKCHIP_INNO_USB2": "y",
    "CONFIG_USB_DWC2": "y",
    "CONFIG_OF_CONFIGFS": "y",
}

FORBIDDEN_SYMBOLS = {
    "CONFIG_PREEMPT_RT": "y",
}


def run(cmd: list[str], cwd: Path | None = None, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        cwd=cwd,
        check=check,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )


def git_apply(tree: Path, patch: Path, reverse: bool = False, check_only: bool = False) -> bool:
    cmd = ["git", "apply", "--whitespace=nowarn"]
    if reverse:
        cmd.append("--reverse")
    if check_only:
        cmd.append("--check")
    cmd.append(str(patch))
    result = run(cmd, cwd=tree, check=False)
    return result.returncode == 0


def patch_files(patch: Path) -> list[str]:
    files: list[str] = []
    for line in patch.read_text(errors="replace").splitlines():
        if line.startswith("+++ b/"):
            name = line[6:].strip()
            if name != "/dev/null":
                files.append(name)
    return files


def added_lines(patch: Path) -> list[str]:
    lines: list[str] = []
    for line in patch.read_text(errors="replace").splitlines():
        if line.startswith("+") and not line.startswith("+++"):
            text = line[1:].strip()
            if len(text) >= 12 and not text.startswith(("/*", "*", "//", "#")):
                lines.append(text)
    return lines


def patch_already_present(tree: Path, patch: Path) -> bool:
    wanted = added_lines(patch)
    if len(wanted) < 3:
        return False
    corpus = []
    for name in patch_files(patch):
        path = tree / name
        if path.is_file():
            corpus.append(path.read_text(errors="replace"))
    if not corpus:
        return False
    blob = "\n".join(corpus)
    hits = sum(1 for line in wanted if line in blob)
    return hits / len(wanted) >= 0.9


def tm16xx_present(tree: Path) -> bool:
    source = tree / "drivers/auxdisplay/tm16xx_i2c.c"
    kconfig = tree / "drivers/auxdisplay/Kconfig"
    if not source.is_file() or not kconfig.is_file():
        return False
    text = source.read_text(errors="replace")
    config = kconfig.read_text(errors="replace")
    return "fdhisi,fd6551" in text and "config TM16XX_I2C" in config


def linedisp_attach_present(tree: Path) -> bool:
    header = tree / "drivers/auxdisplay/line-display.h"
    return header.is_file() and "linedisp_attach" in header.read_text(errors="replace")


def list_patches(archive: Path) -> list[Path]:
    patches = [
        path
        for path in archive.iterdir()
        if path.is_file() and path.suffix == ".patch" and not path.name.endswith(".patch.disabled")
    ]
    return sorted(patches, key=lambda path: path.name)


def list_named(archive: Path, folder: str, suffix: str) -> list[Path]:
    root = archive / folder
    if not root.is_dir():
        return []
    return sorted(path for path in root.iterdir() if path.is_file() and path.name.endswith(suffix))


def inventory(current: Path, edge: Path) -> dict:
    def names(archive: Path) -> set[str]:
        found = {path.name for path in list_patches(archive)}
        found.update(f"dt/{path.name}" for path in list_named(archive, "dt", ".dts"))
        found.update(f"dt/{path.name}" for path in list_named(archive, "dt", ".dtsi"))
        found.update(f"overlay/{path.name}" for path in (archive / "overlay").glob("*") if path.is_file())
        return found

    current_names = names(current)
    edge_names = names(edge)
    only_current = sorted(current_names - edge_names)
    only_edge = sorted(edge_names - current_names)
    shared = sorted(current_names & edge_names)
    differing = []
    for name in shared:
        left = current / name
        right = edge / name
        if left.is_file() and right.is_file() and left.read_bytes() != right.read_bytes():
            differing.append(name)
    return {
        "current_count": len(current_names),
        "edge_count": len(edge_names),
        "only_current": only_current,
        "only_edge": only_edge,
        "shared_but_different": differing,
        "board_files": {
            "current": sorted(name for name in current_names if "rk3318" in name or "tm16xx" in name),
            "edge": sorted(name for name in edge_names if "rk3318" in name or "tm16xx" in name),
        },
    }


def board_critical_patch(patch: Path) -> bool:
    if re.search(r"rk3318|rk3328|tm16xx|fd6551", patch.name, re.IGNORECASE):
        return True
    for name in patch_files(patch):
        base = Path(name).name
        if base in {"rk3328.dtsi", "rk3318-box.dts"} or base.startswith("rk3318-"):
            return True
        if "tm16xx" in name or "fd6551" in name:
            return True
    return False


def apply_patch_set(
    tree: Path,
    patches: list[Path],
    required: bool,
    origin: str,
    base_archive: Path | None = None,
    base_name: str = "current",
) -> list[dict]:
    report: list[dict] = []
    for patch in patches:
        entry = {"patch": patch.name, "origin": origin, "files": patch_files(patch)}
        if origin.endswith("-only") and base_archive is not None:
            disabled = base_archive / f"{patch.name}.disabled"
            if disabled.exists():
                entry["action"] = f"skip-disabled-on-{base_name}"
                entry["reason"] = f"{base_name} keeps this patch disabled"
                report.append(entry)
                continue
            if not board_critical_patch(patch):
                entry["action"] = "skip-not-required-for-board"
                entry["reason"] = (
                    f"{origin} patch does not affect rk3318/rk3328/tm16xx; {base_name} stays the base"
                )
                report.append(entry)
                continue
        if patch.name == "general-driver-tm16xx-led-driver.patch" and tm16xx_present(tree):
            entry["action"] = "skip-already-in-kernel"
            entry["reason"] = "TM16xx/FD6551 is already present"
            report.append(entry)
            continue
        if git_apply(tree, patch, reverse=True, check_only=True):
            entry["action"] = "skip-already-applied"
            report.append(entry)
            continue
        if not required and patch_already_present(tree, patch):
            entry["action"] = "skip-already-in-kernel"
            entry["reason"] = f"the added lines of this {origin} patch are already in the {base_name} tree"
            report.append(entry)
            continue
        if git_apply(tree, patch, check_only=True):
            applied = run(["git", "apply", "--whitespace=nowarn", str(patch)], cwd=tree, check=False)
            if applied.returncode != 0:
                entry["action"] = "failed"
                entry["reason"] = applied.stderr.strip()
                report.append(entry)
                if required and board_critical_patch(patch):
                    raise SystemExit(f"required patch failed while applying: {patch.name}\n{applied.stderr}")
                if required:
                    entry["action"] = "skip-not-required-for-board"
                    entry["reason"] = "patch failed to apply and does not affect rk3318/rk3328/tm16xx"
                continue
            entry["action"] = "applied"
            report.append(entry)
            continue
        if patch_already_present(tree, patch):
            entry["action"] = "skip-already-in-kernel"
            entry["reason"] = "the added lines of this patch are already in the tree"
            report.append(entry)
            continue
        entry["action"] = "failed"
        entry["reason"] = "patch does not apply"
        report.append(entry)
        if required and board_critical_patch(patch):
            raise SystemExit(f"required {origin} patch does not apply: {patch.name}")
        if required:
            entry["action"] = "skip-not-required-for-board"
            entry["reason"] = "patch does not apply and does not affect rk3318/rk3328/tm16xx"
    return report


def copy_board_files(tree: Path, edge: Path, current: Path, report: list[dict], base: str) -> None:
    dts_dir = tree / "arch/arm64/boot/dts/rockchip"
    overlay_dir = dts_dir / "overlay"
    dts_dir.mkdir(parents=True, exist_ok=True)
    overlay_dir.mkdir(parents=True, exist_ok=True)
    secondary = "edge" if base == "current" else "current"

    def install(src: Path, dest: Path, origin: str) -> None:
        dest.parent.mkdir(parents=True, exist_ok=True)
        if dest.exists():
            if dest.read_bytes() == src.read_bytes():
                report.append({"file": str(dest.relative_to(tree)), "origin": origin, "action": "skip-identical"})
                return
            if origin == secondary and dest.exists():
                report.append(
                    {
                        "file": str(dest.relative_to(tree)),
                        "origin": origin,
                        "action": f"keep-{base}-or-upstream",
                        "reason": f"{secondary} file differs; {base} remains the base",
                    }
                )
                return
            report.append(
                {
                    "file": str(dest.relative_to(tree)),
                    "origin": origin,
                    "action": "replace-with-armbian",
                    "reason": "upstream or previous file differs from the Armbian board file",
                }
            )
        else:
            report.append({"file": str(dest.relative_to(tree)), "origin": origin, "action": "copied"})
        shutil.copy2(src, dest)

    archives = {"current": current, "edge": edge}
    for origin in (base, secondary):
        archive = archives[origin]
        for src in list_named(archive, "dt", ".dts") + list_named(archive, "dt", ".dtsi"):
            install(src, dts_dir / src.name, origin)
        overlay_src = archive / "overlay"
        if overlay_src.is_dir():
            for src in sorted(path for path in overlay_src.iterdir() if path.is_file()):
                install(src, overlay_dir / src.name, origin)

    makefile = dts_dir / "Makefile"
    makefile_text = makefile.read_text()
    additions = []
    for dts in sorted(dts_dir.glob("*.dts")):
        dtb = dts.with_suffix(".dtb").name
        if dtb not in makefile_text and f"{dts.stem}.dtb" not in makefile_text:
            additions.append(f"dtb-$(CONFIG_ARCH_ROCKCHIP) += {dtb}")
    if "subdir-y += overlay" not in makefile_text and "subdir-$(CONFIG_ARCH_ROCKCHIP) += overlay" not in makefile_text:
        additions.append("subdir-y += overlay")
    if additions:
        makefile.write_text(makefile_text.rstrip() + "\n" + "\n".join(additions) + "\n")
        report.append({"file": "arch/arm64/boot/dts/rockchip/Makefile", "action": "extended", "entries": additions})

    overlay_make = overlay_dir / "Makefile"
    if not overlay_make.exists():
        raise SystemExit("overlay Makefile is missing after copying Armbian overlays")
    overlay_text = overlay_make.read_text()
    missing = []
    for dtso in sorted(overlay_dir.glob("*.dtso")):
        dtbo = dtso.with_suffix(".dtbo").name
        if dtbo not in overlay_text:
            missing.append(dtbo)
    if missing:
        block = "\ndtb-$(CONFIG_ARCH_ROCKCHIP) += \\\n" + " \\\n".join(f"\t{name}" for name in missing) + "\n"
        overlay_make.write_text(overlay_text.rstrip() + "\n" + block)
        report.append({"file": "arch/arm64/boot/dts/rockchip/overlay/Makefile", "action": "extended", "entries": missing})


def ensure_tm16xx(tree: Path, edge: Path, current: Path, report: list[dict], base: str) -> None:
    if not linedisp_attach_present(tree):
        raise SystemExit("kernel lacks linedisp_attach(), required by the TM16xx driver")
    if tm16xx_present(tree):
        report.append({"feature": "tm16xx", "action": "present", "reason": "fdhisi,fd6551 is available"})
        return
    secondary = "edge" if base == "current" else "current"
    archives = {"current": current, "edge": edge}
    for origin in (base, secondary):
        archive = archives[origin]
        patch = archive / "general-driver-tm16xx-led-driver.patch"
        if not patch.is_file():
            continue
        if git_apply(tree, patch, check_only=True):
            run(["git", "apply", "--whitespace=nowarn", str(patch)], cwd=tree)
            report.append({"feature": "tm16xx", "action": "applied", "origin": origin})
            if tm16xx_present(tree):
                return
            raise SystemExit(f"{origin} TM16xx patch applied but FD6551 support is still missing")
    raise SystemExit("TM16xx/FD6551 is absent and neither Armbian patch applies")


def parse_config(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    for line in path.read_text(errors="replace").splitlines():
        if line.startswith("CONFIG_") and "=" in line:
            key, value = line.split("=", 1)
            values[key] = value
        elif line.startswith("# CONFIG_") and line.endswith(" is not set"):
            values[line[2:-11]] = "n"
    return values


def kconfig_symbols(tree: Path) -> set[str]:
    symbols: set[str] = set()
    for path in tree.rglob("Kconfig*"):
        if not path.is_file():
            continue
        try:
            text = path.read_text(errors="replace")
        except OSError:
            continue
        for match in re.finditer(r"^\s*(?:menu)?config\s+([A-Za-z0-9_]+)", text, re.MULTILINE):
            symbols.add("CONFIG_" + match.group(1))
    return symbols


def apply_fragment(lines: list[str], fragment: Path) -> list[str]:
    values = parse_config(fragment)
    for symbol, value in values.items():
        lines = [line for line in lines if not line.startswith(symbol + "=") and line != f"# {symbol} is not set"]
        if value == "n":
            lines.append(f"# {symbol} is not set")
        else:
            lines.append(f"{symbol}={value}")
    return lines


def merge_config(
    tree: Path,
    edge_config: Path,
    current_config: Path,
    output: Path,
    base: str,
    fragment: Path,
) -> dict:
    edge = parse_config(edge_config)
    current = parse_config(current_config)
    symbols = kconfig_symbols(tree)
    carried = []
    skipped = []
    if base == "current":
        base_values, other_values, other_name = current, edge, "edge"
        lines = current_config.read_text().splitlines()
    elif base == "edge":
        base_values, other_values, other_name = edge, current, "current"
        lines = edge_config.read_text().splitlines()
    else:
        raise SystemExit(f"unknown kernel base {base}")
    present = set(base_values)
    for symbol, value in sorted(other_values.items()):
        if symbol in present:
            continue
        if value == "n":
            continue
        if symbol not in symbols:
            skipped.append({"symbol": symbol, "reason": "not present in this kernel"})
            continue
        lines.append(f"{symbol}={value}")
        carried.append({"symbol": symbol, "value": value})
        present.add(symbol)
    for symbol, value in REQUIRED_SYMBOLS.items():
        lines = [line for line in lines if not line.startswith(symbol + "=") and line != f"# {symbol} is not set"]
        lines.append(f"{symbol}={value}")
    lines = apply_fragment(lines, fragment)
    output.write_text("\n".join(lines) + "\n")
    return {
        "base": base,
        "fragment": str(fragment),
        f"carried_from_{other_name}": carried,
        f"skipped_{other_name}_symbols": skipped,
    }


def verify_config(config_path: Path, fragment: Path) -> None:
    values = parse_config(config_path)
    missing = []
    required = dict(REQUIRED_SYMBOLS)
    required.update(parse_config(fragment))
    for symbol, expected in required.items():
        actual = values.get(symbol, "n")
        if expected == "y" and actual != "y":
            missing.append(f"{symbol} expected y, got {actual}")
        elif expected == "m" and actual not in {"y", "m"}:
            missing.append(f"{symbol} expected m or y, got {actual}")
        elif expected == "n" and actual != "n":
            missing.append(f"{symbol} must stay off, got {actual}")
        elif expected not in {"y", "m", "n"} and actual != expected:
            missing.append(f"{symbol} expected {expected}, got {actual}")
    for symbol, forbidden in FORBIDDEN_SYMBOLS.items():
        if values.get(symbol, "n") == forbidden:
            missing.append(f"{symbol} must stay off")
    if missing:
        raise SystemExit("kernel config does not match the T9 board recipe:\n" + "\n".join(missing))


def verify_tree(tree: Path) -> None:
    required = [
        "arch/arm64/boot/dts/rockchip/rk3318-box.dts",
        "arch/arm64/boot/dts/rockchip/overlay/rockchip-rk3318-box-led-conf7.dtso",
        "drivers/auxdisplay/tm16xx_i2c.c",
    ]
    missing = [name for name in required if not (tree / name).is_file()]
    if missing:
        raise SystemExit("prepared tree is missing: " + ", ".join(missing))
    if not tm16xx_present(tree):
        raise SystemExit("TM16xx driver is present but does not advertise fdhisi,fd6551")
    overlay = (tree / "arch/arm64/boot/dts/rockchip/overlay/rockchip-rk3318-box-led-conf7.dtso").read_text()
    if 'compatible = "fdhisi,fd6551"' not in overlay:
        raise SystemExit("led-conf7 overlay no longer targets fdhisi,fd6551")
    makefile = (tree / "arch/arm64/boot/dts/rockchip/Makefile").read_text()
    if "rk3318-box.dtb" not in makefile:
        raise SystemExit("rk3318-box.dtb is not listed in the Rockchip DTB Makefile")
    overlay_make = (tree / "arch/arm64/boot/dts/rockchip/overlay/Makefile").read_text()
    if "rockchip-rk3318-box-led-conf7.dtbo" not in overlay_make:
        raise SystemExit("led-conf7 overlay is not listed in the overlay Makefile")


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main() -> None:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)

    inv = sub.add_parser("inventory")
    inv.add_argument("--current", required=True)
    inv.add_argument("--edge", required=True)
    inv.add_argument("--output", required=True)

    apply_cmd = sub.add_parser("apply")
    apply_cmd.add_argument("--tree", required=True)
    apply_cmd.add_argument("--current", required=True)
    apply_cmd.add_argument("--edge", required=True)
    apply_cmd.add_argument("--base", choices=("current", "edge"), default="current")
    apply_cmd.add_argument("--report", required=True)

    merge = sub.add_parser("merge-config")
    merge.add_argument("--tree", required=True)
    merge.add_argument("--edge-config", required=True)
    merge.add_argument("--current-config", required=True)
    merge.add_argument("--base", choices=("current", "edge"), default="current")
    merge.add_argument("--output", required=True)
    merge.add_argument("--report", required=True)
    merge.add_argument("--fragment", required=True)

    verify = sub.add_parser("verify-config")
    verify.add_argument("--config", required=True)
    verify.add_argument("--fragment", required=True)

    args = parser.parse_args()
    if args.cmd == "inventory":
        data = inventory(Path(args.current), Path(args.edge))
        Path(args.output).write_text(json.dumps(data, indent=2) + "\n")
        print(
            f"current files {data['current_count']}, edge files {data['edge_count']}, "
            f"only current {len(data['only_current'])}, only edge {len(data['only_edge'])}, "
            f"shared but different {len(data['shared_but_different'])}"
        )
        return
    if args.cmd == "apply":
        tree = Path(args.tree)
        current = Path(args.current)
        edge = Path(args.edge)
        base = args.base
        secondary = "edge" if base == "current" else "current"
        archives = {"current": current, "edge": edge}
        report: list[dict] = []
        report.extend(apply_patch_set(tree, list_patches(archives[base]), required=True, origin=base))
        other_only = []
        base_names = {path.name for path in list_patches(archives[base])}
        for patch in list_patches(archives[secondary]):
            if patch.name not in base_names:
                other_only.append(patch)
        report.extend(
            apply_patch_set(
                tree,
                other_only,
                required=False,
                origin=f"{secondary}-only",
                base_archive=archives[base],
                base_name=base,
            )
        )
        for patch in other_only:
            last = next(item for item in reversed(report) if item.get("patch") == patch.name)
            if last["action"] == "failed" and BOARD_CRITICAL.search(patch.name):
                raise SystemExit(f"{secondary}-only board patch could not be carried onto {base}: {patch.name}")
        copy_board_files(tree, edge, current, report, base)
        ensure_tm16xx(tree, edge, current, report, base)
        verify_tree(tree)
        Path(args.report).write_text(json.dumps(report, indent=2) + "\n")
        failed = [item for item in report if item.get("action") == "failed"]
        carried = [
            item
            for item in report
            if item.get("origin") == f"{secondary}-only" and item.get("action") == "applied"
        ]
        print(
            f"patches recorded {len(report)}, {secondary}-only carried {len(carried)}, "
            f"{secondary}-only not carried {len(failed)}"
        )
        return
    if args.cmd == "merge-config":
        data = merge_config(
            Path(args.tree),
            Path(args.edge_config),
            Path(args.current_config),
            Path(args.output),
            args.base,
            Path(args.fragment),
        )
        Path(args.report).write_text(json.dumps(data, indent=2) + "\n")
        other = "edge" if args.base == "current" else "current"
        print(f"carried {len(data[f'carried_from_{other}'])} {other} config symbols absent from {args.base}")
        return
    if args.cmd == "verify-config":
        verify_config(Path(args.config), Path(args.fragment))
        print("board kernel config checks passed")
        return
    raise SystemExit(f"unknown command {args.cmd}")


if __name__ == "__main__":
    try:
        main()
    except BrokenPipeError:
        sys.exit(0)
