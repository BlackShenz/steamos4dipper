#!/usr/bin/env bash
# Final kit assertions before flashing. Usage: assert-dipper-kit.sh <kit-dir>
set -uo pipefail
KIT="${1:-}"
fails=0
pass() { printf 'PASS  %s — %s\n' "$1" "$2"; }
fail() { printf 'FAIL  %s — %s\n' "$1" "$2"; fails=$((fails + 1)); }

for f in boot-debug.img boot.img userdata.img SHA256SUMS; do
  [[ -s "$KIT/$f" ]] && pass "存在 $f" "$(stat -c %s "$KIT/$f") 字节" || fail "存在 $f" "缺或空"
done
(cd "$KIT" 2>/dev/null && sha256sum -c --quiet SHA256SUMS >/dev/null 2>&1) \
  && pass "SHA256SUMS" "全部校验通过" || fail "SHA256SUMS" "校验失败"

if [[ -f "$KIT/DEVICE-FIRMWARE" ]]; then
  pass "固件来源" "DEVICE-FIRMWARE 存在"
else
  fail "固件来源" "缺 DEVICE-FIRMWARE；--install 会拒绝"
fi

echo
(( fails == 0 )) && echo "全部通过。" || echo "$fails 条断言失败"
exit $((fails > 0))
