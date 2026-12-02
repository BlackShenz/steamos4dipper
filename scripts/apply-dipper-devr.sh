#!/usr/bin/env bash
# Minimal de-VR layer for the Valve Frame rootfs installed on dipper.
# This is system assembly, not an optimization: without it Frame starts
# gamescope with the OpenVR backend and exits when SteamVR is absent.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOVL="${ROOT}/steamos-overlay"
R="${1:-}"
log() { echo "apply-dipper-devr: $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

[[ -n "$R" && -d "$R" ]] || die "用法: $0 <rootfs-dir>"
[[ -d "$SOVL" ]] || die "找不到 $SOVL"

PROFILE="$R/etc/steamos-arm/device.conf"
[[ -r "$PROFILE" ]] || die "缺 $PROFILE"
# shellcheck disable=SC1090
source "$PROFILE"
STEAM_CLIENT_VERSION="${STEAM_CLIENT_VERSION:?device.conf 缺 STEAM_CLIENT_VERSION}"

STOCK="$R/var/lib/steamos-arm-stock"
backup() {
  local src="$1" new="$2" dst="$STOCK/${1#"$R/"}"
  [[ -f "$src" ]] || return 0
  [[ -e "$dst" ]] && return 0
  cmp -s "$src" "$new" && return 0
  install -D -m0644 "$src" "$dst"
}

files=(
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
for f in "${files[@]}"; do [[ -f "$SOVL/$f" ]] || die "缺 $SOVL/$f"; done
for f in "${files[@]}"; do
  backup "$R/$f" "$SOVL/$f"
  install -D -m "$(stat -c %a "$SOVL/$f")" "$SOVL/$f" "$R/$f"
done
log "装入 ${#files[@]} 个去 VR 文件"

# Frame-only Steam flags put the client into the Deckard beta stack and make
# it wait for SteamVR/OpenVR. Keep Big Picture / Steam Deck UI flags only.
runsteam="$R/usr/share/deckard/RUNSTEAM.sh"
if [[ -f "$runsteam" ]]; then
  sed -i -E '/^[[:space:]]*-deckard[[:space:]]*$/d;
             /^[[:space:]]*-vrgamepadui[[:space:]]*$/d' "$runsteam"

  python3 - "$runsteam" "$STEAM_CLIENT_VERSION" <<'PY'
import sys

path = sys.argv[1]
version = sys.argv[2]
with open(path, "r") as f:
    text = f.read()
if "# dipper: suppress client self-update" in text:
    raise SystemExit(0)

lines = text.splitlines()
anchor = None
for i, line in enumerate(lines):
    if 'rm -f "${STEAMROOT}/.crash"' in line:
        anchor = i + 1
        break
if anchor is None:
    for i, line in enumerate(lines):
        if "STEAM_SDK_ARM64=" in line:
            for j in range(i + 1, min(i + 8, len(lines))):
                if lines[j].strip() == "fi":
                    anchor = j + 1
                    break
            break
if anchor is None:
    raise SystemExit("RUNSTEAM.sh anchor not found")

block = r'''
# dipper: suppress client self-update. The Frame rootfs ships an ARM Steam
# client; ClientVersion 0 + bootstrap self-update leaves Gamepad UI on the
# update spinner and never reaches Steam Big Picture.
if [[ -e "${STEAMROOT}/.allow-client-updates" || "${STEAM_ALLOW_CLIENT_UPDATES:-0}" == "1" ]]; then
  rm -f "${STEAMROOT}/steam.cfg" "${STEAMROOT}/${STEAM_RT_ARM64}/steam.cfg" 2>/dev/null || true
else
  printf '%s\n' \
    'BootStrapperInhibitAll=enable' \
    'BootStrapperForceSelfUpdate=disable' \
    'BootStrapperInhibitClientChecksum=enable' \
    'BootStrapperInhibitBootstrapperChecksum=enable' \
    'BootStrapperInhibitUpdateOnLaunch=enable' \
    >"${STEAMROOT}/steam.cfg" 2>/dev/null || true
  cp -f "${STEAMROOT}/steam.cfg" "${STEAMROOT}/${STEAM_RT_ARM64}/steam.cfg" 2>/dev/null || true
fi
if [[ ! -s "${STEAMROOT}/steam.inf" ]]; then
  ver=@STEAM_CLIENT_VERSION@
  [[ -r "${STEAMROOT}/.odin-handheld-client" ]] \
    && ver="$(awk 'NR==2 && /^[0-9]+$/{print; exit}' "${STEAMROOT}/.odin-handheld-client")"
  printf 'ClientVersion=%s\n' "${ver:-@STEAM_CLIENT_VERSION@}" >"${STEAMROOT}/steam.inf"
  cp -f "${STEAMROOT}/steam.inf" "${STEAMROOT}/${STEAM_RT_ARM64}/steam.inf" 2>/dev/null || true
fi
htmlcache="${STEAMROOT}/config/htmlcache"
rm -f "${htmlcache}/SingletonLock" "${htmlcache}/SingletonCookie" \
      "${htmlcache}/SingletonSocket" 2>/dev/null || true
'''.replace("@STEAM_CLIENT_VERSION@", version).strip().splitlines()
lines[anchor:anchor] = block
with open(path, "w") as f:
    f.write("\n".join(lines) + "\n")
PY
fi

# No build-time pre-seeding of the Steam home: the assembled rootfs has no
# /home/steamos/.local/share/Steam at all (Steam creates it on first launch),
# so a block writing steam.cfg/steam.inf there never ran. The injected
# RUNSTEAM.sh block above is the only writer, and it runs before every launch.

mask_user=(
  steamvr.service steamvr-logs.service steamvr-proxmicmute.service
  steamvr-v4l2cam.service steamvr-nested-desktop.service
  plasma-xdg-desktop-portal-kde.service xdg-user-dirs-update.service
)
mask_sys=(
  steamvr-program-ble.service steamvr-v4l2loopback.service
  steamvr-set-kernel-thread-priorities.service
  deckard-audio-setup.service deckard-fan-control.service
  deckard-fpga.service deckard-led-control.service
  deckard-typec-logger.service deckard-charger.service
  deckard-power-monitor.service deckard-fpga-resume.service
  deckard-boot-images.service set-wifi-mac-address.service
  # set-bluetooth-mac-address.service must be masked, not just disabled.
  #
  # It reads the address from the Deckard EEPROM, which dipper does not have --
  # eeprom_console prints "Failed to find core_eeprom in sysfs" -- so BT_ADDR
  # ends up empty. The script then does `hciconfig hci0 down` +
  # `btmgmt -i hci0 power off`, tries `btmgmt public-addr` 20 times (each fails
  # with 0x0d Invalid Parameters), prints "Error: Unable to set bluetooth MAC"
  # and returns from the function.
  #
  # `rfkill unblock bluetooth` and `btmgmt power on` come *after* that return,
  # so they never run: the script leaves the adapter powered OFF for the rest
  # of the session. Nothing turns it back on until something else calls
  # `rfkill unblock bluetooth` (Steam does when its Bluetooth settings are
  # opened), which is why Bluetooth looked like "no devices found" until the
  # settings page was visited and the controller re-initialised behind a
  # discovery request.
  #
  # The power cycle is also the suspected cause of the 5 GHz regression seen
  # after an earlier Bluetooth fix: qca_power_off() disables vddxo, vddrf and
  # vddch0, and dipper wires WiFi and BT to the same rails (vreg_l7a_1p8,
  # vreg_l17a_1p3, vreg_l25a_3p3, vreg_l23a_3p3). Refcounting keeps the rail up
  # while WiFi holds a reference, but the WCN3990 still gets a 2400-baud UART
  # power pulse and a BT core reset on every `btmgmt power off`.
  #
  # Nothing is lost by masking it: the BT address is derived from the SoC serial
  # in the driver (patch 0036).
  set-bluetooth-mac-address.service
  steamos-boot.service efi.mount esp.mount home.mount
  systemd-repart.service adbd.service adbd-post.service
)
upper="$R/var/lib/overlays/etc/upper"
mask_one() {
  local scope="$1" u="$2"
  install -d "$R/etc/systemd/$scope" "$upper/systemd/$scope"
  ln -sfn /dev/null "$R/etc/systemd/$scope/$u"
  ln -sfn /dev/null "$upper/systemd/$scope/$u"
}
for u in "${mask_user[@]}"; do mask_one user "$u"; done
for u in "${mask_sys[@]}"; do mask_one system "$u"; done
log "mask ${#mask_user[@]} 个用户态 + ${#mask_sys[@]} 个系统态 unit"

# USB gadget/NCM and iwd are intentionally NOT masked: USB-C NCM is the
# no-Wi-Fi lifeline; iwd may be the only working network stack on Frame rootfs.
log "完成"
