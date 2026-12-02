#!/usr/bin/env bash
# Remove SteamOS A/B, RAUC and by-partsets leftovers from a dipper rootfs.
# dipper has a single userdata partition, no A/B slots and no partsets.
set -euo pipefail

R="${1:-}"
[[ -n "$R" && -d "$R" ]] || {
  echo "remove-ab-rauc: usage: $0 <rootfs-dir>" >&2
  exit 1
}
upper="$R/var/lib/overlays/etc/upper"

log() { echo "remove-ab-rauc: $*" >&2; }

remove_path() {
  local p="$1" low u
  low="$R/$p"
  if [[ -L "$low" && "$(readlink "$low")" == /dev/null ]]; then
    :
  elif [[ -e "$low" || -L "$low" ]]; then
    rm -rf -- "$low"
  fi
  case "$p" in
    etc/*)
      u="$upper/${p#etc/}"
      if [[ -L "$u" && "$(readlink "$u")" == /dev/null ]]; then
        :
      elif [[ -e "$u" || -L "$u" ]]; then
        rm -rf -- "$u"
      fi
      ;;
  esac
}

remove_wants() {
  local unit="$1" dir link target
  for dir in "$R/etc/systemd/system" "$R/usr/lib/systemd/system" "$upper/systemd/system"; do
    [[ -d "$dir" ]] || continue
    while IFS= read -r -d '' link; do
      target="$(readlink "$link" || true)"
      case "$target" in
        "$unit"|"../$unit"|*/"$unit") rm -f -- "$link" ;;
      esac
    done < <(find "$dir" -path '*.wants/*' -type l -print0 2>/dev/null || true)
  done
}

mask_unit() {
  local unit="$1"
  mkdir -p "$R/etc/systemd/system" "$upper/systemd/system"
  ln -sfn /dev/null "$R/etc/systemd/system/$unit"
  ln -sfn /dev/null "$upper/systemd/system/$unit"
}

log "删除 RAUC、槽位与 partsets 文件"
for p in \
  etc/rauc \
  etc/atomic-update.conf.d/example-additional-keep-list.conf \
  usr/bin/rauc \
  usr/lib/rauc \
  usr/lib/rauc-service.sh \
  usr/lib/systemd/system/rauc.service \
  usr/lib/systemd/system/rauc.service.d \
  usr/lib/systemd/catalog/rauc.catalog \
  usr/lib/tmpfiles.d/rauc.conf \
  usr/share/dbus-1/system-services/de.pengutronix.rauc.service \
  usr/share/dbus-1/system.d/de.pengutronix.rauc.conf \
  usr/share/dbus-1/interfaces/de.pengutronix.rauc.Installer.xml \
  usr/share/doc/rauc \
  usr/share/man/man1/rauc.1.gz \
  usr/share/bash-completion/completions/steamos-partsets \
  usr/lib/holo/pacmandb/local/rauc-1.14-1.1 \
  usr/lib/installed-tests/atomupd-daemon-0/mock-rauc-service \
  boot/kernelsetup.sh \
  usr/bin/steamos-partsets \
  usr/lib/initcpio/hooks/partsets \
  usr/lib/initcpio/install/partsets \
  usr/lib/initcpio/hooks/factory_reset \
  usr/lib/initcpio/install/factory_reset \
  usr/lib/initcpio/hooks/etc_overlay \
  usr/lib/initcpio/install/etc_overlay \
  usr/lib/systemd/system/efi.mount \
  usr/lib/systemd/system/esp.mount \
  usr/lib/systemd/system/home.mount \
  usr/lib/systemd/system/atomupd.service \
  usr/lib/systemd/system/holo-post-update-shutdown.service \
  usr/lib/systemd/system/steamos-post-update.service; do
  remove_path "$p"
done

log "屏蔽更新/槽位单元"
for u in \
  rauc.service \
  atomupd.service \
  holo-post-update-shutdown.service \
  steamos-post-update.service \
  efi.mount \
  esp.mount \
  home.mount; do
  remove_wants "$u"
  mask_unit "$u"
done

conf="$R/etc/mkinitcpio.conf.d/steamos.conf"
if [[ -f "$conf" ]]; then
  sed -i -E 's/[[:space:]]+(partsets|factory_reset|etc_overlay)//g' "$conf"
  install -D -m0644 "$conf" "$upper/mkinitcpio.conf.d/steamos.conf"
fi
if [[ -f "$upper/mkinitcpio.conf.d/steamos.conf" ]]; then
  sed -i -E 's/[[:space:]]+(partsets|factory_reset|etc_overlay)//g' \
    "$upper/mkinitcpio.conf.d/steamos.conf"
fi

log "完成"
