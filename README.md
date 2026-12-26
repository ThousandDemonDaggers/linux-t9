# T9 RK3318/RK3328 Linux kernel

This repository builds the Linux kernel for RK3318/RK3328 TV boxes and publishes it as Debian packages. The kernel follows the Armbian rockchip64 **current** branch.

Every run rereads Armbian. If current moves to a later series, the build follows it. The Armbian edge branch is compared at the same time: board files, patches, and options present only there are carried across only when they concern this hardware, are actually missing, and apply cleanly.

## Contents

| Path | Role |
|---|---|
| `kernel/build-rk3318.sh` | Reads Armbian, prepares the sources, builds, and creates the `.deb` packages |
| `kernel/lib/support.py` | Patch inventory, patch application, device trees, and config checks |
| `kernel/config/t9.fragment` | Board options applied after the Armbian configuration merge |
| `kernel/lib/armbian_drivers.py` | Installs the Armbian rockchip64 Wi-Fi and Bluetooth drivers |
| `kernel/apt/build-repo.sh` | Creates the flat apt repository and the metapackage |
| `kernel/apt/add-repo.sh` | Adds the apt repository on the TV box |
| `kernel/apt/t9-kernel-archive-key.asc` | Public key used by `apt` to verify the signature |
| `.github/workflows/rk3318-kernel.yml` | Version check, build, and publication |

## Local use

```bash
./kernel/build-rk3318.sh inventory
./kernel/build-rk3318.sh latest
./kernel/build-rk3318.sh prepare
./kernel/build-rk3318.sh build
```

- `inventory` compares current and edge and writes the patch report.
- `latest` prints the latest version of the current series.
- `prepare` downloads the sources, applies the patches, merges the configuration, and builds the device trees.
- `build` runs `prepare`, builds the kernel and modules, then creates the packages.

Required tools: `git`, `curl`, `python3`, `gpg`, `flex`, `bison`, `make`, `gcc`, `rsync`, `tar`, `xz`, `sha256sum`, `dpkg-deb`, and `mkimage` from `u-boot-tools`. The build uses `gcc-aarch64-linux-gnu` when it is available, otherwise `clang` with `ld.lld`. Packaging the headers with the cross compiler also needs the arm64 C library headers, `libc6-dev-arm64-cross`.

Creating the apt repository also requires `dpkg-dev`, `apt-utils`, and `gnupg`:

```bash
./kernel/apt/build-repo.sh out/kernel-build/artifacts out/apt-repo
```

Sources, reports, and packages are written to `out/kernel-build`. The directory can be changed with `WORK_ROOT`.

## Packages

| Packages | Release |
|---|---|
| `linux-t9`, `linux-image-t9`, `linux-dtb-t9`, `linux-headers-t9` | `apt` |

The kernel release has the form `VERSION-t9`. The package names are distinct from the Armbian packages, so installation does not replace the installed kernel by package name alone.

The image package depends on `kmod`, `initramfs-tools`, and `u-boot-tools`. After installation it runs `depmod`, updates the initramfs, creates `uInitrd`, and sets:

- `/boot/Image` → `vmlinuz-<release>`
- `/boot/uInitrd` → `uInitrd-<release>`

The device tree package sets `/boot/dtb` to `dtb-<release>`. While a T9 image package is installed, a boot hook puts those three links back on the T9 kernel after an Armbian kernel update.

After the box has booted the installed T9 kernel and those three links match it, a cleanup service removes leftover files of older T9 releases. It does not remove the Armbian kernel, and it does not run during package installation.

After Armbian restores the saved LED state, a display service shows the running kernel on the front panel. It holds the start for 2 seconds, scrolls one character every second, holds the end for 2 seconds, and then starts again.

The apt release publishes the image, the device tree, and the metapackage. It also publishes the kernel config, the build manifest, the patch report, and `SHA256SUMS`. The headers are produced by the build and are not included in that repository. Publication happens only when the apt metadata is signed.

## Installation

These packages are for a device that already runs Armbian on the `rk3318-box` board. Add the signed apt repository, then install the kernel.

```bash
curl -fL -o add-repo.sh https://github.com/ThousandDemonDaggers/linux-t9/releases/download/apt/add-repo.sh
sudo sh add-repo.sh ThousandDemonDaggers/linux-t9
sudo apt-get install linux-t9
sudo reboot
```

`add-repo.sh` writes one file, `/etc/apt/sources.list.d/t9-kernel.list`. The system needs `gpg` and either `curl` or `wget`.

Installation updates the initramfs, creates `uInitrd`, and points `/boot/Image`, `/boot/uInitrd`, and `/boot/dtb` at the new kernel. For the front LED, `armbianEnv.txt` must already contain the board overlay, for example:

```text
overlays=rk3318-box-led-conf7
```

The device tree package updates `/boot/dtb`, but does not change that line. Later updates arrive with `apt-get update` and `apt-get upgrade`.

## License

This repository and the kernel packages are distributed under **GPL-2.0**. The text is in [`LICENSE`](LICENSE).

The packages contain the Linux kernel, the Armbian patches, and the board device trees. Anyone who receives the `.deb` packages must also be able to obtain the corresponding source: the scripts in this repository, the kernel version, and the Armbian commit used by the build.
