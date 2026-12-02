#!/usr/bin/env bash
# Install WCN3990 Wi-Fi userspace binaries (qrtr-ns / rmtfs / tqftpserv) into
# a prepared rootfs. Binaries come from Debian trixie arm64 .deb packages, so
# no aarch64 cross-toolchain is required: we only download, extract and copy.
#
# Usage: install-dipper-wifi-tools.sh <rootfs-dir>
#
# Version/Filename are pinned below and cached under $STEAMOS_WORK/cache so a
# rebuild is reproducible and works offline once downloaded. The script is
# best-effort by design: make-steamos-dipper.sh treats a failure as "no Wi-Fi,
# use USB-C network" and still produces a valid MVP image.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
R="${1:-}"
CACHE="${STEAMOS_WORK:-${ROOT}/work}/cache/wifi-tools"
MIRROR="${DIPPER_DEBIAN_MIRROR:-https://deb.debian.org/debian}"

# Pinned to what Debian trixie/arm64 ships at project freeze time.
QRTR_PKG="qrtr-tools_1.1-2+b1_arm64.deb"
LIBQRTR_PKG="libqrtr1_1.1-2+b1_arm64.deb"
RMTFS_PKG="rmtfs_1.1-4_arm64.deb"
TQFTPSERV_PKG="tqftpserv_1.1-4_arm64.deb"
PKGS=("$QRTR_PKG" "$LIBQRTR_PKG" "$RMTFS_PKG" "$TQFTPSERV_PKG")
# mirror Filename (may differ from basename) -> use basename under pool paths.
pool_of() {
  case "$1" in
    qrtr-tools_*)       echo "pool/main/q/qrtr/$1" ;;
    libqrtr1_*)         echo "pool/main/q/qrtr/$1" ;;
    rmtfs_*)            echo "pool/main/r/rmtfs/$1" ;;
    tqftpserv_*)        echo "pool/main/t/tqftpserv/$1" ;;
    *) return 1 ;;
  esac
}

log() { echo "install-dipper-wifi-tools: $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

[[ -n "$R" && -d "$R" ]] || die "用法: $0 <rootfs-dir>"
command -v curl >/dev/null || die "需要 curl"
command -v dpkg-deb >/dev/null || die "需要 dpkg-deb"

mkdir -p "$CACHE"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

for pkg in "${PKGS[@]}"; do
  if [[ ! -s "$CACHE/$pkg" ]]; then
    rel="$(pool_of "$pkg")" || die "未知的 .deb: $pkg"
    log "下载 $pkg"
    curl -fsSL --retry 3 -o "$CACHE/$pkg.tmp" "$MIRROR/$rel" \
      || die "下载 $pkg 失败（检查网络/DIPPER_DEBIAN_MIRROR）"
    mv "$CACHE/$pkg.tmp" "$CACHE/$pkg"
  fi
  dpkg-deb -x "$CACHE/$pkg" "$TMP/root" || die "解包 $pkg 失败"
done

# Sanity check: the extracted payload must be aarch64 ELF, not host arch.
for b in qrtr-ns rmtfs tqftpserv; do
  [[ -s "$TMP/root/usr/bin/$b" ]] || die "解包结果缺少 usr/bin/$b"
  if command -v aarch64-linux-gnu-readelf >/dev/null; then
    aarch64-linux-gnu-readelf -h "$TMP/root/usr/bin/$b" 2>/dev/null \
      | grep -q 'Machine:.*AArch64' || die "$b 不是 aarch64 ELF"
  fi
done

log "装入 usr/bin: qrtr-ns qrtr-cfg qrtr-lookup rmtfs tqftpserv"
sudo install -D -m0755 "$TMP/root/usr/bin/qrtr-ns"     "$R/usr/bin/qrtr-ns"
sudo install -D -m0755 "$TMP/root/usr/bin/qrtr-cfg"    "$R/usr/bin/qrtr-cfg"
sudo install -D -m0755 "$TMP/root/usr/bin/qrtr-lookup" "$R/usr/bin/qrtr-lookup"
sudo install -D -m0755 "$TMP/root/usr/bin/rmtfs"       "$R/usr/bin/rmtfs"
sudo install -D -m0755 "$TMP/root/usr/bin/tqftpserv"   "$R/usr/bin/tqftpserv"

log "装入 libqrtr.so.1"
sudo install -D -m0644 "$TMP/root/usr/lib/aarch64-linux-gnu/libqrtr.so.1.1" \
  "$R/usr/lib/libqrtr.so.1.1"
sudo ln -sfn libqrtr.so.1.1 "$R/usr/lib/libqrtr.so.1"

log "完成：Wi-Fi 用户态二进制已就位（qrtr-ns/rmtfs/tqftpserv + libqrtr）"
