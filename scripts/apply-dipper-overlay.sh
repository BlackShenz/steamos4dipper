#!/usr/bin/env bash
# Install dipper-overlay into a prepared rootfs. Device layer only:
# input identity, UCM, firstboot resize and power-button drop-in.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OVL="${ROOT}/dipper-overlay"
R="${1:-}"
log() { echo "apply-dipper-overlay: $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

[[ -n "$R" && -d "$R" ]] || die "用法: $0 <rootfs-dir>"
[[ -d "$OVL" ]] || die "找不到 $OVL"

mapfile -t files < <(cd "$OVL" && find etc usr -type f | sort)
(( ${#files[@]} > 0 )) || die "$OVL 里没有 etc/ 或 usr/ 文件"
for f in "${files[@]}"; do
  install -D -m "$(stat -c %a "$OVL/$f")" "$OVL/$f" "$R/$f"
done
log "装入 ${#files[@]} 个文件"

mapfile -t links < <(cd "$OVL" && find etc usr -type l | sort)
for f in "${links[@]}"; do
  mkdir -p "$(dirname "$R/$f")"
  cp -a --no-target-directory "$OVL/$f" "$R/$f"
done
(( ${#links[@]} == 0 )) || log "另有 ${#links[@]} 个链接"

profile="$R/etc/steamos-arm/device.conf"
[[ -r "$profile" ]] || die "缺 $profile，无法渲染设备配置"
python3 - "$R" "$profile" <<'PY'
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
values = {}
for line in Path(sys.argv[2]).read_text(encoding="utf-8").splitlines():
    m = re.match(r"^\s*([A-Z][A-Z0-9_]*)=(?:\"([^\"]*)\"|'([^']*)'|(\S+))", line)
    if m:
        values[m.group(1)] = next(g for g in m.groups()[1:] if g is not None)
required = ("DEVICE_NAME", "AUDIO_CARD", "UCM_CARD")
missing = [k for k in required if not values.get(k)]
if missing:
    raise SystemExit("device.conf 缺 " + ", ".join(missing))
targets = (
    "etc/pipewire/pipewire.conf.d/99-dipper-nodes.conf",
    "usr/lib/systemd/user/dipper-alsa-ucm.service",
    "etc/inputplumber/devices.d/02-xiaomi-dipper.yaml",
    "etc/inputplumber/capability_maps.d/dipper_keys.yaml",
)
for rel in targets:
    path = root / rel
    rendered = path.read_text(encoding="utf-8")
    for key in required:
        rendered = rendered.replace(f"@{key}@", values[key])
    unresolved = [k for k in required if f"@{k}@" in rendered]
    if unresolved:
        raise SystemExit(f"{rel} 仍有未替换占位符：{', '.join(unresolved)}")
    path.write_text(rendered, encoding="utf-8")
print("apply-dipper-overlay: 按 device.conf 渲染 4 个模板")
PY

upper="$R/var/lib/overlays/etc/upper"
for f in "${files[@]}"; do
  [[ "$f" == etc/* ]] || continue
  # Copy from the rootfs copy, not $OVL: the template targets above were
  # rendered in place, and /etc is an overlay whose upperdir shadows the
  # lower one. Installing the raw template here silently undid the render,
  # which is how @AUDIO_CARD@ reached runtime and took PipeWire down with
  # "failed to create context: Invalid argument".
  install -D -m "$(stat -c %a "$R/$f")" "$R/$f" "$upper/${f#etc/}"
done
log "镜像 etc/ 文件到 overlay upperdir"

install -D -m0644 /dev/null "$R/usr/lib/clock-epoch"

# steamos-overlay 的 99-handheld.conf 会清空 Wants=；电源键 drop-in 必须排在后面。
# 顺序靠搜索路径保证：/usr/lib 的 drop-in 先应用，/etc 的后应用。
[[ -f "$R/etc/systemd/user/steamos-powerbuttond.service" ]] \
  || die "缺 steamos-powerbuttond.service：Wants= 会悬空，电源键静默失灵"
[[ -f "$R/etc/systemd/user/gamescope-session.target.d/99-dipper-powerbuttond.conf" ]] \
  || die "缺电源键 drop-in"

log "完成"
