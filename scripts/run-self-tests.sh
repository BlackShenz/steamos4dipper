#!/usr/bin/env bash
# Host-side self tests. No device, no root, no kernel build required.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "== bash syntax =="
# Only lint this project's own scripts. The vendored kernel tree under work/
# contains upstream selftests using shell extensions that bash -n rejects
# under our shell options; those are not ours to fix or validate here.
while IFS= read -r f; do
  bash -n "$f"
  echo "PASS  syntax ${f#"$ROOT/"}"
done < <(find "$ROOT" -type f -name '*.sh' \
  ! -path "$ROOT/work/*" ! -path "$ROOT/reference/*" | sort)

echo
echo "== python compile =="
python3 -m py_compile \
  "$ROOT/scripts/pil-squash.py" \
  "$ROOT/scripts/extract_rootfs.py" \
  "$ROOT/scripts/assert-dipper-overlay.py"
echo "PASS  python compile"

echo
echo "== overlay source =="
python3 "$ROOT/scripts/assert-dipper-overlay.py" "$ROOT"

echo
echo "== fake boot image =="
mkdir -p "$TMP/kernel/boot" "$TMP/kernel/dtbs" "$TMP/kit"
printf 'fake kernel image\n' >"$TMP/kernel/boot/Image"
printf 'fake dtb\n' >"$TMP/kernel/dtbs/sdm845-xiaomi-dipper.dtb"
KERNEL_OUT="$TMP/kernel" STEAMOS_WORK="$TMP/work" SOURCE_DATE_EPOCH=1763904000 \
  "$ROOT/make-steamos-dipper.sh" --kernel-only >/dev/null
"$ROOT/scripts/assert-dipper-boot-image.sh" \
  "$TMP/work/steamos-dipper/boot-debug.img" \
  "$TMP/work/steamos-dipper" \
  "$ROOT/external-and-mods/kernel-sdm845/dts/sdm845-xiaomi-dipper.dts"

echo
echo "== fake fastboot =="
"$ROOT/scripts/assert-dipper-flash.sh"

echo
echo "== overlay install into fake rootfs =="
R="$TMP/rootfs"
mkdir -p "$R/etc/systemd/user" "$R/usr/lib/systemd/system" "$R/var/lib/overlays/etc/upper" \
  "$R/usr/share/deckard"
printf '[Unit]\nDescription=stock\n' >"$R/etc/systemd/user/gamescope-session.service"
printf '[Unit]\nDescription=power\n' >"$R/etc/systemd/user/steamos-powerbuttond.service"
cat >"$R/usr/share/deckard/RUNSTEAM.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
STEAMROOT="$( cd -- "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
STEAM_RT_ARM64=steamrtarm64
STEAM_SDK_ARM64=linuxarm64
if [[ ! -d "${STEAMROOT}/${STEAM_SDK_ARM64}" ]]; then
  STEAM_SDK_ARM64=steamrtarm64
fi
rm -f "${STEAMROOT}/.crash" "${STEAMROOT}/steam.pid" 2>/dev/null || true
EOF
"$ROOT/scripts/apply-dipper-overlay.sh" "$R" >/dev/null
grep -q 'node.name        = "Xiaomi Mi 8 Speaker"' "$R/etc/pipewire/pipewire.conf.d/99-dipper-nodes.conf" \
  || { echo 'FAIL device.conf 未渲染 PipeWire 节点'; exit 1; }
grep -q 'hw:CARD=X8,DEV=0' "$R/etc/pipewire/pipewire.conf.d/99-dipper-nodes.conf" \
  || { echo 'FAIL device.conf 未渲染音频卡名'; exit 1; }
"$ROOT/scripts/apply-dipper-devr.sh" "$R" >/dev/null
[[ -x "$R/usr/lib/steamos-arm/dipper-firstboot" ]] || { echo 'FAIL firstboot 权限'; exit 1; }
[[ -L "$R/var/lib/overlays/etc/upper/systemd/user/steamvr.service" ]] || { echo 'FAIL mask upperdir'; exit 1; }
grep -q 'dipper: suppress client self-update' "$R/usr/share/deckard/RUNSTEAM.sh" \
  || { echo 'FAIL RUNSTEAM 未注入自更新抑制'; exit 1; }
grep -q 'BootStrapperInhibitAll=enable' "$R/usr/share/deckard/RUNSTEAM.sh" \
  || { echo 'FAIL RUNSTEAM 缺 steam.cfg 抑制项'; exit 1; }
grep -q 'ClientVersion=%s' "$R/usr/share/deckard/RUNSTEAM.sh" \
  || { echo 'FAIL RUNSTEAM 缺 steam.inf 版本桩'; exit 1; }
up="$R/var/lib/overlays/etc/upper"
grep -q 'pm8941_resin' "$up/inputplumber/devices.d/02-xiaomi-dipper.yaml" \
  && grep -q 'phys_path: pm8941_resin/input0' "$up/inputplumber/devices.d/02-xiaomi-dipper.yaml" \
  || { echo 'FAIL upperdir 音量下源设备未固化 pm8941_resin'; exit 1; }
coreConf="$up/systemd/coredump.conf.d/99-dipper-no-core.conf"
for line in 'Storage=none' 'ProcessSizeMax=0' 'ExternalSizeMax=0'; do
  grep -qx "$line" "$coreConf" || { echo "FAIL upperdir coredump 缺 $line"; exit 1; }
done
[[ -x "$up/NetworkManager/dispatcher.d/99-dipper-regulatory" ]] \
  || { echo 'FAIL upperdir 监管域 dispatcher 不可执行'; exit 1; }
grep -q '/usr/bin/iw reg set "$COUNTRY"' "$up/NetworkManager/dispatcher.d/99-dipper-regulatory" \
  || { echo 'FAIL upperdir 监管域 dispatcher 缺 iw reg set'; exit 1; }
echo "PASS  overlay install + executable bits + upperdir mask + RUNSTEAM 抑制自更新 + 版本桩 + 音量下/coredump + 监管域固化"

echo
echo "== non-A/B cleanup =="
mkdir -p "$R/etc/rauc" "$R/etc/mkinitcpio.conf.d" "$R/boot" \
  "$R/usr/lib/systemd/system/local-fs.target.wants" \
  "$R/usr/lib/initcpio/hooks" "$R/usr/lib/initcpio/install"
printf 'slot.rootfs.0\n' >"$R/etc/rauc/system.conf"
printf 'HOOKS+=( blockdev_ro partsets factory_reset etc_overlay deckard_fw )\n' \
  >"$R/etc/mkinitcpio.conf.d/steamos.conf"
printf '[Unit]\n' >"$R/usr/lib/systemd/system/rauc.service"
printf '#!/bin/sh\n' >"$R/boot/kernelsetup.sh"
printf 'partsets hook\n' >"$R/usr/lib/initcpio/hooks/partsets"
ln -sfn ../rauc.service "$R/usr/lib/systemd/system/local-fs.target.wants/rauc.service"
"$ROOT/scripts/remove-ab-rauc.sh" "$R" >/dev/null
for leftover in etc/rauc boot/kernelsetup.sh usr/lib/initcpio/hooks/partsets \
                usr/lib/systemd/system/rauc.service \
                usr/lib/systemd/system/local-fs.target.wants/rauc.service; do
  [[ ! -e "$R/$leftover" && ! -L "$R/$leftover" ]] || { echo "FAIL 残留 $leftover"; exit 1; }
done
if grep -qE '\bpartsets\b|factory_reset|etc_overlay' "$R/etc/mkinitcpio.conf.d/steamos.conf"; then
  echo 'FAIL mkinitcpio 仍有 partsets hook'
  exit 1
fi
[[ -L "$R/etc/systemd/system/rauc.service" ]] || { echo 'FAIL rauc mask'; exit 1; }
echo "PASS  non-A/B cleanup + rauc mask"

echo
echo "全部自测通过。"
