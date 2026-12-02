#!/usr/bin/env bash
# Build the SDM845 kernel for Xiaomi Mi 8 (dipper).
#
# Preflight: verify static aarch64 busybox, paths under MOUNT, a usable
# container runtime, and ownership of build outputs. No external source tree
# is required -- the kernel comes from kernel.org and every patch is local.
set -euo pipefail

PORT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=dipper.env
source "${PORT_ROOT}/dipper.env"
export MOUNT
# Export the device firmware directory (when set) so build.sh can embed the
# vendor-signed zap shader into the kernel image. Without it the GPU only
# comes up after the rootfs is mounted.
export DIPPER_FW_DIR="${DIPPER_FW_DIR:-}"

export WORK="${WORK:-${PORT_ROOT}/work/kernel-sdm845}"
export BUSYBOX="${BUSYBOX:-${PORT_ROOT}/tools/busybox-aarch64-static}"

if [[ -z "${DOCKER:-}" ]]; then
  if command -v podman >/dev/null; then DOCKER=podman
  elif command -v docker >/dev/null; then DOCKER=docker
  else DOCKER=podman; fi
fi
export DOCKER

die() { echo "build-dipper-kernel: $*" >&2; exit 1; }

[[ -x "$BUSYBOX" ]] || die "没有 aarch64 静态 busybox: $BUSYBOX（见文档准备方法）"
bb_desc="$(file -b "$BUSYBOX")"
case "$bb_desc" in *"ARM aarch64"*) ;; *) die "busybox 不是 aarch64：$bb_desc" ;; esac
case "$bb_desc" in *"statically linked"*) ;; *) die "busybox 不是静态链接：$bb_desc" ;; esac

for p in "$PORT_ROOT" "$WORK"; do
  # Equality is allowed: PORT_ROOT is the repo root and MOUNT is the same tree
  # mounted into the container, so the two are the same directory.
  [[ "$p" == "$MOUNT" || "$p" == "$MOUNT"/* ]] || die "$p 不在 MOUNT=$MOUNT 之下"
done

if [[ "${DIPPER_NATIVE:-0}" == 1 ]]; then
  export CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
  mkdir -p "$WORK"
  echo "build-dipper-kernel: NATIVE cross build (CROSS_COMPILE=$CROSS_COMPILE, BUSYBOX=$BUSYBOX)"
  bash "${PORT_ROOT}/external-and-mods/kernel-common/build.sh" sdm845 "$@"
  exit $?
fi

command -v "$DOCKER" >/dev/null || die "没有容器运行时 '$DOCKER'"
mkdir -p "$WORK"
SUDO_DOCKER=0
if ! "$DOCKER" info >/dev/null 2>&1; then
  if [[ "$DOCKER" == docker ]] && sudo -n docker info >/dev/null 2>&1; then
    shim="$WORK/.shim"
    mkdir -p "$shim"
    printf '#!/bin/sh\nexec sudo -n docker "$@"\n' > "$shim/docker"
    chmod +x "$shim/docker"
    export PATH="$shim:$PATH"
    SUDO_DOCKER=1
  else
    die "'$DOCKER info' 失败"
  fi
fi

echo "build-dipper-kernel: MOUNT=$MOUNT"
echo "build-dipper-kernel: WORK=$WORK"
echo "build-dipper-kernel: BUSYBOX=$BUSYBOX ($bb_desc)"
echo "build-dipper-kernel: DOCKER=$DOCKER$([[ $SUDO_DOCKER == 1 ]] && echo ' (sudo shim)')"

status=0
bash "${PORT_ROOT}/external-and-mods/kernel-common/build-gcc15.sh" sdm845 "$@" || status=$?
if [[ $SUDO_DOCKER == 1 ]]; then
  sudo -n chown -R "$(id -u):$(id -g)" "$WORK" || echo "警告：chown $WORK 失败" >&2
fi
exit "$status"
