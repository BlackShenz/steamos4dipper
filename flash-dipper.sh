#!/usr/bin/env bash
# Safe fastboot installer for Xiaomi Mi 8 (dipper).
# The dipper is a non-A/B device: partitions are boot/dtbo/userdata, not boot_a/b.
# --test writes boot only; --install additionally writes userdata.
# No path here writes bootloader, metadata or modem.
set -euo pipefail

PORT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${PORT_ROOT}/dipper.env"
FASTBOOT="${FASTBOOT:-fastboot}"
KIT="$OUT"
MODE="${1:-}"
ARG2="${2:-}"

die() { echo "flash-dipper: $*" >&2; exit 1; }
fb() { "$FASTBOOT" "$@"; }

[[ "$MODE" == --test || "$MODE" == --install || "$MODE" == --boot ]] \
  || die "用法: $0 --test | --install ERASE | --boot"
[[ -d "$KIT" ]] || die "没有 kit: $KIT"
command -v "$FASTBOOT" >/dev/null || die "找不到 fastboot: $FASTBOOT"

var() { fb getvar "$1" 2>&1 | sed -n 's/^.*: *//p' | head -1 | tr -d '\r'; }
product="$(var product)"
[[ -z "$EXPECT_PRODUCT" || "$product" == *"$EXPECT_PRODUCT"* ]] \
  || die "product '$product' 不是 $EXPECT_PRODUCT"
unlocked="$(var unlocked)"
[[ "$unlocked" == yes || "$unlocked" == true ]] || die "bootloader 未解锁: '$unlocked'"
# dipper 是非 A/B 设备，没有 current-slot；分区名也无 _a/_b 后缀。

case "$MODE" in
  --test)
    if [[ "${DIPPER_ASSUME_YES:-0}" == 1 ]]; then
      ans=YES
    else
      [[ -t 0 ]] || die "$MODE 需要交互终端确认"
      read -r -p "只刷 boot 分区，擦 dtbo 分区。输入 YES: " ans
    fi
    [[ "$ans" == YES ]] || die "没有输入 YES"
    ;;
  --install)
    [[ "$ARG2" == ERASE ]] || die "--install 必须显式输入: $0 --install ERASE"
    # Device-signed firmware is mandatory. A generic kit cannot initialize the
    # GPU zap / PAS blobs and must never be installed, regardless of env vars.
    [[ -f "$KIT/DEVICE-FIRMWARE" ]] \
      || die "$KIT 没有 DEVICE-FIRMWARE；拒绝刷入 GENERIC-FIRMWARE kit"
    if [[ "${DIPPER_ASSUME_YES:-0}" == 1 ]]; then
      ans=ERASE
    else
      [[ -t 0 ]] || die "--install 需要交互终端确认"
      read -r -p "将擦掉 userdata（Android /data）并安装 SteamOS。输入 ERASE: " ans
      [[ "$ans" == ERASE ]] || die "没有输入 ERASE"
    fi
    ;;
  --boot)
    ;;
esac

img="$KIT/boot-debug.img"
[[ "$MODE" == --install ]] && img="$KIT/boot.img"

# This assertion is wired into every write path and checks the image that
# will actually be flashed/booted.
"${PORT_ROOT}/scripts/assert-dipper-boot-image.sh" \
  "$img" "$KIT" "${PORT_ROOT}/external-and-mods/kernel-sdm845/dts/sdm845-xiaomi-dipper.dts" \
  || die "boot 镜像断言失败"
[[ -s "$img" ]] || die "没有 $img"
(cd "$KIT" && sha256sum -c --quiet SHA256SUMS) || die "SHA256SUMS 校验失败"

# --install writes userdata too, so validate the whole kit first. The kit
# assertion also rejects a lingering GENERIC-FIRMWARE marker.
if [[ "$MODE" == --install ]]; then
  "${PORT_ROOT}/scripts/assert-dipper-kit.sh" "$KIT" || die "kit 断言失败"
fi

size="$(stat -c %s "$img")"
limit=$((BOOT_PART_SIZE))
[[ "$size" -le "$limit" ]] || die "boot 镜像 $size > 分区 $limit"

case "$MODE" in
  --boot)
    fb boot "$img"
    echo "==> fastboot boot 完成，设备未写入"
    ;;
  --test)
    fb erase dtbo
    fb flash boot "$img"
    echo "==> 测试 boot 已写入 boot；dtbo 已擦除"
    ;;
  --install)
    # INSTALL-ONLY REGION BEGIN
    fb erase dtbo
    fb flash boot "$KIT/boot.img"
    fb erase userdata
    fb flash userdata "$KIT/userdata.img"
    # INSTALL-ONLY REGION END
    echo "==> 安装完成。不要自动重启。"
    ;;
esac
