#!/usr/bin/env bash
# Extract the Xiaomi-signed firmware blobs that cannot be redistributed.
#
# Usage:
#   scripts/extract-dipper-firmware.sh <modem-dir> <vendor-dir> [OUT]
#
#   modem-dir  contents of modem (FAT): image/adsp.mdt + image/adsp.bNN,
#              and optionally image/mba.mbn, image/modem.mdt + image/modem.bNN,
#              image/wlanmdsp.mbn / image/wlanmdsp.mdt (the Wi-Fi/modem chain)
#   vendor-dir contents of read-only vendor: firmware/a630_zap.elf,
#              firmware/tas2557_uCDSP_aac.bin (or _goer.bin / unsuffixed)
#   OUT        default work/dipper-firmware
#   bt-dir     contents of the bt_firmware partition (image/crnv21.bin).
#              Also read from DIPPER_BT_FW_DIR. Required: the DT names this
#              NVM explicitly and btqca has no fallback for WCN3990.
#
# This script does not mount anything and never writes to the device.
# It produces the exact paths used by sdm845-xiaomi-dipper.dts:
#   qcom/sdm845/Xiaomi/dipper/a630_zap.mbn
#   qcom/sdm845/Xiaomi/dipper/adsp.mbn
#   qcom/sdm845/Xiaomi/dipper/ipa_fws.mbn      (IPA GSI firmware)
#   qcom/sdm845/Xiaomi/dipper/venus.mbn        (Venus video codec, optional)
#   qcom/sdm845/Xiaomi/dipper/tas2557_uCDSP.bin
#   qcom/sdm845/Xiaomi/dipper/mba.mbn          (Wi-Fi/modem, optional)
#   qcom/sdm845/Xiaomi/dipper/modem.mbn        (Wi-Fi/modem, optional)
#   qcom/sdm845/wlanmdsp.mbn                   (WCN3990 WLAN DSP, optional)
#   qcom/sdm845/Xiaomi/dipper/wlanmdsp.mbn     (alias into the dir tqftpserv
#                                               actually resolves against)
#
# The three Wi-Fi/modem blobs are optional: the GPU/ADSP/audio kit must still
# build on ROMs where they are absent. Wi-Fi needs all three plus tqftpserv;
# assert-dipper-firmware.sh reports which are present.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
M="${1:-}"
V="${2:-}"
OUT="${3:-${STEAMOS_WORK:-${ROOT}/work}/dipper-firmware}"
B="${4:-${DIPPER_BT_FW_DIR:-}}"

log() { printf '[dipper-fw] %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

[[ -n "$M" && -n "$V" ]] || die "用法: $0 <modem-dir> <vendor-dir> [OUT]"
[[ -d "$M" ]] || die "$M 不是目录"
[[ -d "$V" ]] || die "$V 不是目录"
command -v python3 >/dev/null || die "需要 python3"

q="$OUT/qcom/sdm845/Xiaomi/dipper"
rm -rf "$OUT"
mkdir -p "$q"

# a630_zap.elf is already a complete ELF in dipper's vendor image. Some
# firmware sets carry only the split .mdt/.bNN form; accept both.
zap=""
for c in "$V/firmware/a630_zap.elf" "$V/firmware/a630_zap.mbn" "$V/a630_zap.elf"; do
  [[ -s "$c" ]] && { zap="$c"; break; }
done
if [[ -n "$zap" ]]; then
  log "a630_zap <- $zap"
  cp -L "$zap" "$q/a630_zap.mbn"
elif [[ -s "$V/firmware/a630_zap.mdt" ]]; then
  log "a630_zap <- split $V/firmware/a630_zap.mdt"
  python3 "$ROOT/scripts/pil-squash.py" \
    "$V/firmware/a630_zap.mdt" "$q/a630_zap.mbn"
else
  die "vendor 里没有 a630_zap.elf / a630_zap.mbn / a630_zap.mdt"
fi

[[ -f "$M/image/adsp.mdt" ]] || die "$M/image 里没有 adsp.mdt"
log "adsp <- $M/image/adsp.mdt"
python3 "$ROOT/scripts/pil-squash.py" "$M/image/adsp.mdt" "$q/adsp.mbn"

tas=""
for c in \
  "$V/firmware/tas2557_uCDSP_aac.bin" \
  "$V/firmware/tas2557_uCDSP_goer.bin" \
  "$V/firmware/tas2557_uCDSP.bin" \
  "$V/tas2557_uCDSP_aac.bin"; do
  [[ -s "$c" ]] && { tas="$c"; break; }
done
[[ -n "$tas" ]] || die "vendor 里没有 tas2557_uCDSP*.bin"
log "tas2557_uCDSP <- $tas"
# The amplifier's uCDSP image is device-signed, so it belongs with the other
# signed blobs, and the DT points at it ("firmware-name" on the tas2557 node,
# handled by the TAS2557 driver patch). It used to sit at the firmware root
# because the driver hardcoded that path.
cp -L "$tas" "$q/tas2557_uCDSP.bin"

# IPA GSI firmware. The DTS enables &ipa, so this is no longer optional: a
# missing file makes ipa probe fail with -ENOENT. Stock ROMs ship it as a
# complete ELF (vendor/firmware/ipa_fws.elf); some ship the split form.
ipa=""
for c in "$V/firmware/ipa_fws.elf" "$V/ipa_fws.elf"; do
  [[ -s "$c" ]] && { ipa="$c"; break; }
done
if [[ -n "$ipa" ]]; then
  log "ipa_fws <- $ipa"
  cp -L "$ipa" "$q/ipa_fws.mbn"
elif [[ -s "$V/firmware/ipa_fws.mdt" ]]; then
  log "ipa_fws <- split $V/firmware/ipa_fws.mdt"
  python3 "$ROOT/scripts/pil-squash.py" \
    "$V/firmware/ipa_fws.mdt" "$q/ipa_fws.mbn"
else
  die "vendor 里没有 ipa_fws.elf / ipa_fws.mdt"
fi

# Venus video codec. The redistributable qcom/venus-5.2/venus.mbn from
# linux-firmware loads fine on db845c but this device's TZ rejects it:
# qcom_scm_pas_init_image() returns -EINVAL, venus_boot() turns that into
# "fail to load video firmware" and the probe fails. Xiaomi signs its own
# copy, which ships split in the modem partition, so extract it like the
# other device-signed blobs and point the DT at it.
venus=""
for c in "$M/image/venus.mbn" "$M/venus.mbn"; do
  [[ -s "$c" ]] && { venus="$c"; break; }
done
if [[ -n "$venus" ]]; then
  log "venus <- $venus"
  cp -L "$venus" "$q/venus.mbn"
elif [[ -s "$M/image/venus.mdt" ]]; then
  log "venus <- split $M/image/venus.mdt"
  python3 "$ROOT/scripts/pil-squash.py" "$M/image/venus.mdt" "$q/venus.mbn"
else
  log "WARN 没有 venus.mbn/.mdt —— 硬件视频解码不可用（不影响其他功能）"
fi

# --- Wi-Fi / modem chain (optional) -----------------------------------------
# On SDM845 the WCN3990 WLAN DSP (wlanmdsp.mbn) is sideloaded onto the modem
# DSP by tqftpserv; ath10k_snoc only reaches FW_READY once that DSP answers
# its QMI WLFW service. mba/modem are stock-signed and device-specific, so they
# come from this user's own modem partition under the Xiaomi/dipper path;
# wlanmdsp is the SDM845 platform image and lives at the canonical path.
#
# wlanmdsp.mbn is the SDM845-platform WLAN DSP image, not device-signed like
# mba/modem/adsp. Keep it at the upstream canonical qcom/sdm845/ path only:
# RockNIX does the same, and a live 2026-11-26 test confirmed tqftpserv 1.1-4
# serves WLFW and creates wlan0 with no Xiaomi/dipper alias. The signed baseband
# blobs stay under qcom/sdm845/Xiaomi/dipper/ (mainline vendor convention).
wifi_missing=0

# MBA is usually a complete ELF in image/mba.mbn; a few ROMs ship it split.
mba=""
for c in "$M/image/mba.mbn" "$M/mba.mbn"; do
  [[ -s "$c" ]] && { mba="$c"; break; }
done
if [[ -n "$mba" ]]; then
  log "mba <- $mba"
  cp -L "$mba" "$q/mba.mbn"
elif [[ -s "$M/image/mba.mdt" ]]; then
  log "mba <- split $M/image/mba.mdt"
  python3 "$ROOT/scripts/pil-squash.py" "$M/image/mba.mdt" "$q/mba.mbn"
else
  log "WARN 没有 mba.mbn/.mdt —— Wi-Fi/modem 将不可用"
  wifi_missing=1
fi

# MPSS is almost always split .mdt + .bNN; pil-squash rebuilds the ELF.
modem=""
for c in "$M/image/modem.mbn" "$M/modem.mbn"; do
  [[ -s "$c" ]] && { modem="$c"; break; }
done
if [[ -n "$modem" ]]; then
  log "modem <- $modem"
  cp -L "$modem" "$q/modem.mbn"
elif [[ -s "$M/image/modem.mdt" ]]; then
  log "modem <- split $M/image/modem.mdt"
  python3 "$ROOT/scripts/pil-squash.py" "$M/image/modem.mdt" "$q/modem.mbn"
else
  log "WARN 没有 modem.mbn/.mdt —— Wi-Fi/modem 将不可用"
  wifi_missing=1
fi

# wlanmdsp.mbn lives at qcom/sdm845/wlanmdsp.mbn in current linux-firmware
# (moved there in 2023 because it is SDM845-platform-specific). Stock ROMs
# may carry it under image/wlanmdsp.mbn or as a split .mdt/.bNN set.
wl=""
for c in "$M/image/wlanmdsp.mbn" "$M/wlanmdsp.mbn" "$M/image/wlanmdsp.mdt"; do
  [[ -s "$c" ]] && { wl="$c"; break; }
done
if [[ -n "$wl" ]]; then
  log "wlanmdsp <- $wl"
  mkdir -p "$OUT/qcom/sdm845"
  if [[ "${wl##*.}" == mdt ]]; then
    python3 "$ROOT/scripts/pil-squash.py" "$wl" "$OUT/qcom/sdm845/wlanmdsp.mbn"
  else
    cp -L "$wl" "$OUT/qcom/sdm845/wlanmdsp.mbn"
  fi

  # Per-machine alias is REQUIRED, not redundant. tqftpserv does not resolve
  # the modem's "/readonly/..." paths against /lib/firmware root: it reads the
  # remoteproc's "firmware" property (qcom/sdm845/Xiaomi/dipper/mba.mbn),
  # takes that directory and appends the requested basename. So the request
  # for wlanmdsp.mbn is only ever served from
  #     /usr/lib/firmware/qcom/sdm845/Xiaomi/dipper/wlanmdsp.mbn
  # With only the canonical qcom/sdm845/wlanmdsp.mbn present, tqftpserv logs
  # "invalid path ... rejecting" + "stat failed", the WLAN DSP never starts,
  # no WLFW QMI service appears, ath10k stays without a wlan0. Verified on
  # 2026-11-29 by removing the alias (wlan0 gone) and restoring it (wlan0 back
  # on the next boot).
  ln -sfn ../../wlanmdsp.mbn "$q/wlanmdsp.mbn"
  log "wlanmdsp: canonical qcom/sdm845/wlanmdsp.mbn + alias in $q"
else
  log "WARN 没有 wlanmdsp.mbn/.mdt —— ath10k 不会拿到 WLAN DSP 服务"
  wifi_missing=1
fi

if (( wifi_missing )); then
  log "Wi-Fi 固件不完整：MVP 仍可用 USB-C 网络；补齐后重跑本脚本即可。"
fi

# NOTE: do NOT copy a630_sqe.fw / a630_gmu.bin from the stock vendor image.
# Stock Mi 8 ROM ships SQE v187, but kernel 7.1.2's a6xx driver requires >=190.
# The redistributable microcode comes from linux-firmware via the kernel builder
# (KOUT/firmware, which make-steamos-dipper.sh installs with --checksum).

# Bluetooth firmware for the WCN3990. Stock MIUI keeps both halves on their
# own bt_firmware partition (referenced as /bt_firmware/image/crnv21.bin from
# the vendor image's ueventd config), not under vendor/firmware:
#
#   crnv21.bin    the NVM: this unit's RF calibration. Not redistributable
#                 and not interchangeable with the generic upstream copy.
#   crbtfw21.tlv  the rampatch (chip patch). Chip-generic in principle, but
#                 the stock one is the build MIUI actually validated against
#                 this RF path, so we take it from the same partition rather
#                 than shipping a 177 KB blob in the repo.
#
# Neither NVM holds a usable BD address, which is why btqca derives that from
# the SoC serial (patch 0036).
#
# Both are resolved against the qca/ prefix (btqca.c:952 for the NVM,
# btqca.c:866 for the rampatch), so the DT lists them as
# "Xiaomi/dipper/crnv21.bin", "Xiaomi/dipper/crbtfw21.tlv" and the files
# belong under /lib/firmware/qca/Xiaomi/dipper/. Every other SDM845 port uses
# the same layout (Sony/tama, OnePlus/enchilada, Xiaomi/polaris, ...); the
# two-entry form matches qcs615-ride.dts.
#
# Nothing is shipped in the overlay: these blobs are Xiaomi-signed and cannot
# be committed, so building from a fresh clone requires this step.
bt_ok=0
if [[ -n "$B" && -d "$B" ]]; then
  for f in crnv21.bin crbtfw21.tlv; do
    src=""
    for c in "$B/image/$f" "$B/$f"; do
      [[ -f "$c" ]] && { src="$c"; break; }
    done
    if [[ -n "$src" ]]; then
      mkdir -p "$OUT/qca/Xiaomi/dipper"
      cp -L "$src" "$OUT/qca/Xiaomi/dipper/$f"
      log "$f <- $src"
    else
      log "ERROR bt_firmware 里没有 $f"
      bt_ok=1
    fi
  done
else
  log "ERROR 没有 bt_firmware 分区目录（第 4 个参数或 DIPPER_BT_FW_DIR）"
  bt_ok=1
fi
if (( bt_ok )); then
  log "      DT 已写 firmware-name = \"Xiaomi/dipper/crnv21.bin\", \"Xiaomi/dipper/crbtfw21.tlv\"，"
  log "      btqca 只认这两份，WCN3990 没有 fallback：缺任一份蓝牙完全不可用。"
  log "      用官方包的 bluetooth.img（bt_firmware 分区）作为第 4 个参数。"
  log "      assert-dipper-firmware.sh 会在 make-steamos-dipper.sh 里直接拒绝这种 kit。"
fi

(cd "$OUT" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum) >"$OUT/SHA256SUMS"
log "完成: $OUT"
log "下一步: DIPPER_FW_DIR=$OUT ./make-steamos-dipper.sh --install"
log "注意: 这些是小米签名固件，不要提交 git、不要上传。"
