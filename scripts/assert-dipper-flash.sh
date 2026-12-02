#!/usr/bin/env bash
# Fake-fastboot test for flash-dipper.sh. Never touches a real device.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/work/steamos-dipper" "$TMP/kernel/boot" "$TMP/kernel/dtbs"
KIT="$TMP/work/steamos-dipper"
printf 'fake kernel image\n' >"$TMP/kernel/boot/Image"
printf 'fake dtb\n' >"$TMP/kernel/dtbs/sdm845-xiaomi-dipper.dtb"
SOURCE_DATE_EPOCH=1763904000 \
"${ROOT}/external-and-mods/kernel-common/mkbootimg-v0.py" \
  --kernel "$TMP/kernel/boot/Image" \
  --cmdline 'panic=120 steamos.usbshell=1 steamos.root=PARTLABEL=userdata steamos.bootlabel=steamos-arm-no-boot-partition initcall_blacklist=simpledrm_platform_driver_init' \
  --pagesize 4096 --kernel-addr 0x8000 --ramdisk-addr 0x1000000 \
  --tags-addr 0x100 --second-addr 0xf00000 \
  --out "$KIT/boot-debug.img" >/dev/null
cp "$KIT/boot-debug.img" "$KIT/boot.img"
printf 'fake userdata\n' >"$KIT/userdata.img"
(cd "$KIT" && sha256sum ./*.img >SHA256SUMS)
printf 'device-signed firmware marker\n' >"$KIT/DEVICE-FIRMWARE"

cat >"$TMP/bin/fastboot" <<'FB'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_FASTBOOT_LOG"
case "$1" in
  getvar)
    case "$2" in
      product) echo 'product: dipper' ;;
      unlocked) echo 'unlocked: yes' ;;
      # dipper is non-A/B: Xiaomi ABL reports no current-slot variable.
      current-slot) echo 'current-slot: N/A' ;;
      *) echo "$2: unknown" ;;
    esac ;;
esac
exit 0
FB
chmod +x "$TMP/bin/fastboot"

fails=0
pass() { printf 'PASS  %s — %s\n' "$1" "$2"; }
fail() { printf 'FAIL  %s — %s\n' "$1" "$2"; fails=$((fails + 1)); }

run_test() {
  : >"$TMP/log"
  FASTBOOT="$TMP/bin/fastboot" FAKE_FASTBOOT_LOG="$TMP/log" \
  STEAMOS_WORK="$TMP/work" WORK="$TMP/work" KERNEL_OUT="$TMP/work/fake-kernel" \
  DIPPER_FW_GENERIC_OK=1 DIPPER_ASSUME_YES=1 \
  bash "$ROOT/flash-dipper.sh" "$@" >"$TMP/out" 2>"$TMP/err"
}

if run_test --boot; then
  if grep -qE '^(flash|erase|--set-active) ' "$TMP/log"; then
    fail "--boot 零写入" "产生了写命令: $(tr '\n' ' ' <"$TMP/log")"
  else
    pass "--boot 零写入" "只有 getvar 和临时 boot"
  fi
else
  fail "--boot 零写入" "脚本失败: $(tr '\n' ' ' <"$TMP/err")"
fi

if FASTBOOT="$TMP/bin/fastboot" FAKE_FASTBOOT_LOG="$TMP/log" \
   STEAMOS_WORK="$TMP/work" WORK="$TMP/work" KERNEL_OUT="$TMP/work/fake-kernel" \
   DIPPER_FW_GENERIC_OK=1 DIPPER_ASSUME_YES=1 \
   bash "$ROOT/flash-dipper.sh" --test >"$TMP/out" 2>"$TMP/err"; then
  : >"$TMP/log"
  FASTBOOT="$TMP/bin/fastboot" FAKE_FASTBOOT_LOG="$TMP/log" \
  STEAMOS_WORK="$TMP/work" WORK="$TMP/work" KERNEL_OUT="$TMP/work/fake-kernel" \
  DIPPER_FW_GENERIC_OK=1 DIPPER_ASSUME_YES=1 \
  bash "$ROOT/flash-dipper.sh" --test >/dev/null 2>&1 || true
  log="$(cat "$TMP/log")"
  grep -q '^erase dtbo$' <<<"$log" && pass "--test 擦 dtbo" "有" || fail "--test 擦 dtbo" "$log"
  grep -q '^flash boot ' <<<"$log" && pass "--test 刷 boot" "有" || fail "--test 刷 boot" "$log"
  if grep -qE 'userdata|set-active|boot_[ab]|dtbo_[ab]' <<<"$log"; then
    fail "--test 不碰 userdata 和 A/B 槽" "$log"
  else
    pass "--test 不碰 userdata 和 A/B 槽" "无非 A/B 或数据命令"
  fi
else
  fail "--test 基本执行" "$(tr '\n' ' ' <"$TMP/err")"
fi

# The static installer path is asserted without running it against a fake
# device; the real --install path requires the second interactive ERASE.
if grep -q 'INSTALL-ONLY REGION BEGIN' "$ROOT/flash-dipper.sh" \
   && grep -q 'INSTALL-ONLY REGION END' "$ROOT/flash-dipper.sh"; then
  pass "安装区隔离标记" "存在 begin/end"
else
  fail "安装区隔离标记" "不存在"
fi
for token in 'super' 'abl_a' 'abl_b' 'vbmeta'; do
  if grep -q "$token" "$ROOT/flash-dipper.sh"; then
    fail "禁止写入 $token" "脚本出现 $token"
  else
    pass "禁止写入 $token" "脚本未出现"
  fi
done

echo
(( fails == 0 )) && echo "全部通过。" || echo "$fails 条断言失败"
exit $((fails > 0))
