#!/usr/bin/env bash
# Kernel for SDM845 / Xiaomi Mi 8 (dipper).
exec bash "$(dirname "${BASH_SOURCE[0]}")/../kernel-common/build.sh" sdm845 "$@"
