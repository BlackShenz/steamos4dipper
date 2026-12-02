#!/usr/bin/env bash
# Enable root password SSH on the assembled rootfs for bring-up/debug.
#
# Usage: DIPPER_SSH_ROOT_PASSWORD='xxxx' configure-dipper-ssh.sh <rootfs-dir>
#
# This is OPT-IN: make-steamos-dipper.sh only calls it when the env var is
# set. A clean Valve rootfs resets root:* in /etc/shadow, so a password set by
# hand on the device is lost on every rebuild; writing it here makes SSH
# reproducible. Without an explicit password the image keeps locked root and
# no sshd changes. This script itself refuses an empty password.
set -euo pipefail
R="${1:-}"
PW="${DIPPER_SSH_ROOT_PASSWORD:-}"
die() { echo "configure-dipper-ssh: $*" >&2; exit 1; }

[[ -n "$R" && -d "$R" ]] || die "用法: $0 <rootfs-dir>"
[[ -n "$PW" ]] || die "DIPPER_SSH_ROOT_PASSWORD 未设置（本脚本是 opt-in）"
command -v openssl >/dev/null || die "需要 openssl"
[[ -f "$R/etc/shadow" ]] || die "$R/etc/shadow 不存在"

# 1) sshd drop-in: allow root password login with PAM disabled (the Frame
#    image's PAM stack otherwise rejects a root password set this way).
sudo install -D -m0644 /dev/stdin "$R/etc/ssh/sshd_config.d/99-dipper-debug.conf" <<'EOF'
# dipper bring-up debug SSH (only present when DIPPER_SSH_ROOT_PASSWORD is set)
PermitRootLogin yes
PasswordAuthentication yes
UsePAM no
KbdInteractiveAuthentication no
EOF

# 2) Write the hashed password into root's shadow entry. Use a short python
#    -c program so stdin can carry the hash (a heredoc would consume stdin).
HASH="$(openssl passwd -6 "$PW")"
printf '%s' "$HASH" | sudo -E python3 -c '
import sys
shadow, hashpw = sys.argv[1], sys.stdin.read().strip()
if not hashpw:
    raise SystemExit("empty root hash")
with open(shadow, "r") as f:
    lines = f.readlines()
out = []
changed = False
for line in lines:
    parts = line.rstrip("\n").split(":")
    if parts and parts[0] == "root":
        parts[1] = hashpw
        # Unlock: clear lock/expiry markers that the Frame image may set.
        if len(parts) > 2:
            parts[2] = ""
        changed = True
        line = ":".join(parts) + "\n"
    out.append(line)
if not changed:
    raise SystemExit("shadow 里没有 root 项")
with open(shadow, "w") as f:
    f.writelines(out)
' "$R/etc/shadow"
sudo chmod 0600 "$R/etc/shadow"

# 3) Enable sshd.service. The stock image ships the unit but leaves it
#    disabled, so a password alone would still not open port 22.
upper="$R/var/lib/overlays/etc/upper"
unit=""
for candidate in /usr/lib/systemd/system/sshd.service /lib/systemd/system/sshd.service; do
  [[ -f "$R$candidate" ]] || continue
  unit="$candidate"
  break
done
[[ -n "$unit" ]] || die "找不到 sshd.service"
for base in "$R/etc/systemd/system" "$upper/systemd/system"; do
  if [[ -L "$base/sshd.service" && "$(readlink "$base/sshd.service")" == /dev/null ]]; then
    rm -f "$base/sshd.service"
  fi
  mkdir -p "$base/multi-user.target.wants"
  ln -sfn "$unit" "$base/multi-user.target.wants/sshd.service"
done

echo "configure-dipper-ssh: 已写入 root 密码 hash、sshd drop-in，并启用 sshd.service"
