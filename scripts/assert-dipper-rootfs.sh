#!/usr/bin/env bash
# Assert the assembled rootfs tree contains the device layer and no games only
# after device layer. Usage: assert-dipper-rootfs.sh <rootfs-dir> <kernel-release>
set -uo pipefail
R="${1:-}"
KREL="${2:-}"
fails=0
pass() { printf 'PASS  %s — %s\n' "$1" "$2"; }
fail() { printf 'FAIL  %s — %s\n' "$1" "$2"; fails=$((fails + 1)); }

for f in \
  usr/lib/modules/$KREL \
  usr/lib/firmware/qcom/sdm845/Xiaomi/dipper/a630_zap.mbn \
  usr/lib/firmware/qcom/sdm845/Xiaomi/dipper/adsp.mbn \
  usr/lib/firmware/qcom/sdm845/Xiaomi/dipper/ipa_fws.mbn \
  usr/lib/firmware/qcom/sdm845/Xiaomi/dipper/venus.mbn \
  usr/lib/firmware/qcom/sdm845/Xiaomi/dipper/tas2557_uCDSP.bin \
  usr/share/alsa/ucm2/Xiaomi/dipper/HiFi.conf \
  usr/lib/steamos-arm/dipper-firstboot \
  var/lib/dipper-firstboot-pending \
  usr/lib/clock-epoch; do
  [[ -e "$R/$f" ]] && pass "存在 $f" "是" || fail "存在 $f" "缺 $R/$f"
done

if [[ -f "$R/opt/steamos-dipper/$KREL/config-$KREL" ]]; then
  grep -q 'CONFIG_ARM64_4K_PAGES=y' "$R/opt/steamos-dipper/$KREL/config-$KREL" \
    && pass "4K 页内核" "config 里有" || fail "4K 页内核" "config 里没有"
else
  fail "4K 页内核" "没有保存 kernel config"
fi

upper="$R/var/lib/overlays/etc/upper"
for f in inputplumber/devices.d/02-xiaomi-dipper.yaml \
         inputplumber/capability_maps.d/dipper_keys.yaml \
         systemd/user/gamescope-session.target.d/99-dipper-powerbuttond.conf \
         systemd/coredump.conf.d/99-dipper-no-core.conf \
         wireplumber/wireplumber.conf.d/99-dipper-alsa.conf \
         wireplumber/wireplumber.conf.d/77-dipper-access.conf \
         fstab; do
  [[ -e "$upper/$f" ]] && pass "upperdir $f" "是" || fail "upperdir $f" "缺"
done

reg_conf="$upper/steamos-arm/regulatory.conf"
reg_hook="$upper/NetworkManager/dispatcher.d/99-dipper-regulatory"
grep -q '^COUNTRY=[A-Z][A-Z]$' "$reg_conf" 2>/dev/null \
  && pass "upperdir 监管域配置" "有可编辑 COUNTRY" \
  || fail "upperdir 监管域配置" "缺 COUNTRY 或不是 alpha2"
[[ -x "$reg_hook" ]] && grep -q '/usr/bin/iw reg set "$COUNTRY"' "$reg_hook" 2>/dev/null \
  && pass "upperdir 监管域 dispatcher" "可执行且调用 iw reg set" \
  || fail "upperdir 监管域 dispatcher" "不可执行或缺 iw reg set"
[[ -x "$R/usr/bin/iw" ]] && pass "监管域 iw 可用" "/usr/bin/iw 可执行" \
  || fail "监管域 iw 可用" "缺 /usr/bin/iw 或不可执行"
[[ ! -e "$R/usr/lib/systemd/system/dipper-regulatory-reload.service" ]] \
  && pass "无独立监管域服务" "未安装" \
  || fail "无独立监管域服务" "镜像里仍有 dipper-regulatory-reload.service"

# 音频：三个设备各一个显式节点（ACP 会把它们合并到一个 device 下）。节点在
# PipeWire 启动时就开 PCM，所以 alsaucm 与它的 Requires drop-in 必须在位。
# 两个 wireplumber 配置已在上面 upperdir 那一轮断言过（且那里要求必须在 upper，
# 更严格），这里只补 nodes 与 require-ucm 两个，避免同一文件打两行 PASS。
for f in pipewire/pipewire.conf.d/99-dipper-nodes.conf \
         systemd/user/pipewire.service.d/10-dipper-require-ucm.conf; do
  [[ -e "$R/etc/$f" ]] || [[ -e "$upper/$f" ]] \
    && pass "音频配置 $f" "在位" || fail "音频配置 $f" "缺"
done
_n="$R/etc/pipewire/pipewire.conf.d/99-dipper-nodes.conf"
[[ -e "$_n" ]] && [[ $(grep -c 'factory = adapter' "$_n") == 3 ]] \
  && pass "三个设备节点" "扬声器/听筒/麦克风" || fail "三个设备节点" "不是 3 个"
for p in 'hw:CARD=X8,DEV=0' 'hw:CARD=X8,DEV=1' 'hw:CARD=X8,DEV=2'; do
  grep -q "$p" "$_n" 2>/dev/null && pass "节点 $p" "在位" || fail "节点 $p" "缺"
done
grep -q 'device.disabled = true' "$R/etc/wireplumber/wireplumber.conf.d/99-dipper-alsa.conf" 2>/dev/null \
  && pass "ACP 不建节点" "卡监控已禁用" || fail "ACP 不建节点" "ACP 仍启用"
[[ -e "$R/usr/lib/systemd/user/dipper-alsa-ucm.service" ]] \
  && pass "UCM 路由服务" "在位" || fail "UCM 路由服务" "缺 dipper-alsa-ucm.service"

# 本次修复固化：音量下源设备名和 coredump 禁用必须真的进 final image，
# 否则重建镜像后又会回到 pm8998_resin 和 5 分钟 coredump 黑屏。
if grep -q 'pm8941_resin' "$upper/inputplumber/devices.d/02-xiaomi-dipper.yaml" 2>/dev/null \
   && grep -q 'phys_path: pm8941_resin/input0' "$upper/inputplumber/devices.d/02-xiaomi-dipper.yaml" 2>/dev/null; then
  pass "音量下源设备已固化" "pm8941_resin + phys_path 在 upperdir"
else
  fail "音量下源设备已固化" "upperdir 里不是 pm8941_resin/input0"
fi
coreConf="$upper/systemd/coredump.conf.d/99-dipper-no-core.conf"
if grep -q '^Storage=none$' "$coreConf" 2>/dev/null \
   && grep -q '^ProcessSizeMax=0$' "$coreConf" 2>/dev/null \
   && grep -q '^ExternalSizeMax=0$' "$coreConf" 2>/dev/null; then
  pass "coredump 禁用已固化" "Storage=none + Process/ExternalSizeMax=0"
else
  fail "coredump 禁用已固化" "upperdir 内容缺失或不正确"
fi

vr_files=(
  usr/lib/steamos/gamescope-session
  usr/lib/steamos/gamescope-onready
  usr/lib/steamos/panel-modes
  usr/bin/start-gamescope-session
  usr/lib/systemd/user/gamescope-session.service.d/99-handheld.conf
  usr/lib/systemd/user/gamescope-session.target.d/99-handheld.conf
  usr/lib/systemd/user/steam.service.d/99-handheld.conf
  usr/lib/systemd/user/steam.service.d/60-gamescope-env.conf
  usr/lib/steamos/handheld-bin/steamvr
)
for f in "${vr_files[@]}"; do
  [[ -e "$R/$f" ]] && pass "去 VR 文件 $f" "是" || fail "去 VR 文件 $f" "缺"
done
[[ -x "$R/usr/lib/steamos/handheld-bin/steamvr" ]] \
  && pass "steamvr stub 可执行" "是" || fail "steamvr stub 可执行" "否"

vr_masks=(
  steamvr.service steamvr-logs.service steamvr-proxmicmute.service
  steamvr-v4l2cam.service steamvr-nested-desktop.service
  plasma-xdg-desktop-portal-kde.service xdg-user-dirs-update.service
)
for u in "${vr_masks[@]}"; do
  for base in "$R/etc/systemd/user" "$upper/systemd/user"; do
    p="$base/$u"
    if [[ -L "$p" && "$(readlink "$p")" == /dev/null ]]; then
      pass "mask $u" "${p#"$R/"}"
    else
      fail "mask $u" "${p#"$R/"}"
    fi
  done
done

runsteam="$R/usr/share/deckard/RUNSTEAM.sh"
if [[ -f "$runsteam" ]] \
   && ! grep -qE '^[[:space:]]*-(deckard|vrgamepadui)[[:space:]]*$' "$runsteam"; then
  pass "RUNSTEAM 去 Frame flags" "是"
else
  fail "RUNSTEAM 去 Frame flags" "仍含 -deckard/-vrgamepadui 或缺文件"
fi
if grep -q "dipper: suppress client self-update" "$runsteam" 2>/dev/null \
   && grep -q "BootStrapperInhibitAll=enable" "$runsteam" 2>/dev/null \
   && grep -q "ClientVersion=%s" "$runsteam" 2>/dev/null; then
  pass "RUNSTEAM 禁止自更新" "是"
else
  fail "RUNSTEAM 禁止自更新" "缺"
fi
steam_home="$R/home/steamos/.local/share/Steam"
if [[ -d "$steam_home" ]]; then
  if grep -q '^BootStrapperInhibitAll=enable$' "$steam_home/steam.cfg" 2>/dev/null \
     && grep -q '^ClientVersion=[1-9][0-9]*$' "$steam_home/steam.inf" 2>/dev/null \
     && grep -q '^BootStrapperInhibitAll=enable$' "$steam_home/steamrtarm64/steam.cfg" 2>/dev/null \
     && grep -q '^ClientVersion=[1-9][0-9]*$' "$steam_home/steamrtarm64/steam.inf" 2>/dev/null; then
    pass "Steam 更新抑制/版本桩" "已预置"
  else
    fail "Steam 更新抑制/版本桩" "缺或版本为 0"
  fi
else
  pass "Steam 更新抑制/版本桩" "镜像无客户端，运行时由 RUNSTEAM 写入"
fi

# 黑屏复现：steamui/controller_base/graphics 被写成 0 字节，但 is_complete()
# 只看 steamrtarm64/steamui.so，坏树会被当成完整客户端打进镜像。这里必须
# 校验真正会被 Big Picture 读取的资源，缺一个就直接让构建失败。
if [[ -x "$steam_home/steamrtarm64/steam" ]]; then
  ui_ok=1
  [[ -s "$steam_home/steamui/index.html" ]] || ui_ok=0
  if find "$steam_home/steamui" -type f -empty -print -quit 2>/dev/null | grep -q .; then
    ui_ok=0
  fi
  [[ -s "$steam_home/controller_base/basicui_neptune.vdf" ]] || ui_ok=0
  [[ -s "$steam_home/graphics/icon_up_default.tga" ]] || ui_ok=0
  libcef_size="$(stat -c %s "$steam_home/steamrtarm64/libcef.so" 2>/dev/null || echo 0)"
  [[ "$libcef_size" =~ ^[0-9]+$ ]] && (( libcef_size >= 200000000 )) || ui_ok=0
  if (( ui_ok == 1 )); then
    pass "Steam UI 资源完整" "steamui/index.html + controller_base + graphics + libcef"
  else
    fail "Steam UI 资源完整" "存在 0 字节 UI 资源或 libcef.so 被截断"
  fi
else
  pass "Steam UI 资源完整" "镜像无 Steam 客户端，运行时由首启/热修补齐"
fi
[[ -f "$R/etc/wireplumber/wireplumber.conf.d/99-dipper-no-vr-spatial-settings.conf" ]] \
  && pass " spatial settings 关闭" "是" || fail " spatial settings 关闭" "缺"

ab_paths=(
  etc/rauc
  usr/bin/rauc
  usr/lib/rauc
  usr/lib/rauc-service.sh
  usr/share/dbus-1/system-services/de.pengutronix.rauc.service
  usr/share/dbus-1/system.d/de.pengutronix.rauc.conf
  boot/kernelsetup.sh
  usr/bin/steamos-partsets
  usr/lib/initcpio/hooks/partsets
  usr/lib/initcpio/install/partsets
  usr/lib/initcpio/hooks/factory_reset
  usr/lib/initcpio/install/factory_reset
  usr/lib/initcpio/hooks/etc_overlay
  usr/lib/initcpio/install/etc_overlay
)
# 与更新/槽位相关的 systemd unit 单独列一份：ab_paths 用来确认原始文件已从
# /usr/lib 删除，下面还要用同一份清单核对 mask 链接和残留的 .wants 链接。
# 名称只写一次，避免三处各维护一遍。
non_ab_units=(rauc.service atomupd.service holo-post-update-shutdown.service
              steamos-post-update.service efi.mount esp.mount home.mount)
for u in "${non_ab_units[@]}"; do ab_paths+=("usr/lib/systemd/system/$u"); done
for f in "${ab_paths[@]}"; do
  if [[ -e "$R/$f" || -L "$R/$f" ]]; then
    if [[ -L "$R/$f" && "$(readlink "$R/$f")" == /dev/null ]]; then
      pass "非 A/B $f" "masked"
    else
      fail "非 A/B $f" "仍存在"
    fi
  else
    pass "非 A/B $f" "已移除"
  fi
done

# Valve 的两个 Deckard 专用 MAC 服务必须在镜像里就被 mask：dipper 没有
# Deckard EEPROM，蓝牙那个还会把 hci0 置为 power off 后不再打开。
for u in set-bluetooth-mac-address.service set-wifi-mac-address.service; do
  ok=0
  for p in "$R/etc/systemd/system/$u" "$upper/systemd/system/$u"; do
    [[ -L "$p" && "$(readlink "$p")" == /dev/null ]] && ok=1
  done
  ((ok)) && pass "mask $u" "指向 /dev/null" || fail "mask $u" "未 mask"
done

for f in etc/fstab etc/mkinitcpio.conf.d/steamos.conf; do
  if [[ -f "$R/$f" ]] && grep -qE 'by-partsets|\bpartsets\b|factory_reset|etc_overlay' "$R/$f"; then
    fail "非 A/B $f" "仍有槽位/partsets 引用"
  else
    pass "非 A/B $f" "无槽位/partsets 引用"
  fi
done

for u in "${non_ab_units[@]}"; do
  for base in "$R/etc/systemd/system" "$upper/systemd/system"; do
    p="$base/$u"
    if [[ -L "$p" && "$(readlink "$p")" == /dev/null ]]; then
      pass "mask $u" "${p#"$R/"}"
    else
      fail "mask $u" "${p#"$R/"}"
    fi
  done
done

bad_wants=0
while IFS= read -r -d '' link; do
  target="$(readlink "$link" || true)"
  for u in "${non_ab_units[@]}"; do
    if [[ "$target" == *"$u" ]]; then
      fail "非 A/B wants" "$link -> $target"
      bad_wants=$((bad_wants + 1))
      break
    fi
  done
done < <(find "$R/etc/systemd/system" "$R/usr/lib/systemd/system" "$upper/systemd/system" \
  -path '*.wants/*' -type l -print0 2>/dev/null || true)
(( bad_wants == 0 )) && pass "非 A/B wants" "无启用链接"

# Bring-up SSH is opt-in (DIPPER_SSH_ROOT_PASSWORD). Whenever it was not
# requested, the image must ship with locked root and no sshd drop-in: a
# debug password baked into a kit is a security hole, and it is easy to set
# by accident on the build command line. The caller passes "ssh" as the third
# argument when it did configure SSH on purpose.
if [[ "${3:-}" != ssh ]]; then
  if [[ -e "$R/etc/ssh/sshd_config.d/99-dipper-debug.conf" ]]; then
    fail "SSH 未默认启用" "存在 99-dipper-debug.conf（需 opt-in）"
  else
    pass "SSH 未默认启用" "无调试 drop-in"
  fi
  if grep -q "^root:\*:" "$R/etc/shadow" 2>/dev/null; then
    pass "root 保持锁定" "shadow 为 root:*:"
  else
    fail "root 保持锁定" "root 密码已被设置"
  fi
fi

echo
(( fails == 0 )) && echo "全部通过。" || echo "$fails 条断言失败"
exit $((fails > 0))
