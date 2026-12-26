#!/usr/bin/env bash
# Build an Armbian-compatible RK3318 Box kernel from rockchip64 current.
# The edge branch is inspected on every run. Board files and options already
# present in the kernel are not reapplied.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="$ROOT/kernel/lib/support.py"
MODE="${1:-build}"

if [[ -z "${WORK_ROOT:-}" ]]; then
  WORK_ROOT="$ROOT/out/kernel-build"
fi

ARMBIAN_REPO="${ARMBIAN_REPO:-https://github.com/armbian/build.git}"
ARMBIAN_REF="${ARMBIAN_REF:-main}"
JOBS="${JOBS:-$(nproc)}"
ARCH=arm64
LOCALVERSION_SUFFIX="${LOCALVERSION_SUFFIX:--t9}"
if [[ -z "${CROSS_COMPILE:-}" && -z "${LLVM:-}" ]]; then
  if command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
    CROSS_COMPILE=aarch64-linux-gnu-
    LLVM=
  elif command -v clang >/dev/null 2>&1 && command -v ld.lld >/dev/null 2>&1; then
    CROSS_COMPILE=
    LLVM=1
  else
    CROSS_COMPILE=aarch64-linux-gnu-
    LLVM=
  fi
fi
CROSS_COMPILE="${CROSS_COMPILE:-}"
LLVM="${LLVM:-}"

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

need() {
  command -v "$1" >/dev/null 2>&1 || die "missing command: $1"
}

branch_series() {
  local inc="$1" branch="$2"
  python3 - "$inc" "$branch" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
branch = sys.argv[2]
match = re.search(rf"^\s*{re.escape(branch)}\)\s*$", text, re.MULTILINE)
if not match:
    raise SystemExit(f"branch {branch} not found in rockchip64_common.inc")
rest = text[match.end():]
found = re.search(r'KERNEL_MAJOR_MINOR="([^"]+)"', rest)
if not found:
    raise SystemExit(f"KERNEL_MAJOR_MINOR missing for {branch}")
print(found.group(1))
PY
}

latest_version_for_series() {
  local series="$1"
  python3 - "$series" <<'PY'
import json, sys, urllib.request
series = sys.argv[1]
with urllib.request.urlopen("https://www.kernel.org/releases.json", timeout=60) as response:
    data = json.load(response)
stable = []
mainline = []
for release in data["releases"]:
    version = release["version"]
    if version == series or version.startswith(series + "."):
        if release["moniker"] in {"stable", "longterm"}:
            stable.append(version)
        elif release["moniker"] == "mainline":
            mainline.append(version)
if stable:
    print(stable[0])
elif mainline:
    print(mainline[0])
else:
    raise SystemExit(f"no kernel.org release found for series {series}")
PY
}

point_candidates() {
  local version="$1"
  python3 - "$version" <<'PY'
import sys
version = sys.argv[1]
parts = version.split(".")
if len(parts) == 2:
    print(version)
    raise SystemExit
major, minor, patch = parts[0], parts[1], int(parts[2])
for number in range(patch, -1, -1):
    print(f"{major}.{minor}" if number == 0 and False else f"{major}.{minor}.{number}")
PY
}

kernel_url() {
  local version="$1"
  local major="${version%%.*}"
  printf 'https://cdn.kernel.org/pub/linux/kernel/v%s.x/linux-%s.tar.xz\n' "$major" "$version"
}

sha_url() {
  local version="$1"
  local major="${version%%.*}"
  printf 'https://cdn.kernel.org/pub/linux/kernel/v%s.x/sha256sums.asc\n' "$major"
}

KERNEL_AUTOSIGNER_FPR="B8868C80BA62A1FFFAF5FDA9632D3A06589DA6B1"

verify_kernel_checksums() {
  local sums="$1"
  local keydir="$WORK_ROOT/keys"
  local gnupg="$keydir/gnupg"
  mkdir -p "$gnupg"
  chmod 700 "$gnupg"
  if ! GNUPGHOME="$gnupg" gpg --batch --list-keys "$KERNEL_AUTOSIGNER_FPR" >/dev/null 2>&1; then
    log "importing the kernel.org checksum autosigner key"
    # keys.openpgp.org publishes this key without a user ID, and GnuPG skips it.
    GNUPGHOME="$gnupg" gpg --batch --auto-key-locate clear,wkd --locate-keys autosigner@kernel.org >/dev/null 2>&1 \
      || GNUPGHOME="$gnupg" gpg --batch --keyserver hkps://keyserver.ubuntu.com --recv-keys "$KERNEL_AUTOSIGNER_FPR" >/dev/null 2>&1 \
      || die "kernel.org autosigner key import failed"
  fi
  local got
  got="$(GNUPGHOME="$gnupg" gpg --batch --with-colons --fingerprint "$KERNEL_AUTOSIGNER_FPR" | awk -F: '/^fpr:/ { print $10; exit }')"
  [[ "$got" == "$KERNEL_AUTOSIGNER_FPR" ]] || die "kernel.org autosigner key import failed"
  GNUPGHOME="$gnupg" gpg --batch --verify "$sums" \
    || die "kernel.org signature verification failed for $(basename "$sums")"
}

download_kernel() {
  local version="$1"
  local dest="$WORK_ROOT/downloads/linux-$version.tar.xz"
  mkdir -p "$WORK_ROOT/downloads"
  if [[ ! -f "$dest" ]]; then
    log "downloading linux-$version"
    curl -fL --retry 4 --retry-delay 3 -o "$dest.partial" "$(kernel_url "$version")" || return 1
    mv "$dest.partial" "$dest"
  fi
  local sums="$WORK_ROOT/downloads/sha256sums-$version.asc"
  curl -fL --retry 4 --retry-delay 3 -o "$sums" "$(sha_url "$version")" || return 1
  verify_kernel_checksums "$sums"
  local expected
  expected="$(awk -v name="linux-$version.tar.xz" '$2 == name { print $1 }' "$sums")"
  [[ -n "$expected" ]] || { log "sha256 for linux-$version.tar.xz not found"; return 1; }
  local actual
  actual="$(sha256sum "$dest" | awk '{ print $1 }')"
  [[ "$actual" == "$expected" ]] || { log "checksum mismatch for linux-$version.tar.xz"; return 1; }
  printf '%s\n' "$dest"
}

prepare_armbian() {
  local src="$WORK_ROOT/armbian-build"
  if [[ ! -d "$src/.git" ]]; then
    log "cloning Armbian build metadata"
    git clone --depth 1 --filter=blob:none --sparse --branch "$ARMBIAN_REF" "$ARMBIAN_REPO" "$src"
  else
    git -C "$src" fetch --depth 1 origin "$ARMBIAN_REF"
    git -C "$src" checkout -q FETCH_HEAD
  fi
  git -C "$src" sparse-checkout set config/sources/families/include
  EDGE_SERIES="$(branch_series "$src/config/sources/families/include/rockchip64_common.inc" edge)"
  CURRENT_SERIES="$(branch_series "$src/config/sources/families/include/rockchip64_common.inc" current)"
  git -C "$src" sparse-checkout set \
    "patch/kernel/archive/rockchip64-$EDGE_SERIES" \
    "patch/kernel/archive/rockchip64-$CURRENT_SERIES" \
    patch/misc \
    lib/functions/compilation/patch \
    config/kernel \
    config/sources/families/include \
    config/boards
  EDGE_ARCHIVE="$src/patch/kernel/archive/rockchip64-$EDGE_SERIES"
  CURRENT_ARCHIVE="$src/patch/kernel/archive/rockchip64-$CURRENT_SERIES"
  [[ -d "$EDGE_ARCHIVE" ]] || die "Armbian edge archive rockchip64-$EDGE_SERIES is missing"
  [[ -d "$CURRENT_ARCHIVE" ]] || die "Armbian current archive rockchip64-$CURRENT_SERIES is missing"
  EDGE_CONFIG="$src/config/kernel/linux-rockchip64-edge.config"
  CURRENT_CONFIG="$src/config/kernel/linux-rockchip64-current.config"
  [[ -f "$EDGE_CONFIG" && -f "$CURRENT_CONFIG" ]] || die "Armbian rockchip64 kernel configs are missing"
  [[ -f "$src/lib/functions/compilation/patch/drivers_network.sh" ]] \
    || die "Armbian drivers_network.sh is missing"
  [[ -d "$src/patch/misc" ]] || die "Armbian patch/misc is missing"
  ARMBIAN_COMMIT="$(git -C "$src" rev-parse HEAD)"
  BASE_SERIES="$CURRENT_SERIES"
  log "Armbian $ARMBIAN_COMMIT: current $CURRENT_SERIES, edge $EDGE_SERIES"
}

extract_tree() {
  local tarball="$1" version="$2"
  TREE="$WORK_ROOT/src/linux-$version"
  rm -rf "$TREE"
  mkdir -p "$WORK_ROOT/src"
  tar -C "$WORK_ROOT/src" -xf "$tarball"
  [[ -d "$TREE" ]] || die "kernel tree linux-$version was not extracted"
  git -C "$TREE" init -q
  git -C "$TREE" add -A
  git -C "$TREE" -c user.name=t9-kernel -c user.email=t9-kernel@local commit -q -m "linux $version"
}

try_prepare_version() {
  local version="$1"
  local tarball report
  tarball="$(download_kernel "$version")" || return 1
  extract_tree "$tarball" "$version" || return 1
  report="$WORK_ROOT/reports/patch-$version.json"
  mkdir -p "$WORK_ROOT/reports"
  if python3 "$HELPER" apply --tree "$TREE" --current "$CURRENT_ARCHIVE" --edge "$EDGE_ARCHIVE" --base current --report "$report"; then
    KERNEL_VERSION="$version"
    return 0
  fi
  log "linux-$version did not accept the Armbian current patch set"
  return 1
}

install_armbian_drivers() {
  local script="$WORK_ROOT/armbian-build/lib/functions/compilation/patch/drivers_network.sh"
  local commit dest
  commit="$(python3 "$ROOT/kernel/lib/armbian_drivers.py" --drivers-script "$script" --print-commit)"
  dest="$WORK_ROOT/armbian-drivers"
  if [[ ! -d "$dest/.git" ]]; then
    log "fetching Armbian drivers $commit"
    git init -q "$dest"
    git -C "$dest" remote add origin https://github.com/armbian/drivers.git
  elif ! git -C "$dest" remote get-url origin >/dev/null 2>&1; then
    git -C "$dest" remote add origin https://github.com/armbian/drivers.git
  fi
  git -C "$dest" fetch --depth 1 origin "$commit"
  git -C "$dest" checkout -q FETCH_HEAD
  [[ "$(git -C "$dest" rev-parse HEAD)" == "$commit" ]] \
    || die "Armbian drivers checkout is not $commit"
  python3 "$ROOT/kernel/lib/armbian_drivers.py" \
    --tree "$TREE" \
    --drivers "$dest" \
    --misc "$WORK_ROOT/armbian-build/patch/misc" \
    --version "$KERNEL_VERSION" \
    --report "$WORK_ROOT/reports/armbian-drivers.json"
}

prepare() {
  need git
  need curl
  need python3
  need tar
  need xz
  need gpg
  need sha256sum
  need make
  need gcc
  need flex
  need bison
  need rsync
  need dpkg-deb
  need mkimage
  mkdir -p "$WORK_ROOT/reports"
  prepare_armbian
  python3 "$HELPER" inventory --current "$CURRENT_ARCHIVE" --edge "$EDGE_ARCHIVE" \
    --output "$WORK_ROOT/reports/inventory.json"
  local wanted="${KERNEL_VERSION_OVERRIDE:-}"
  if [[ -z "$wanted" ]]; then
    wanted="$(latest_version_for_series "$BASE_SERIES")"
  fi
  [[ "$wanted" == "$BASE_SERIES" || "$wanted" == "$BASE_SERIES".* ]] \
    || die "kernel $wanted is outside the Armbian current series $BASE_SERIES"
  local version prepared=0
  while read -r version; do
    if try_prepare_version "$version"; then
      prepared=1
      break
    fi
  done < <(point_candidates "$wanted")
  [[ "$prepared" == 1 ]] || die "no linux-$BASE_SERIES release accepted the Armbian current patch set"
  install_armbian_drivers

  python3 "$HELPER" merge-config \
    --tree "$TREE" \
    --edge-config "$EDGE_CONFIG" \
    --current-config "$CURRENT_CONFIG" \
    --base current \
    --fragment "$ROOT/kernel/config/t9.fragment" \
    --output "$TREE/arch/arm64/configs/t9_defconfig" \
    --report "$WORK_ROOT/reports/config-merge.json"
  make -C "$TREE" ARCH="$ARCH" t9_defconfig
  make -C "$TREE" ARCH="$ARCH" olddefconfig
  python3 "$HELPER" verify-config --config "$TREE/.config" --fragment "$ROOT/kernel/config/t9.fragment"
  log "checking that the patched device trees compile"
  make -C "$TREE" -j"$JOBS" ARCH="$ARCH" dtbs
  [[ -f "$TREE/arch/arm64/boot/dts/rockchip/rk3318-box.dtb" ]] || die "rk3318-box.dtb was not built"
  [[ -f "$TREE/arch/arm64/boot/dts/rockchip/overlay/rockchip-rk3318-box-led-conf7.dtbo" ]] \
    || die "led-conf7 overlay was not built"
  KERNELRELEASE="$(make -s -C "$TREE" ARCH="$ARCH" LOCALVERSION="$LOCALVERSION_SUFFIX" kernelrelease)"
  cp "$TREE/.config" "$WORK_ROOT/reports/config"
  local config_sha fragment_sha
  config_sha="$(sha256sum "$TREE/.config" | awk '{ print $1 }')"
  fragment_sha="$(sha256sum "$ROOT/kernel/config/t9.fragment" | awk '{ print $1 }')"
  cat > "$WORK_ROOT/reports/manifest.json" <<EOF
{
  "armbian_commit": "$ARMBIAN_COMMIT",
  "base": "armbian-rockchip64-current",
  "current_series": "$CURRENT_SERIES",
  "edge_series": "$EDGE_SERIES",
  "kernel_version": "$KERNEL_VERSION",
  "kernel_release": "$KERNELRELEASE",
  "config_sha256": "$config_sha",
  "fragment_sha256": "$fragment_sha",
  "tree": "$TREE"
}
EOF
  log "prepared $KERNELRELEASE from linux-$KERNEL_VERSION"
}

kmake() {
  make -C "$TREE" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" LLVM="$LLVM" \
    LOCALVERSION="$LOCALVERSION_SUFFIX" "$@"
}

build() {
  prepare
  if [[ "$LLVM" == 1 ]]; then
    need clang
    need ld.lld
  else
    need "${CROSS_COMPILE}gcc"
  fi
  log "building $KERNELRELEASE with $JOBS jobs"
  kmake -j"$JOBS" Image dtbs modules
  log "disk after compile"
  df -h "$WORK_ROOT" >&2 || true
  du -sh "$TREE" >&2 || true
  package
}

copy_headers_tree() {
  local headers="$1"
  mkdir -p "$headers"
  # install-extmod-build rebuilds host tools with the target compiler.
  # That compiler needs the arm64 C library headers, which the kernel build itself does not use.
  if [[ "$LLVM" != 1 && -n "$CROSS_COMPILE" ]]; then
    printf '#include <sys/types.h>\n' | "${CROSS_COMPILE}gcc" -E -x c - >/dev/null \
      || die "missing arm64 C library headers for ${CROSS_COMPILE}gcc"
  fi
  # Ship the files needed to build external modules, not the object tree.
  (
    cd "$TREE"
    export srctree="$(cd "$TREE" && pwd)" ARCH="$ARCH" SRCARCH=arm64
    if [[ "$LLVM" == 1 ]]; then
      export CC=clang
    else
      export CC="${CROSS_COMPILE}gcc"
    fi
    export HOSTCC="${HOSTCC:-gcc}" MAKE=make
    scripts/package/install-extmod-build "$headers"
  )
  cp "$TREE/.config" "$headers/.config"
  cp "$TREE/Module.symvers" "$headers/Module.symvers"
}

package() {
  local release="$KERNELRELEASE"
  local stage="$WORK_ROOT/pkg/$release"
  local out="$WORK_ROOT/artifacts"
  rm -rf "$stage"
  mkdir -p "$stage/image/boot" "$stage/dtb/boot" "$stage/headers/usr/src" "$out"
  # Unstripped modules carry debug info. initramfs copies them as-is and the
  # resulting uInitrd is too large for the rk3318 U-Boot load addresses.
  if [[ "$LLVM" == 1 ]]; then
    need llvm-strip
  else
    need "${CROSS_COMPILE}strip"
  fi
  kmake INSTALL_MOD_PATH="$stage/image" INSTALL_MOD_STRIP=1 modules_install
  rm -f "$stage/image/lib/modules/$release/build" "$stage/image/lib/modules/$release/source"
  cp "$TREE/arch/arm64/boot/Image" "$stage/image/boot/vmlinuz-$release"
  cp "$TREE/System.map" "$stage/image/boot/System.map-$release"
  cp "$TREE/.config" "$stage/image/boot/config-$release"
  install_boot_precedence "$stage/image"
  mkdir -p "$stage/dtb/boot/dtb-$release"
  cp -a "$TREE/arch/arm64/boot/dts/rockchip/." "$stage/dtb/boot/dtb-$release/rockchip/"
  # Keep only compiled products and the overlay directory Armbian boots from.
  find "$stage/dtb/boot/dtb-$release/rockchip" -type f \
    ! -name '*.dtb' ! -name '*.dtbo' ! -name '*.scr' ! -name 'README*' -delete
  # /boot/dtb is created by postinst. Shipping it in the package makes
  # removal delete the boot symlink and leaves the board without a device tree.

  local headers="$stage/headers/usr/src/linux-headers-$release"
  mkdir -p "$headers"
  kmake INSTALL_HDR_PATH="$stage/headers/usr" headers_install
  # Board headers package: enough to rebuild out-of-tree modules against this kernel.
  copy_headers_tree "$headers"
  # The staged packages no longer need the object files.
  kmake clean
  log "disk after staging packages"
  df -h "$WORK_ROOT" >&2 || true
  du -sh "$stage" >&2 || true

  write_deb "$stage/image" "linux-image-t9" "$release" "$out" \
    "RK3318 kernel image and modules"
  write_deb "$stage/dtb" "linux-dtb-t9" "$release" "$out" \
    "RK3318 device trees and overlays"
  write_deb "$stage/headers" "linux-headers-t9" "$release" "$out" \
    "RK3318 kernel headers"
  (
    cd "$out"
    sha256sum ./*.deb > SHA256SUMS
  )
  log "packages written to $out"
}

install_boot_precedence() {
  local root="$1"
  mkdir -p \
    "$root/usr/lib/t9-kernel" \
    "$root/etc/kernel/postinst.d" \
    "$root/etc/initramfs/post-update.d" \
    "$root/etc/apt/apt.conf.d" \
    "$root/lib/systemd/system" \
    "$root/etc/systemd/system/multi-user.target.wants"
  cat > "$root/usr/lib/t9-kernel/select-boot" <<'EOF'
#!/bin/sh
# Point the rk3318 boot links at the installed T9 kernel.
set -e

release=""
for pkg in linux-image-t9 linux-image-t9-current linux-image-t9-edge; do
  if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed'; then
    candidate=$(dpkg-query -W -f='${Version}' "$pkg")
    if [ -f "/boot/vmlinuz-$candidate" ]; then
      release=$candidate
      break
    fi
  fi
done

[ -n "$release" ] || exit 0
[ -f "/boot/vmlinuz-$release" ] || exit 0
[ -f "/boot/uInitrd-$release" ] || exit 0
[ -d "/boot/dtb-$release" ] || exit 0

ln -sfn "vmlinuz-$release" /boot/Image
ln -sfn "uInitrd-$release" /boot/uInitrd
ln -sfn "dtb-$release" /boot/dtb
EOF
  chmod 755 "$root/usr/lib/t9-kernel/select-boot"
  cat > "$root/usr/lib/t9-kernel/cleanup-old" <<'EOF'
#!/bin/sh
# After a successful T9 boot, remove leftover files of T9 releases that are
# no longer installed. Armbian rockchip64 kernels are left untouched.
set -u

running=$(uname -r)
case "$running" in
  *-t9) ;;
  *) exit 0 ;;
esac

link_is() {
  current=$(readlink "$1" 2>/dev/null || true)
  [ "$current" = "$2" ]
}

link_is /boot/Image "vmlinuz-$running" || exit 0
link_is /boot/uInitrd "uInitrd-$running" || exit 0
link_is /boot/dtb "dtb-$running" || exit 0

[ -f "/boot/vmlinuz-$running" ] || exit 0
[ -f "/boot/uInitrd-$running" ] || exit 0
[ -d "/boot/dtb-$running" ] || exit 0
[ -d "/lib/modules/$running" ] || exit 0

installed_running=0
keep=" $running "

remember_installed() {
  status=$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)
  [ "$status" = "install ok installed" ] || return 0
  version=$(dpkg-query -W -f='${Version}' "$1" 2>/dev/null || true)
  [ -n "$version" ] || return 0
  keep="$keep$version "
  if [ "$1" = linux-image-t9 ]; then
    if [ "$version" = "$running" ]; then
      installed_running=1
    fi
  fi
}

remember_installed linux-image-t9
remember_installed linux-dtb-t9
remember_installed linux-headers-t9
remember_installed linux-image-t9-current
remember_installed linux-image-t9-edge
remember_installed linux-dtb-t9-current
remember_installed linux-dtb-t9-edge
remember_installed linux-headers-t9-current
remember_installed linux-headers-t9-edge

[ "$installed_running" = 1 ] || exit 0

release_kept() {
  case " $keep " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

boot_link_names() {
  target=$(readlink "$1" 2>/dev/null || true)
  case "$target" in
    *"$2"*) return 0 ;;
  esac
  return 1
}

remove_release() {
  release=$1
  case "$release" in
    *-t9|*-t9-current|*-t9-edge) ;;
    *) return 0 ;;
  esac
  release_kept "$release" && return 0
  boot_link_names /boot/Image "$release" && return 0
  boot_link_names /boot/uInitrd "$release" && return 0
  boot_link_names /boot/dtb "$release" && return 0

  rm -f \
    "/boot/vmlinuz-$release" \
    "/boot/uInitrd-$release" \
    "/boot/initrd.img-$release" \
    "/boot/System.map-$release" \
    "/boot/config-$release"
  rm -rf "/boot/dtb-$release" "/lib/modules/$release" "/usr/src/linux-headers-$release"
}

for path in \
  /boot/vmlinuz-*-t9 /boot/vmlinuz-*-t9-current /boot/vmlinuz-*-t9-edge \
  /boot/uInitrd-*-t9 /boot/uInitrd-*-t9-current /boot/uInitrd-*-t9-edge \
  /boot/initrd.img-*-t9 /boot/initrd.img-*-t9-current /boot/initrd.img-*-t9-edge \
  /boot/dtb-*-t9 /boot/dtb-*-t9-current /boot/dtb-*-t9-edge \
  /lib/modules/*-t9 /lib/modules/*-t9-current /lib/modules/*-t9-edge
do
  [ -e "$path" ] || continue
  base=${path##*/}
  case "$base" in
    vmlinuz-*) release=${base#vmlinuz-} ;;
    uInitrd-*) release=${base#uInitrd-} ;;
    initrd.img-*) release=${base#initrd.img-} ;;
    dtb-*) release=${base#dtb-} ;;
    *) release=$base ;;
  esac
  remove_release "$release"
done

exit 0
EOF
  chmod 755 "$root/usr/lib/t9-kernel/cleanup-old"
  cat > "$root/lib/systemd/system/t9-kernel-cleanup.service" <<'EOF'
[Unit]
Description=Remove leftover T9 kernel files after a successful T9 boot
After=multi-user.target
ConditionPathExists=/usr/lib/t9-kernel/cleanup-old

[Service]
Type=oneshot
ExecStart=/usr/lib/t9-kernel/cleanup-old

[Install]
WantedBy=multi-user.target
EOF
  ln -sfn /lib/systemd/system/t9-kernel-cleanup.service \
    "$root/etc/systemd/system/multi-user.target.wants/t9-kernel-cleanup.service"
  cat > "$root/usr/lib/t9-kernel/led-display" <<'EOF'
#!/bin/sh
# Show the running kernel on the 4-digit front display.
# Hold the start, scroll once at a slower pace, hold the end, then reset.
set -eu

MSG=/sys/class/leds/display/message
COLON=/sys/class/leds/display::colon/brightness
SCROLL=/sys/class/leds/display/scroll_step_ms
STATE=/etc/armbian-leds.conf
TEXT="Linux $(uname -r)"
START_HOLD=2
END_HOLD=2
STEP_SEC=1

waited=0
while [ ! -w "$MSG" ]; do
  waited=$((waited + 1))
  [ "$waited" -le 30 ] || exit 0
  sleep 1
done

show_full() {
  printf '%s\n' "$TEXT" > "$MSG" 2>/dev/null || true
}

trap 'show_full; exit 0' INT TERM

if [ -w "$COLON" ]; then
  printf '0\n' > "$COLON"
fi

if [ -w "$SCROLL" ]; then
  printf '0\n' > "$SCROLL"
fi

if [ -f "$STATE" ] && grep -q '^message=' "$STATE"; then
  sed -i "s|^message=.*|message=$TEXT|" "$STATE"
fi

len=${#TEXT}
last=$((len - 3))
[ "$last" -ge 1 ] || last=1

while true; do
  pos=1
  while [ "$pos" -le "$last" ]; do
    end=$((pos + 3))
    printf '%s\n' "$(printf '%s' "$TEXT" | cut -c "${pos}-${end}")" > "$MSG"
    if [ "$pos" -eq 1 ]; then
      sleep "$START_HOLD"
    elif [ "$pos" -eq "$last" ]; then
      sleep "$END_HOLD"
    else
      sleep "$STEP_SEC"
    fi
    pos=$((pos + 1))
  done
done
EOF
  chmod 755 "$root/usr/lib/t9-kernel/led-display"
  cat > "$root/lib/systemd/system/t9-led-display.service" <<'EOF'
[Unit]
Description=Show the running kernel on the T9 front display
After=armbian-led-state.service
Wants=armbian-led-state.service

[Service]
Type=simple
ExecStart=/usr/lib/t9-kernel/led-display
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
  ln -sfn /lib/systemd/system/t9-led-display.service \
    "$root/etc/systemd/system/multi-user.target.wants/t9-led-display.service"
  cat > "$root/etc/kernel/postinst.d/zz-t9-boot" <<'EOF'
#!/bin/sh
set -e
[ -x /usr/lib/t9-kernel/select-boot ] || exit 0
/usr/lib/t9-kernel/select-boot
EOF
  chmod 755 "$root/etc/kernel/postinst.d/zz-t9-boot"
  cat > "$root/etc/initramfs/post-update.d/zz-t9-boot" <<'EOF'
#!/bin/sh
set -e
[ -x /usr/lib/t9-kernel/select-boot ] || exit 0
/usr/lib/t9-kernel/select-boot
EOF
  chmod 755 "$root/etc/initramfs/post-update.d/zz-t9-boot"
  cat > "$root/etc/apt/apt.conf.d/99-t9-kernel-boot" <<'EOF'
DPkg::Post-Invoke { "if [ -x /usr/lib/t9-kernel/select-boot ]; then /usr/lib/t9-kernel/select-boot; fi"; };
EOF
}

write_deb() {
  local root="$1" name="$2" version="$3" out="$4" description="$5"
  local debarch=arm64
  mkdir -p "$root/DEBIAN"
  cat > "$root/DEBIAN/control" <<EOF
Package: $name
Version: $version
Architecture: $debarch
Maintainer: T9 kernel build <t9-kernel@local>
Section: kernel
Priority: optional
Depends: kmod, initramfs-tools, u-boot-tools
Description: $description
 Built from Armbian rockchip64 current plus board support from edge that still applies.
EOF
  case "$name" in
    linux-image-t9)
      printf 'Conflicts: linux-image-t9-current, linux-image-t9-edge\nReplaces: linux-image-t9-current, linux-image-t9-edge\n' >> "$root/DEBIAN/control"
      ;;
    linux-dtb-t9)
      printf 'Conflicts: linux-dtb-t9-current, linux-dtb-t9-edge\nReplaces: linux-dtb-t9-current, linux-dtb-t9-edge\n' >> "$root/DEBIAN/control"
      ;;
    linux-headers-t9)
      printf 'Conflicts: linux-headers-t9-current, linux-headers-t9-edge\nReplaces: linux-headers-t9-current, linux-headers-t9-edge\n' >> "$root/DEBIAN/control"
      ;;
  esac
  if [[ "$name" == linux-dtb-t9 ]]; then
    sed -i '/^Depends:/d' "$root/DEBIAN/control"
  fi
  if [[ "$name" == linux-headers-t9 ]]; then
    sed -i '/^Depends:/d' "$root/DEBIAN/control"
  fi
  if [[ "$name" == linux-image-t9 ]]; then
    cat > "$root/DEBIAN/postinst" <<EOF
#!/bin/sh
set -e
version=$version
depmod -a "\$version"
if [ ! -f "/boot/initrd.img-\$version" ]; then
  update-initramfs -c -k "\$version"
else
  update-initramfs -u -k "\$version"
fi
mkimage -A arm64 -O linux -T ramdisk -C gzip -n uInitrd \\
  -d "/boot/initrd.img-\$version" "/boot/uInitrd-\$version"
ln -sfn "vmlinuz-\$version" /boot/Image
ln -sfn "uInitrd-\$version" /boot/uInitrd
if [ -x /usr/lib/t9-kernel/select-boot ]; then
  /usr/lib/t9-kernel/select-boot
fi
exit 0
EOF
    chmod 755 "$root/DEBIAN/postinst"
    cat > "$root/DEBIAN/postrm" <<EOF
#!/bin/sh
set -e
version=$version
if [ "\$1" = remove ] || [ "\$1" = purge ]; then
  rm -f "/boot/initrd.img-\$version" "/boot/uInitrd-\$version"
  image=\$(readlink /boot/Image 2>/dev/null || true)
  initrd=\$(readlink /boot/uInitrd 2>/dev/null || true)
  if [ ! -e /boot/Image ] || [ "\$image" = "vmlinuz-\$version" ]; then
    restored=
    for candidate in /boot/vmlinuz-*-rockchip64; do
      [ -e "\$candidate" ] || continue
      restored=\$candidate
    done
    if [ -n "\$restored" ]; then
      ln -sfn "\$(basename "\$restored")" /boot/Image
    fi
  fi
  if [ ! -e /boot/uInitrd ] || [ "\$initrd" = "uInitrd-\$version" ]; then
    restored=
    for candidate in /boot/uInitrd-*-rockchip64; do
      [ -e "\$candidate" ] || continue
      restored=\$candidate
    done
    if [ -n "\$restored" ]; then
      ln -sfn "\$(basename "\$restored")" /boot/uInitrd
    fi
  fi
fi
exit 0
EOF
    chmod 755 "$root/DEBIAN/postrm"
  fi
  if [[ "$name" == linux-dtb-t9 ]]; then
    cat > "$root/DEBIAN/postinst" <<EOF
#!/bin/sh
set -e
if [ -d /boot ]; then
  ln -sfn dtb-$version /boot/dtb
fi
exit 0
EOF
    chmod 755 "$root/DEBIAN/postinst"
    cat > "$root/DEBIAN/postrm" <<EOF
#!/bin/sh
set -e
version=$version
if [ "\$1" = remove ] || [ "\$1" = purge ]; then
  current=\$(readlink /boot/dtb 2>/dev/null || true)
  if [ ! -e /boot/dtb ] || [ "\$current" = "dtb-\$version" ]; then
    restored=
    for candidate in /boot/dtb-*-rockchip64; do
      [ -d "\$candidate" ] || continue
      restored=\$candidate
    done
    if [ -n "\$restored" ]; then
      ln -sfn "\$(basename "\$restored")" /boot/dtb
    fi
  fi
fi
exit 0
EOF
    chmod 755 "$root/DEBIAN/postrm"
  fi
  dpkg-deb --root-owner-group --build "$root" "$out/${name}_${version}_arm64.deb" >/dev/null
}

case "$MODE" in
  inventory)
    need git
    need python3
    mkdir -p "$WORK_ROOT/reports"
    prepare_armbian
    python3 "$HELPER" inventory --current "$CURRENT_ARCHIVE" --edge "$EDGE_ARCHIVE" \
      --output "$WORK_ROOT/reports/inventory.json"
    ;;
  prepare)
    prepare
    ;;
  build)
    build
    ;;
  latest)
    need git
    need python3
    prepare_armbian
    latest_version_for_series "$BASE_SERIES"
    ;;
  *)
    die "usage: $0 [inventory|prepare|build|latest]"
    ;;
esac
