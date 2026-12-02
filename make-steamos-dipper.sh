#!/usr/bin/env bash
# Assemble boot and userdata images for Xiaomi Mi 8 (dipper, SDM845).
# Device layer only. No FEX/Turnip/gamescope performance work happens here.
#
# Optional bring-up SSH (OPT-IN, empty by default):
#   DIPPER_SSH_ROOT_PASSWORD='...' ./make-steamos-dipper.sh --install
# This bakes a root password + sshd drop-in into the image and enables
# sshd.service. Without it the image keeps the stock locked root, no sshd
# config changes, and sshd stays disabled.
set -euo pipefail

PORT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${PORT_ROOT}/dipper.env"
KCOMMON="${PORT_ROOT}/external-and-mods/kernel-common"
SOC_DIR="${PORT_ROOT}/external-and-mods/kernel-sdm845"

die() { echo "make-steamos-dipper: $*" >&2; exit 1; }
MODE="${1:-}"
shift || true
SKIP_COPY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-copy) SKIP_COPY=1 ;;
    --from-rootfs) SRC_ROOTFS="$2"; shift ;;
    *) die "不认识的参数: $1" ;;
  esac
  shift
done
case "$MODE" in --kernel-only|--install) ;; *) die "用法: $0 --kernel-only | --install [--from-rootfs DIR] [--skip-copy]" ;; esac

# Device-signed firmware is mandatory unless explicitly making a diagnostic
# image. The marker travels with the kit and flash --install rejects it.
if [[ "$MODE" == --install && "${DIPPER_FW_GENERIC_OK:-}" != 1 ]]; then
  [[ -n "$FIRMWARE_DIR" ]] || die "--install 需要 DIPPER_FW_DIR —— 先跑 scripts/extract-dipper-firmware.sh"
  [[ -d "$FIRMWARE_DIR" ]] || die "DIPPER_FW_DIR=$FIRMWARE_DIR 不是目录"
  "${PORT_ROOT}/scripts/assert-dipper-firmware.sh" "$FIRMWARE_DIR" || die "固件断言失败"
fi

img="${KOUT}/boot/Image"
dtb="${KOUT}/dtbs/${DTB}.dtb"
[[ -d "$KOUT" ]] || die "没有内核输出目录: $KOUT"
[[ -s "$img" ]] || die "没有 $img —— 需要 KEEP_IMAGE=1"
[[ -s "$dtb" ]] || die "没有 $dtb —— 需要 DTBS=$DTB"

mkdir -p "$OUT"

pack_boot() { # $1 = output filename
  local name="$1" payload="${OUT}/payload.gz" cmdline
  gzip -9 -n -c "$img" >"$payload"
  cat "$dtb" >>"$payload"
  cmdline="$(
    CMDLINE_QUIET=1 \
    KERNEL_CMDLINE_EXTRA="panic=120 steamos.usbshell=1 steamos.root=PARTLABEL=userdata steamos.bootlabel=steamos-arm-no-boot-partition initcall_blacklist=simpledrm_platform_driver_init" \
    bash -c "source '${SOC_DIR}/soc.env'; source '${KCOMMON}/cmdline.sh'; build_cmdline PARTLABEL=userdata"
  )"
  export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(stat -c %Y "$img")}"
  python3 "${KCOMMON}/mkbootimg-v0.py" \
    --kernel "$payload" --cmdline "$cmdline" \
    --pagesize "$PAGESIZE" --kernel-addr "$KERNEL_ADDR" \
    --ramdisk-addr "$RAMDISK_ADDR" --tags-addr "$TAGS_ADDR" \
    --second-addr "$SECOND_ADDR" --out "${OUT}/${name}"
  rm -f "$payload"
  echo "cmdline: $cmdline"
}

sums() {
  # Cover the firmware-origin marker too, so a tampered DEVICE-FIRMWARE
  # cannot be substituted after the kit is built. GENERIC-FIRMWARE is a
  # diagnostic marker and is excluded (it is only present in diagnostic kits).
  (cd "$OUT" && {
    sha256sum ./*.img
    if [[ -f DEVICE-FIRMWARE ]]; then sha256sum DEVICE-FIRMWARE; fi
  } >SHA256SUMS)
}

if [[ "$MODE" == --kernel-only ]]; then
  pack_boot boot-debug.img
  pack_boot boot.img
  sums
  echo "kernel: $KOUT"
  ls -l "${OUT}/boot-debug.img" "${OUT}/boot.img"
  echo "下一步: ./flash-dipper.sh --test 或 --boot"
  exit 0
fi

# --install: rootfs assembly.
for c in rsync mkfs.ext4 losetup uuidgen; do command -v "$c" >/dev/null || die "缺少 $c"; done
KREL="$(basename "$(readlink -f "$KOUT")")"
[[ -d "$KOUT/modules/$KREL" ]] || die "没有 $KOUT/modules/$KREL"
[[ -d "$KOUT/firmware" ]] || die "没有 $KOUT/firmware"

if [[ "$SKIP_COPY" -eq 1 ]]; then
  [[ -x "$ROOTFS_BUILD/usr/bin/bash" ]] || die "--skip-copy 但 $ROOTFS_BUILD 没有 rootfs"
  echo "==> 跳过复制，沿用 $ROOTFS_BUILD"
else
  [[ -x "$ROOTFS_SRC/usr/bin/bash" ]] || die "没有源 rootfs $ROOTFS_SRC —— 先跑 scripts/fetch-steamos-rootfs.sh"
  [[ "$(readlink -f "$ROOTFS_SRC")" != "$(readlink -f "$ROOTFS_BUILD")" ]] || die "源和目标不能相同"
  # A recursive chown of the whole work directory once packed uid 1000 into
  # the device rootfs, breaking sudo and gamescope. Fail fast before another
  # image is built from a chowned tree.
  [[ "$(stat -c %u:%g "$ROOTFS_SRC")" == 0:0 ]] \
    || die "源 rootfs 必须是 root:root: $ROOTFS_SRC"
  [[ "$(stat -c %u:%g "$ROOTFS_SRC/usr/bin/sudo")" == 0:0 &&
     "$(stat -c %a "$ROOTFS_SRC/usr/bin/sudo")" == 4755 ]] \
    || die "/usr/bin/sudo 必须是 root:root 4755"
  [[ "$(stat -c %u:%g "$ROOTFS_SRC/usr/share/gamescope")" == 0:0 ]] \
    || die "/usr/share/gamescope 必须是 root:root"
  echo "==> 复制 rootfs $ROOTFS_SRC → $ROOTFS_BUILD"
  sudo mkdir -p "$ROOTFS_BUILD"
  sudo rsync -aHAX --numeric-ids --delete "${ROOTFS_SRC}/" "${ROOTFS_BUILD}/"
fi

echo "==> 装入内核模块与固件（$KREL）"
sudo mkdir -p "$ROOTFS_BUILD/usr/lib/modules" "$ROOTFS_BUILD/usr/lib/firmware"
sudo rm -rf "$ROOTFS_BUILD"/usr/lib/modules/*
sudo cp -a "$KOUT/modules/$KREL" "$ROOTFS_BUILD/usr/lib/modules/$KREL"
sudo rsync -a --checksum "$KOUT/firmware/" "$ROOTFS_BUILD/usr/lib/firmware/"
sudo mkdir -p "$ROOTFS_BUILD/opt/steamos-dipper/$KREL"
sudo cp -a "$KOUT/config-$KREL" "$KOUT/dtbs" "$ROOTFS_BUILD/opt/steamos-dipper/$KREL/"

if [[ -n "$FIRMWARE_DIR" && -d "$FIRMWARE_DIR" ]]; then
  echo "==> 盖上机内签名固件"
  sudo rsync -a "${FIRMWARE_DIR}/" "$ROOTFS_BUILD/usr/lib/firmware/"
  # Drop the stale root-level alias that very early kits shipped. The one
  # tqftpserv needs is the machine-directory alias inside FIRMWARE_DIR, and
  # that arrives with the rsync above -- do not remove it.
  sudo rm -f "$ROOTFS_BUILD/usr/lib/firmware/wlanmdsp.mbn"
  rm -f "$OUT/GENERIC-FIRMWARE"
  {
    echo "机内签名固件，取自 DIPPER_FW_DIR=${FIRMWARE_DIR}"
    echo "构建时间 $(date -Is)"
    (cd "$FIRMWARE_DIR" && find . -type f -print0 | sort -z | xargs -0 sha256sum)
  } >"$OUT/DEVICE-FIRMWARE"
else
  rm -f "$OUT/DEVICE-FIRMWARE"
  cat >"$OUT/GENERIC-FIRMWARE" <<'FWEOF'
这个 kit 没有 dipper 机内签名固件；GPU/PAS 很可能初始化失败。
flash-dipper.sh --install 会拒绝它；重建时设置 DIPPER_FW_DIR。
FWEOF
fi

echo "==> 装入 InputPlumber"
sudo "${PORT_ROOT}/scripts/install-inputplumber.sh" "$ROOTFS_BUILD"

echo "==> 装入 dipper-overlay"
sudo "${PORT_ROOT}/scripts/apply-dipper-overlay.sh" "$ROOTFS_BUILD"

echo "==> 去 VR 化"
sudo "${PORT_ROOT}/scripts/apply-dipper-devr.sh" "$ROOTFS_BUILD"

echo "==> 移除 A/B / RAUC / by-partsets 残留"
sudo "${PORT_ROOT}/scripts/remove-ab-rauc.sh" "$ROOTFS_BUILD"

# Optional bring-up SSH: only when the packager explicitly sets a password.
if [[ -n "${DIPPER_SSH_ROOT_PASSWORD:-}" ]]; then
  echo "==> 配置 root SSH 密码（来自 DIPPER_SSH_ROOT_PASSWORD）"
  sudo env DIPPER_SSH_ROOT_PASSWORD="$DIPPER_SSH_ROOT_PASSWORD" \
    "${PORT_ROOT}/scripts/configure-dipper-ssh.sh" "$ROOTFS_BUILD"
else
  echo "==> 未设置 DIPPER_SSH_ROOT_PASSWORD：保留 locked root，不启用 SSH"
fi

sudo mkdir -p "$ROOTFS_BUILD/var/lib/overlays/etc/upper" "$ROOTFS_BUILD/var/lib/overlays/etc/work"
for u in inputplumber.service qrtr-ns.service rmtfs.service tqftpserv.service; do
  if [[ -f "$ROOTFS_BUILD/usr/lib/systemd/system/$u" ]]; then
    sudo mkdir -p "$ROOTFS_BUILD/usr/lib/systemd/system/multi-user.target.wants"
    sudo ln -sfn "../$u" "$ROOTFS_BUILD/usr/lib/systemd/system/multi-user.target.wants/$u"
  fi
done

# Audio: dipper-alsa-ucm.service applies the HiFi verb with alsaucm *before*
# PipeWire starts, which is what turns the FE->BE routes on. The three outputs
# are then published as explicit nodes by
# etc/pipewire/pipewire.conf.d/99-dipper-alsa-nodes.conf, so each one gets its
# own name and shows up separately.
#
# The ordering is not optional. q6asm refuses to open a PCM whose backend route
# is off, so a node that opens the PCM during PipeWire startup fails with EINVAL
# and, because it was created from context.objects, takes PipeWire down with it.
# ACP cannot break that dependency because it only applies a profile after
# WirePlumber is up. Hence: routes first (oneshot unit), nodes second.
#
# ACP's own card monitor is disabled in 99-dipper-alsa.conf so it does not build
# a second, duplicate set of nodes for the same PCMs.
u=dipper-alsa-ucm.service
if [[ -f "$ROOTFS_BUILD/usr/lib/systemd/user/$u" ]]; then
  sudo mkdir -p "$ROOTFS_BUILD/home/steamos/.config/systemd/user/default.target.wants"
  sudo ln -sfn "/usr/lib/systemd/user/$u" \
    "$ROOTFS_BUILD/home/steamos/.config/systemd/user/default.target.wants/$u"
fi

echo "==> Wi-Fi 用户态工具（可选，失败只告警）"
if [[ "${DIPPER_SKIP_WIFI_TOOLS:-0}" != 1 ]]; then
  "${PORT_ROOT}/scripts/install-dipper-wifi-tools.sh" "$ROOTFS_BUILD" \
    || echo "WARN Wi-Fi 工具安装跳过 —— MVP 用 USB-C 网络"
else
  echo "    DIPPER_SKIP_WIFI_TOOLS=1，跳过"
fi

sudo mkdir -p "$ROOTFS_BUILD/var/lib"
sudo touch "$ROOTFS_BUILD/var/lib/dipper-firstboot-pending"
sudo mkdir -p "$ROOTFS_BUILD/usr/lib/systemd/system/sysinit.target.wants"
sudo ln -sfn ../../dipper-firstboot.service \
  "$ROOTFS_BUILD/usr/lib/systemd/system/sysinit.target.wants/dipper-firstboot.service"
sudo truncate -s 0 "$ROOTFS_BUILD/etc/machine-id"
[[ -f "$ROOTFS_BUILD/var/lib/overlays/etc/upper/machine-id" ]] \
  && sudo truncate -s 0 "$ROOTFS_BUILD/var/lib/overlays/etc/upper/machine-id"

root_uuid="$(uuidgen)"
printf '%s\n' \
  "# SteamOS ARM (sdm845, Xiaomi Mi 8/dipper)" \
  "UUID=${root_uuid}  /  ext4  defaults,noatime,commit=30,x-systemd.growfs  0 1" \
  | sudo tee "$ROOTFS_BUILD/etc/fstab" >/dev/null
sudo cp -a "$ROOTFS_BUILD/etc/fstab" "$ROOTFS_BUILD/var/lib/overlays/etc/upper/fstab"

echo "==> rootfs 断言"
# "ssh" tells the assertion SSH was configured on purpose; without it the
# assertion requires locked root and no debug drop-in.
sudo "${PORT_ROOT}/scripts/assert-dipper-rootfs.sh" "$ROOTFS_BUILD" "$KREL" \
  $([[ -n "${DIPPER_SSH_ROOT_PASSWORD:-}" ]] && echo ssh) \
  || die "rootfs 断言失败"

used_mib="$(sudo du -sm --exclude=proc --exclude=sys --exclude=dev --exclude=tmp --exclude=run "$ROOTFS_BUILD" | awk '{print $1}')"
root_mib=$((used_mib + 1024 + used_mib / 50 + 128))
raw="${WORK}/.userdata-dipper.img"
echo "==> userdata: ${root_mib} MiB ext4 UUID=${root_uuid}"
rm -f "$raw"
truncate -s "${root_mib}M" "$raw"
sudo mkfs.ext4 -q -F -L steamos -U "$root_uuid" -m 1 "$raw"

MNT="${WORK}/.dipper-img-mnt"
LOOPDEV=""
cleanup_img() {
  mountpoint -q "$MNT" 2>/dev/null && sudo umount "$MNT"
  [[ -n "$LOOPDEV" ]] && sudo losetup -d "$LOOPDEV" 2>/dev/null
  LOOPDEV=""
}
trap cleanup_img EXIT
sudo mkdir -p "$MNT"
LOOPDEV="$(sudo losetup -f --show "$raw")"
[[ -n "$LOOPDEV" ]] || die "losetup 失败"
sudo mount "$LOOPDEV" "$MNT"
sudo rsync -aHAX --numeric-ids \
  --exclude='/dev/**' --exclude='/proc/**' --exclude='/sys/**' \
  --exclude='/tmp/**' --exclude='/run/**' \
  "${ROOTFS_BUILD}/" "${MNT}/"
sudo mkdir -p "$MNT/dev" "$MNT/proc" "$MNT/sys" "$MNT/tmp" "$MNT/run"

printf '%s\n' \
  "# SteamOS ARM (sdm845, Xiaomi Mi 8/dipper)" \
  "UUID=${root_uuid}  /  ext4  defaults,noatime,commit=30,x-systemd.growfs  0 1" \
  | sudo tee "$MNT/etc/fstab" >/dev/null
sudo mkdir -p "$MNT/var/lib/overlays/etc/upper"
sudo cp -a "$MNT/etc/fstab" "$MNT/var/lib/overlays/etc/upper/fstab"

sudo mkdir -p "$MNT/opt/steamos-dipper"
printf '%s\n' \
  "soc=sdm845" "device=Xiaomi Mi 8 (dipper)" "kernel=${KREL}" \
  "built=$(date -Iseconds)" "root_uuid=${root_uuid}" "root=PARTLABEL=userdata" \
  | sudo tee "$MNT/opt/steamos-dipper/IMAGE.txt" >/dev/null

sync
cleanup_img
trap - EXIT
sudo e2fsck -fy "$raw" >/dev/null || true
sudo chown "$(id -u):$(id -g)" "$raw"

pack_boot boot.img
# Keep the debug/test image in sync with the installed one. Both are built
# from the same KOUT Image+DTB and identical cmdline; only the filename
# differs (flash --boot/--test uses boot-debug.img). Previously --install
# left a stale boot-debug.img from an older kernel, so --test shipped an
# outdated image without e.g. the TAS2557 driver.
pack_boot boot-debug.img
if command -v img2simg >/dev/null; then
  img2simg "$raw" "${OUT}/userdata.img"
  rm -f "$raw"
else
  mv "$raw" "${OUT}/userdata.img"
fi
sums
ls -lh "$OUT"
echo "完成。下一步: ./flash-dipper.sh --install"
