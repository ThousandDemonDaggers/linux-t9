#!/usr/bin/env bash
# Build a flat apt repository from the T9 kernel packages.
set -euo pipefail

ARTIFACTS="${1:?artifact directory}"
OUT="${2:?output directory}"
KEY_ID="${APT_SIGNING_KEY:-}"

rm -rf "$OUT"
mkdir -p "$OUT"

version=""
for deb in "$ARTIFACTS"/linux-image-t9_*.deb "$ARTIFACTS"/linux-dtb-t9_*.deb; do
  [[ -f "$deb" ]] || { echo "missing package: $deb" >&2; exit 1; }
  cp "$deb" "$OUT/"
  if [[ -z "$version" ]]; then
    version="$(dpkg-deb -f "$deb" Version)"
  fi
done

meta="$(mktemp -d)"
mkdir -p "$meta/DEBIAN"
cat > "$meta/DEBIAN/control" <<EOF
Package: linux-t9
Version: $version
Architecture: arm64
Maintainer: T9 kernel build <t9-kernel@local>
Section: kernel
Priority: optional
Depends: linux-image-t9 (= $version), linux-dtb-t9 (= $version)
Conflicts: linux-t9-current, linux-t9-edge
Replaces: linux-t9-current, linux-t9-edge
Description: T9 RK3318 kernel
 Installs the kernel image and the RK3318 device trees.
EOF
dpkg-deb --root-owner-group --build "$meta" "$OUT/linux-t9_${version}_arm64.deb" >/dev/null
rm -rf "$meta"

(
  cd "$OUT"
  dpkg-scanpackages --multiversion . /dev/null > Packages
  gzip -9c Packages > Packages.gz
  apt-ftparchive release . > Release
)

if [[ -n "$KEY_ID" ]]; then
  gpg --batch --yes --default-key "$KEY_ID" --detach-sign --armor -o "$OUT/Release.gpg" "$OUT/Release"
  gpg --batch --yes --default-key "$KEY_ID" --clearsign -o "$OUT/InRelease" "$OUT/Release"
fi

echo "apt repository written to $OUT for $version"
