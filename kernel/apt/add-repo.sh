#!/bin/sh
# Add the T9 kernel apt repository on the TV box.
set -eu

REPO="${1:-}"
if [ -z "$REPO" ] || [ "$#" -ne 1 ]; then
  echo "usage: add-repo.sh OWNER/REPO" >&2
  exit 1
fi

TAG="apt"
KEY_URL="https://github.com/${REPO}/releases/download/${TAG}/t9-kernel-archive-key.asc"
LIST="/etc/apt/sources.list.d/t9-kernel.list"
KEYRING="/usr/share/keyrings/t9-kernel-archive-keyring.gpg"

if [ "$(id -u)" -ne 0 ]; then
  echo "run as root" >&2
  exit 1
fi

if command -v curl >/dev/null 2>&1; then
  curl -fsSL "$KEY_URL" | gpg --dearmor --yes -o "$KEYRING"
elif command -v wget >/dev/null 2>&1; then
  wget -qO- "$KEY_URL" | gpg --dearmor --yes -o "$KEYRING"
else
  echo "curl or wget is required" >&2
  exit 1
fi
printf 'deb [signed-by=%s] https://github.com/%s/releases/download/%s ./\n' "$KEYRING" "$REPO" "$TAG" > "$LIST"
apt-get update
echo "repository added. Install with: apt-get install linux-t9"
