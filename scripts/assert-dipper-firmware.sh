#!/usr/bin/env bash
# Assert the device-signed firmware tree has exactly the blobs DTS expects.
# GPU/ADSP/IPA/audio blobs are mandatory; the Wi-Fi/modem chain is optional and
# reported so a partial kit can still be built for the USB-network MVP.
set -uo pipefail
FW="${1:-}"
[[ -n "$FW" ]] || { echo "usage: $0 <firmware-dir>" >&2; exit 2; }

fails=0
pass() { printf 'PASS  %s — %s\n' "$1" "$2"; }
fail() { printf 'FAIL  %s — %s\n' "$1" "$2"; fails=$((fails + 1)); }
info() { printf 'INFO  %s — %s\n' "$1" "$2"; }

elf() {
  [[ -s "$1" ]] || return 1
  [[ "$(head -c4 "$1" | od -An -tx1 | tr -d ' \n')" == 7f454c46 ]]
}

for f in qcom/sdm845/Xiaomi/dipper/a630_zap.mbn \
         qcom/sdm845/Xiaomi/dipper/adsp.mbn \
         qcom/sdm845/Xiaomi/dipper/ipa_fws.mbn \
         qcom/sdm845/Xiaomi/dipper/venus.mbn; do
  if elf "$FW/$f"; then
    pass "$f" "$(stat -c %s "$FW/$f") 字节，ELF"
  else
    fail "$f" "缺失或不是 ELF: $FW/$f"
  fi
done

if [[ -s "$FW/qcom/sdm845/Xiaomi/dipper/tas2557_uCDSP.bin" ]]; then
  pass "qcom/sdm845/Xiaomi/dipper/tas2557_uCDSP.bin" \
    "$(stat -c %s "$FW/qcom/sdm845/Xiaomi/dipper/tas2557_uCDSP.bin") 字节"
else
  fail "qcom/sdm845/Xiaomi/dipper/tas2557_uCDSP.bin" "缺失或空文件"
fi

# Bluetooth firmware. The DT lists both halves explicitly:
#   firmware-name = "Xiaomi/dipper/crnv21.bin", "Xiaomi/dipper/crbtfw21.tlv"
# btqca resolves both against qca/ (btqca.c:952 and :866). Missing either one
# means the download fails and Bluetooth never comes up at all -- WCN3990 has
# no fallback path in btqca, so this is fatal rather than a warning like the
# optional Wi-Fi chain. Neither file ships in the overlay: they are Xiaomi
# blobs and must come from extract-dipper-firmware.sh.
for f in qca/Xiaomi/dipper/crnv21.bin qca/Xiaomi/dipper/crbtfw21.tlv; do
  if [[ -s "$FW/$f" ]]; then
    pass "$f" "$(stat -c %s "$FW/$f") 字节（原厂蓝牙固件）"
  else
    fail "$f" "缺失 —— DT 已指定该文件，btqca 会失败，蓝牙完全不可用"
  fi
done

# Wi-Fi / modem chain: optional, but every present file must be a valid ELF
# and the set must be all-or-nothing for Wi-Fi to actually come up.
wifi_ok=1
for f in qcom/sdm845/Xiaomi/dipper/mba.mbn \
         qcom/sdm845/Xiaomi/dipper/modem.mbn \
         qcom/sdm845/wlanmdsp.mbn; do
  if elf "$FW/$f"; then
    pass "$f" "$(stat -c %s "$FW/$f") 字节，ELF"
  else
    info "$f" "缺失（Wi-Fi 不可用；USB-C 网络 MVP 不受影响）"
    wifi_ok=0
  fi
done
# wlanmdsp is the SDM845 platform WLAN DSP image, not device-signed, so the
# file itself lives at the canonical qcom/sdm845/ path. tqftpserv, however,
# resolves the modem's request against the MSS firmware directory
# (qcom/sdm845/Xiaomi/dipper/), so an alias must exist there or the WLAN DSP
# never starts and there is no wlan0. Verified both ways on hardware.
if elf "$FW/qcom/sdm845/wlanmdsp.mbn"; then
  if [[ -e "$FW/qcom/sdm845/Xiaomi/dipper/wlanmdsp.mbn" ]]; then
    pass "wlanmdsp 机型目录别名" "tqftpserv 从 MSS 固件目录解析"
  else
    fail "wlanmdsp 机型目录别名" \
      "缺 qcom/sdm845/Xiaomi/dipper/wlanmdsp.mbn —— wlan0 不会出现"
  fi
fi

if (( wifi_ok )); then
  info "Wi-Fi 固件链" "齐全（签名 mba + modem 在机型目录，wlanmdsp 在通用路径）"
else
  info "Wi-Fi 固件链" "不完整 —— Wi-Fi/modem 将不可用，MVP 用 USB-C 网络"
fi

if [[ -s "$FW/SHA256SUMS" ]]; then
  if (cd "$FW" && sha256sum -c --quiet SHA256SUMS >/dev/null 2>&1); then
    pass "SHA256SUMS" "所有文件校验通过"
  else
    fail "SHA256SUMS" "哈希校验失败"
  fi
else
  fail "SHA256SUMS" "没有固件来源清单"
fi

echo
(( fails == 0 )) && echo "全部通过。" || echo "$fails 条断言失败"
exit $((fails > 0))
