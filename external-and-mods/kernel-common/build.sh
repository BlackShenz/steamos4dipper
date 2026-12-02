#!/usr/bin/env bash
# Kernel for SteamOS ARM, one build per device.
#   bash external-and-mods/kernel-common/build.sh sdm845-dipper
#
# Sources (pinned in external-and-mods/kernel-<device>/soc.env):
#   linux-${KVER}             kernel.org mainline release
#   linux-firmware            Adreno microcode
#   device ROM                vendor-signed ADSP/CDSP/zap, extracted separately
#
# The device's own patches, DTS and kernel config live in
# kernel-<device>/{patches,dts,*.config}; the SteamOS config fragment
# (steamos.config) and initramfs are shared. Nothing is read from
# reference/, which only holds upstream sources kept for comparison.
#
# Output: output/<release>/{boot/KERNEL, modules/<release>, firmware/}
#
# KERNEL is an Android boot image (header v0): gzip(Image) + appended DTBs
# + a busybox initramfs (initramfs/init), as the bootimg ramdisk or, with
# EMBED_INITRAMFS=1 in soc.env, built into the Image. ABL v1.1.8+ reads
# `model` from each DTB and boots the one matching "Set device model".
# The image builder patches the real root=PARTUUID= into the cmdline.
#
# Runs on aarch64 Linux (native, tested on Ubuntu 24.04 in Colima), or on
# x86_64 as a cross build through build-gcc15.sh.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORT_ROOT="$(cd "${HERE}/../.." && pwd)"

SOC_ARG="${1:-}"
[[ "$SOC_ARG" =~ ^[a-z0-9-]+$ ]] || { echo "usage: $0 <device> [--repack-boot]" >&2; exit 2; }
shift
SOC_DIR="${PORT_ROOT}/external-and-mods/kernel-${SOC_ARG}"
[[ -f "${SOC_DIR}/soc.env" ]] || { echo "no ${SOC_DIR}/soc.env" >&2; exit 2; }
# shellcheck source=../kernel-sm8650/soc.env
source "${SOC_DIR}/soc.env"

# KNAME names the build, its work dir and its release. PORT_DIRS lists the
# kernel-* folders whose patches/, dts/ and steamos.config apply, in order;
# it defaults to this device's own folder.
KNAME="${KNAME:-$SOC}"
read -ra PORT_DIRS_A <<<"${PORT_DIRS:-kernel-${SOC_ARG}}"
port_dir() { echo "${PORT_ROOT}/external-and-mods/$1"; }

LOCALVERSION="${LOCALVERSION:--${KNAME}-steamos}"
DTBS="${DTBS_OVERRIDE:-$DTBS}"

WORK="${WORK:-/work/kernel-${KNAME}}"
CACHE="${WORK}/cache"
SRC="${WORK}/linux-${KVER}"
OUT_BASE="${OUT_BASE:-${WORK}/output}"
JOBS="${JOBS:-$(nproc)}"

log() { printf '[kernel-%s] %s\n' "$KNAME" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

# Native on aarch64, or cross from anything else with CROSS_COMPILE set
# (build-gcc15.sh does that on an x86_64 host).
if [[ "$(uname -m)" != aarch64 ]]; then
  [[ -n "${CROSS_COMPILE:-}" ]] || die "build on aarch64 Linux, or set CROSS_COMPILE (e.g. aarch64-linux-gnu-)"
  export ARCH=arm64 CROSS_COMPILE
fi

check_deps() {
  local missing=() c
  for c in make gcc ${CROSS_COMPILE:+${CROSS_COMPILE}gcc} bc bison flex python3 curl tar xz gzip cpio kmod patch perl rsync; do
    command -v "$c" >/dev/null || missing+=("$c")
  done
  [[ -f /usr/include/openssl/ssl.h ]] || missing+=(libssl-dev)
  [[ -f /usr/include/gelf.h ]] || missing+=(libelf-dev)
  if ((${#missing[@]})); then
    die "missing: ${missing[*]}  (sudo apt-get install -y build-essential bc bison flex libssl-dev libelf-dev python3 curl xz-utils cpio kmod patch rsync dwarves)"
  fi
}

fetch() {
  local url="$1" dest="$2"
  [[ -s "$dest" ]] && return 0
  mkdir -p "$(dirname "$dest")"
  log "download ${url}"
  curl -fL --retry 3 -o "${dest}.part" "$url"
  mv -f "${dest}.part" "$dest"
}

prepare_source() {
  # KSRC_URL (soc.env): a kernel tree's source tarball instead of kernel.org's
  # release, for a device whose support is not in mainline yet.
  local tarball="${CACHE}/linux-${KVER}.tar.xz"
  if [[ -n "${KSRC_URL:-}" ]]; then
    tarball="${CACHE}/linux-${KNAME}-${KSRC_URL##*/}"
    fetch "$KSRC_URL" "$tarball"
    [[ -z "${KSRC_SHA256:-}" ]] || echo "${KSRC_SHA256}  ${tarball}" | sha256sum -c --quiet || die "source hash mismatch: $tarball"
  else
    fetch "https://cdn.kernel.org/pub/linux/kernel/v${KVER%%.*}.x/linux-${KVER}.tar.xz" "$tarball"
  fi
  local patch_digest pd
  patch_digest="$( { echo "${KSRC_URL:-} ${PATCH_SKIP:-} ${PORT_DIRS_A[*]}"; for pd in "${PORT_DIRS_A[@]}"; do pd="$(port_dir "$pd")"; find "$pd" -path "${pd}/patches/*" -type f -o -path "${pd}/dts/*" -type f | sort; done | xargs -r sha256sum | cut -d" " -f1; } | sha256sum | cut -d" " -f1)"
  if [[ -f "${SRC}/.${KNAME}-patched" && "$(cat "${SRC}/.${KNAME}-patched")" == "$patch_digest" ]]; then
    log "source already patched: ${SRC}"
    return 0
  fi
  rm -rf "$SRC"
  mkdir -p "$WORK"
  log "extract $(basename "$tarball")"
  if [[ -n "${KSRC_URL:-}" ]]; then
    # Into a scratch dir first: the tree's top folder is named after the
    # commit, and listing the tarball through head(1) died of SIGPIPE under
    # pipefail.
    local x
    x="$(mktemp -d -p "$WORK" ksrc.XXXXXX)"
    tar -C "$x" -xf "$tarball"
    [[ "$(find "$x" -mindepth 1 -maxdepth 1 | wc -l)" == 1 ]] || die "$(basename "$tarball") has more than one top folder"
    mv "$x"/* "$SRC"
    rmdir "$x"
  else
    tar -C "$WORK" -xf "$tarball"
  fi

  # The device's own patches, in PORT_DIRS order.
  local pd p pdir
  for pd in "${PORT_DIRS_A[@]}"; do
    pdir="$(port_dir "$pd")/patches"
    [[ -d "$pdir" ]] || { log "skip missing patch dir $pd"; continue; }
    for p in "$pdir"/*.patch; do
      [[ -e "$p" ]] || continue
      if [[ " ${PATCH_SKIP:-} " == *" $(basename "$p") "* ]]; then
        log "skip $(basename "$p") (PATCH_SKIP)"; continue
      fi
      log "patch $(basename "$pd")/$(basename "$p")"
      patch -d "$SRC" -p1 -N --no-backup-if-mismatch -s <"$p" \
        || die "patch failed: $p"
    done
  done

  # Whole device trees, then the appends onto them.
  local app f
  for pd in "${PORT_DIRS_A[@]}"; do
    for f in "$(port_dir "$pd")"/dts/*.dts "$(port_dir "$pd")"/dts/*.dtsi; do
      [[ -e "$f" ]] || continue
      log "dts $(basename "$f")"
      cp "$f" "${SRC}/arch/arm64/boot/dts/qcom/"
    done
  done
  for app in $(for pd in "${PORT_DIRS_A[@]}"; do ls "$(port_dir "$pd")"/dts/*.append 2>/dev/null; done); do
    [[ -e "$app" ]] || continue
    log "append $(basename "$app")"
    # <name>.dts.append goes onto <name>.dts (this used to write <name>.dts.dts,
    # which nothing compiles: the Thor fixes never made it in).
    local target="${SRC}/arch/arm64/boot/dts/qcom/$(basename "$app" .append)"
    [[ -f "$target" ]] || die "append target missing: $target"
    cat "$app" >>"$target"
  done
  local mk="${SRC}/arch/arm64/boot/dts/qcom/Makefile" dtb
  for dtb in $DTBS; do
    grep -q "${dtb}.dtb" "$mk" || echo "dtb-\$(CONFIG_ARCH_QCOM) += ${dtb}.dtb" >>"$mk"
  done
  printf "%s\n" "$patch_digest" > "${SRC}/.${KNAME}-patched"
}

stage_builtin_firmware() {
  # Every signed blob (zap/adsp/modem) comes from the device's own stock ROM,
  # staged by scripts/extract-dipper-firmware.sh into DIPPER_FW_DIR and copied
  # into the rootfs by make-steamos-dipper.sh. What is handled here is only
  # the redistributable microcode and the regulatory db.
  local regdb="${CACHE}/wireless-regdb"
  if [[ ! -f "${regdb}/regulatory.db" ]]; then
    fetch "https://git.kernel.org/pub/scm/linux/kernel/git/wens/wireless-regdb.git/plain/regulatory.db" "${regdb}/regulatory.db"
    fetch "https://git.kernel.org/pub/scm/linux/kernel/git/wens/wireless-regdb.git/plain/regulatory.db.p7s" "${regdb}/regulatory.db.p7s"
  fi
  local ext="${SRC}/external-firmware"
  rm -rf "$ext"
  local ent src dst from sha
  for ent in $BUILTIN_FW; do
    # src:dst or src:dst:sha256
    src="${ent%%:*}"; dst="${ent#*:}"; sha=""
    [[ "$dst" == *:* ]] && { sha="${dst#*:}"; dst="${dst%%:*}"; }
    case "$src" in
      lfw/*)
        from="${CACHE}/linux-firmware-${LINUX_FW_REF}/${src#lfw/}"
        fetch "https://gitlab.com/kernel-firmware/linux-firmware/-/raw/${LINUX_FW_REF}/${src#lfw/}" "$from" ;;
      # dev/<path>: a blob from the device's own stock ROM, staged by
      # scripts/extract-dipper-firmware.sh into DIPPER_FW_DIR. Needed for
      # files the kernel wants before the rootfs is mounted, where only the
      # kernel image's own firmware can be found -- the vendor-signed zap
      # shader is the case that matters, since linux-firmware's generic
      # a630_zap.mbn fails the device's signature check.
      dev/*)
        [[ -n "${DIPPER_FW_DIR:-}" ]] || die "BUILTIN_FW: $src needs DIPPER_FW_DIR (see scripts/extract-dipper-firmware.sh)"
        from="${DIPPER_FW_DIR}/${src#dev/}"
        ;;
      *) die "BUILTIN_FW: unknown source $src (expected lfw/<path> or dev/<path>)" ;;
    esac
    [[ -s "$from" ]] || die "missing firmware $from"
    [[ -z "$sha" ]] || echo "$sha  $from" | sha256sum -c --quiet || die "firmware hash mismatch: $from"
    mkdir -p "$(dirname "${ext}/${dst}")"
    cp -L "$from" "${ext}/${dst}"
  done
  cp -L "${regdb}/regulatory.db" "${regdb}/regulatory.db.p7s" "$ext/"
  (cd "$ext" && find . -type f | sed 's|^\./||' | sort | xargs) >"${WORK}/extra-firmware.list"

  # BUILTIN_FW_EARLY (soc.env): the subset that must be readable before the
  # rootfs is mounted. Everything else stays rootfs-only. Written as a second
  # list so FW_BUILTIN can stay 0 (no wholesale embedding of 14 MB adsp etc.).
  : >"${WORK}/extra-firmware-early.list"
  local e
  for e in ${BUILTIN_FW_EARLY:-}; do
    [[ -f "${ext}/${e}" ]] || die "BUILTIN_FW_EARLY: ${e} is not staged by BUILTIN_FW"
    echo "$e" >>"${WORK}/extra-firmware-early.list"
  done
}

configure() {
  # KCONFIG (soc.env): the base config, a file in kernel-<device>/.
  local cfg
  [[ -n "${KCONFIG:-}" ]] || die "KCONFIG must be set in ${SOC_DIR}/soc.env"
  cfg="${SOC_DIR}/${KCONFIG}"
  [[ -f "$cfg" ]] || die "missing base config $cfg"
  cp "$cfg" "${SRC}/.config"
  # --keep-case: scripts/config upper-cases names otherwise, and options like
  # FONT_TER16x32 then never get set.
  local sc="${SRC}/scripts/config --file ${SRC}/.config --keep-case"
  # EMBED_INITRAMFS=1 (soc.env): the initramfs goes into the Image through
  # this placeholder (uncompressed: the whole Image is gzipped for ABL anyway).
  if [[ "${EMBED_INITRAMFS:-0}" == 1 ]]; then
    $sc --set-str INITRAMFS_SOURCE "$INITRD_CPIO"
    $sc --enable INITRAMFS_COMPRESSION_NONE
  else
    $sc --set-str INITRAMFS_SOURCE ""
  fi
  $sc --set-str LOCALVERSION "$LOCALVERSION"
  $sc --disable LOCALVERSION_AUTO
  # CMDLINE_BUILTIN=1 (soc.env): a stock bootloader passes its own Android
  # cmdline, so the kernel carries ours (root by partition name, CMDLINE_ROOT)
  # and ignores what it is given.
  if [[ "${CMDLINE_BUILTIN:-0}" == 1 ]]; then
    $sc --set-str CMDLINE "$(bash -c "source '${SOC_DIR}/soc.env'; source '${HERE}/cmdline.sh'; build_cmdline '${CMDLINE_ROOT:?CMDLINE_BUILTIN needs CMDLINE_ROOT}'")"
    $sc --enable CMDLINE_FORCE
    $sc --disable CMDLINE_FROM_BOOTLOADER
  fi
  # FW_BUILTIN=0 (soc.env): nothing built in; the same files still go to
  # the rootfs (install_output) and load from there.
  # BUILTIN_FW_EARLY overrides that for the handful of files needed before
  # rootfs mount (GPU microcode and regulatory.db). The regdomain is pinned
  # by ieee80211_regdom in soc.env so the driver's EEPROM hint cannot pick
  # a bad 5GHz domain.
  if [[ -n "${BUILTIN_FW_EARLY:-}" ]]; then
    $sc --set-str EXTRA_FIRMWARE "$(tr '\n' ' ' <"${WORK}/extra-firmware-early.list")"
    $sc --set-str EXTRA_FIRMWARE_DIR "external-firmware"
  elif [[ "${FW_BUILTIN:-1}" == 1 ]]; then
    $sc --set-str EXTRA_FIRMWARE "$(cat "${WORK}/extra-firmware.list")"
    $sc --set-str EXTRA_FIRMWARE_DIR "external-firmware"
  else
    $sc --set-str EXTRA_FIRMWARE ""
  fi
  # Merge the SteamOS fragment (see steamos.config for why each is needed),
  # then the SoC's own (kernel-<soc>/steamos.config), if any.
  local frag="${WORK}/steamos.config.merged"
  cat "${HERE}/steamos.config" >"$frag"
  local pd
  for pd in "${PORT_DIRS_A[@]}"; do
    [[ -f "$(port_dir "$pd")/steamos.config" ]] && cat "$(port_dir "$pd")/steamos.config" >>"$frag"
  done
  local line opt val
  while IFS= read -r line; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    opt="${line%%=*}"; val="${line#*=}"; opt="${opt#CONFIG_}"
    case "$val" in
      y) $sc --enable "$opt" ;;
      m) $sc --module "$opt" ;;
      n) $sc --disable "$opt" ;;
      \"*) $sc --set-str "$opt" "$(eval echo "$val")" ;;
      *) $sc --set-val "$opt" "$val" ;;
    esac
  done <"$frag"
  make -C "$SRC" olddefconfig >/dev/null
  # Report anything from the fragment that Kconfig refused.
  local bad=0
  while IFS= read -r line; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    opt="${line%%=*}"; val="${line#*=}"
    if [[ "$val" == n ]]; then
      grep -q "^${opt}=" "${SRC}/.config" && { log "WARN ${opt} still set"; bad=1; }
    elif ! grep -qx "${opt}=${val}" "${SRC}/.config"; then
      log "WARN ${opt}=${val} not applied (got: $(grep -E "^(# )?${opt}[= ]" "${SRC}/.config" || echo unset))"; bad=1
    fi
  done <"$frag"
  if ((bad)); then
    # A fragment option that olddefconfig refuses is a real defect: either
    # the symbol was renamed/removed upstream or a needed driver is missing.
    # Silently warning let CONFIG_SND_SOC_TAS2557/IIO_ADC5 "succeed" while the
    # speaker path was dead. Fail the build unless explicitly acknowledged.
    die "some fragment options did not stick (see WARN lines above)"
  fi
  return 0
}

build_kernel() {
  log "make -j${JOBS} Image modules dtbs"
  make -C "$SRC" -j"$JOBS" Image modules dtbs
  KREL="$(make -s -C "$SRC" kernelrelease)"
  log "kernel release ${KREL}"
}

build_initramfs() {
  # Tiny busybox initramfs (initramfs/init): mounts the SD root and writes
  # bootlog.txt to the FAT partition. The configuration verified to boot on
  # the Pocket FIT; also the only log available when the screen stays black.
  local bb="${BUSYBOX:-/bin/busybox}" d="${WORK}/initramfs"
  file "$bb" 2>/dev/null | grep -q "statically linked" \
    || die "need a static busybox (apt install busybox-static)"
  rm -rf "$d"; mkdir -p "$d/root/bin" "$d/root/dev" "$d/root/proc" "$d/root/sys"
  cp "$bb" "$d/root/bin/busybox"
  install -m0755 "${HERE}/initramfs/init" "$d/root/init"
  install -m0755 "${HERE}/initramfs/bootdebug" "$d/root/bootdebug"
  # Test builds only: fixed root files, laid over the installed ones (see init).
  if [[ -n "${INITRAMFS_HOTFIX:-}" ]]; then
    mkdir -p "$d/root/hotfix" && cp -a "${INITRAMFS_HOTFIX}/." "$d/root/hotfix/"
  fi
  (cd "$d/root" && find . | cpio -o -H newc --owner=0:0 2>/dev/null) >"$d/initrd.cpio"
  gzip -9 -n -c "$d/initrd.cpio" >"$d/initrd.gz"
  INITRD="$d/initrd.gz"
  INITRD_CPIO="$d/initrd.cpio"
}

pack_kernel_img() {
  local out="$1" img="${SRC}/arch/arm64/boot/Image" payload dtb f
  payload="$(mktemp)"
  gzip -9 -n -c "$img" >"$payload"
  for dtb in $DTBS; do
    f="${SRC}/arch/arm64/boot/dts/qcom/${dtb}.dtb"
    [[ -f "$f" ]] || die "missing ${f}"
    cat "$f" >>"$payload"
  done
  # Placeholder root; the image builder patches the real PARTUUID in.
  local cmdline
  cmdline="$(bash -c "source '${SOC_DIR}/soc.env'; source '${HERE}/cmdline.sh'; build_cmdline 00000000-02")"
  local rd=(--ramdisk "$INITRD")
  [[ "${EMBED_INITRAMFS:-0}" == 1 ]] && rd=()  # dummy ramdisk: initramfs is in the Image
  python3 "${HERE}/mkbootimg-v0.py" --kernel "$payload" "${rd[@]}" \
    --cmdline "$cmdline" --out "$out"
  rm -f "$payload"
  md5sum "$out" | awk '{print $1"  KERNEL"}' >"$(dirname "$out")/KERNEL.md5"
}

install_output() {
  local o="${OUT_BASE}/${KREL}"
  rm -rf "$o"
  mkdir -p "$o/boot" "$o/modules" "$o/firmware" "$o/dtbs"
  log "modules_install"
  make -C "$SRC" INSTALL_MOD_PATH="$o/staging" INSTALL_MOD_STRIP=1 modules_install >/dev/null
  depmod -b "$o/staging" "$KREL"
  mv "$o/staging/lib/modules/${KREL}" "$o/modules/${KREL}"
  rm -rf "$o/staging"
  rm -f "$o/modules/${KREL}/build" "$o/modules/${KREL}/source"

  log "firmware (rootfs part: GPU microcode, regulatory db)"
  cp -a "${SRC}/external-firmware/." "$o/firmware/"

  local dtb
  for dtb in $DTBS; do cp "${SRC}/arch/arm64/boot/dts/qcom/${dtb}.dtb" "$o/dtbs/"; done
  # KEEP_IMAGE=1 (soc.env): a device booted by its own bootloader takes the
  # plain Image and a DTB alongside KERNEL.
  [[ "${KEEP_IMAGE:-0}" == 1 ]] && cp "${SRC}/arch/arm64/boot/Image" "$o/boot/Image"
  cp "${SRC}/.config" "$o/config-${KREL}"
  cp "${SRC}/System.map" "$o/System.map-${KREL}"
  # CMDLINE_BUILTIN=1: the bootloader passes its own Android cmdline, so ours
  # is built into the Image and no KERNEL image is needed.
  if [[ "${CMDLINE_BUILTIN:-0}" == 1 ]]; then
    log "no KERNEL image (cmdline built in)"
  else
    pack_kernel_img "$o/boot/KERNEL"
  fi
  ln -sfn "$KREL" "${OUT_BASE}/current"
  log "done: $o"
  ls -la "$o/boot" >&2
}

main() {
  if [[ "${1:-}" == --repack-boot ]]; then
    [[ -s "$SRC/arch/arm64/boot/Image" ]] || die "no previously built kernel Image"
    KREL="$(make -s -C "$SRC" kernelrelease)"
    [[ -d "$OUT_BASE/$KREL" ]] || die "no previously built kernel output"
    build_initramfs
    [[ "${EMBED_INITRAMFS:-0}" == 1 ]] && make -C "$SRC" -j"$JOBS" Image
    pack_kernel_img "$OUT_BASE/$KREL/boot/KERNEL"
    log "repacked initramfs: $OUT_BASE/$KREL/boot/KERNEL"
    return
  fi
  check_deps
  mkdir -p "$CACHE"
  prepare_source
  stage_builtin_firmware
  build_initramfs
  configure
  build_kernel
  install_output
}

main "$@"
