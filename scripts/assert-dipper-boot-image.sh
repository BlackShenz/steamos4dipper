#!/usr/bin/env bash
# Device-layer boot image + flash-path assertions.
# Usage: assert-dipper-boot-image.sh <boot.img> <kit-dir> <dts-file>
set -uo pipefail
BOOT="${1:-}"
KIT="${2:-}"
DTS="${3:-}"
fails=0
pass() { printf 'PASS  %s — %s\n' "$1" "$2"; }
fail() { printf 'FAIL  %s — %s\n' "$1" "$2"; fails=$((fails + 1)); }

[[ -s "$BOOT" ]] && pass "boot 镜像存在" "$BOOT" || fail "boot 镜像存在" "$BOOT"
[[ -s "$DTS" ]] && pass "DTS 存在" "$DTS" || fail "DTS 存在" "$DTS"

if [[ -s "$BOOT" ]]; then
  python3 - "$BOOT" <<'PY'
import struct,sys,re
p=sys.argv[1]
b=open(p,'rb').read()
if len(b)<2048: sys.exit("boot 镜像太短")
if b[:8]!=b'ANDROID!': sys.exit("没有 ANDROID! magic")
page,=struct.unpack_from('<I',b,36)
kaddr,=struct.unpack_from('<I',b,12)
raddr,=struct.unpack_from('<I',b,20)
taddr,=struct.unpack_from('<I',b,32)
for name,ok,detail in [
  ('页大小',page==4096,f'{page}'),
  ('kernel 地址',kaddr==0x8000,f'{kaddr:#x}'),
  ('ramdisk 地址',raddr==0x1000000,f'{raddr:#x}'),
  ('tags 地址',taddr==0x100,f'{taddr:#x}'),
]:
    print(('PASS  ' if ok else 'FAIL  ')+name+' — '+detail)
    if not ok: raise SystemExit(1)
PY
  (( $? == 0 )) && pass "boot header" "全部满足" || fail "boot header" "存在失败项"
fi

soc_env="${PORT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/external-and-mods/kernel-sdm845/soc.env"
if [[ -f "$soc_env" ]]; then
  grep -q '^regulatory\.db$' "$soc_env" && grep -q '^regulatory\.db\.p7s$' "$soc_env" \
    && pass "regulatory.db 早期内嵌" "db + signature 在 BUILTIN_FW_EARLY" \
    || fail "regulatory.db 早期内嵌" "BUILTIN_FW_EARLY 缺 db 或签名"
else
  fail "soc.env 存在" "$soc_env"
fi

if [[ -s "$DTS" ]]; then
  grep -q 'model = "Xiaomi Mi 8"' "$DTS" && pass "DT model" "Xiaomi Mi 8" || fail "DT model" "不是 Xiaomi Mi 8"
  grep -q 'compatible = "xiaomi,dipper"' "$DTS" && pass "DT compatible" "xiaomi,dipper" || fail "DT compatible" "不是 xiaomi,dipper"
  grep -q 'qcom,board-id = <55 0>' "$DTS" && pass "board-id" "55 0" || fail "board-id" "未找到 55 0"
  grep -q '&wifi {' "$DTS" && grep -q 'status = "okay"' "$DTS" \
    && pass "Wi-Fi 节点" "&wifi 已启用" || fail "Wi-Fi 节点" "未找到 &wifi status=okay"
  grep -q 'compatible = "qcom,wcn3990-bt"' "$DTS" \
    && pass "BT 节点" "qcom,wcn3990-bt 存在" || fail "BT 节点" "缺 qcom,wcn3990-bt"
  grep -q 'vddch1-supply = <&vreg_l23a_3p3>' "$DTS" \
    && pass "BT vddch1 供电" "对齐 RockNIX Odin" || fail "BT vddch1 供电" "缺 vddch1-supply"
  # Both BT firmware halves are named in the DT and btqca has no fallback for
  # WCN3990: if either is missing, HCI setup fails and Bluetooth is dead.
  grep -q 'Xiaomi/dipper/crnv21.bin' "$DTS" && grep -q 'Xiaomi/dipper/crbtfw21.tlv' "$DTS" \
    && pass "BT 固件名" "NVM + rampatch 都指向 dipper 目录" \
    || fail "BT 固件名" "缺 Xiaomi/dipper/crnv21.bin 或 crbtfw21.tlv"
  grep -q 'serial1 = &uart6' "$DTS" \
    && pass "BT uart6 别名" "serial1 决定 /dev/ttyHS1" || fail "BT uart6 别名" "缺 serial1 = &uart6"
  grep -q 'qcom/sdm845/Xiaomi/dipper/modem.mbn' "$DTS" \
    && pass "modem 固件路径" "mss_pil 指向 dipper 签名固件" \
    || fail "modem 固件路径" "缺 modem.mbn 路径"
else
  fail "DT model" "没有 DTS"
  fail "DT compatible" "没有 DTS"
  fail "board-id" "没有 DTS"
fi

flash="${PORT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/flash-dipper.sh"
if [[ -f "$flash" ]]; then
  # Parse only real fastboot write commands (fb flash/erase or fastboot ...),
  # not comments. A grep for forbidden words would misfire on the safety
  # comments that say "no path writes bootloader/metadata/modem".
  written="$(grep -E '^[[:space:]]*(fb|fastboot)[[:space:]]+(flash|erase)[[:space:]]+' "$flash" \
    | awk '{print $3}' | sort -u | tr '\n' ' ')"
  allowed=" boot dtbo userdata "
  bad=""
  for part in $written; do
    [[ " $allowed " == *" $part "* ]] || bad="$bad $part"
  done
  [[ -z "$bad" ]] && pass "flash 分区白名单" "实际写入:${written:- 无}" \
    || fail "flash 分区白名单" "出现禁用分区:${bad}"
  for forbidden in super abl_a abl_b vbmeta bootloader metadata modem; do
    [[ " $written " != *" $forbidden "* ]] && pass "flash 禁写 $forbidden" "未写入" \
      || fail "flash 禁写 $forbidden" "被写入"
  done
  grep -q 'INSTALL-ONLY REGION BEGIN' "$flash" && pass "安装区隔离" "有 INSTALL-ONLY REGION" \
    || fail "安装区隔离" "缺 INSTALL-ONLY REGION"
else
  fail "flash 脚本存在" "$flash"
fi

echo
(( fails == 0 )) && echo "全部通过。" || echo "$fails 条断言失败"
exit $((fails > 0))
