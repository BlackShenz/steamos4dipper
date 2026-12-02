# 构建依赖与资源清单

## 一、系统环境依赖（apt 包）

运行在 **x86_64 Linux**（WSL2 / Ubuntu 24.04 已验证），或原生 **aarch64 Linux**。

### 基础工具链

```bash
sudo apt-get install -y \
  build-essential bc bison flex \
  libssl-dev libelf-dev dwarves \
  python3 curl xz-utils cpio kmod patch rsync file \
  unsquashfs casync mountpoint coreutils
```

### aarch64 交叉编译器（x86_64 宿主需要）

```bash
sudo apt-get install -y gcc-aarch64-linux-gnu
# 设默认: export CROSS_COMPILE=aarch64-linux-gnu-
```

aarch64 原生宿主不需要（`./build-dipper-kernel.sh` 会自动检测）。

### 额外工具

| 工具 | 用途 |
|---|---|
| p7zip-full | 打发布用 7z |
| mkfs.ext4 | 组装 userdata.img（e2fsprogs 自带） |
| mkbootimg-v0.py | 仓库自带，打 boot header |
| assert-dipper-*.sh | 仓库自带，构建产物断言 |
| flash-dipper.sh | 仓库自带，刷机脚本（需 fastboot） |

---

## 二、外部下载资源

按构建阶段列出，URL、大小、幂等策略。

### 阶段 3：内核构建（`build-dipper-kernel.sh` → `external-and-mods/kernel-common/build.sh`）

| # | 资源 | URL | 大小 | 存储位置 | 来源 |
|---|---|---|---|---|---|
| 1 | **Linux 内核源码 7.1.2** | `https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.1.2.tar.xz` | ~160 MB | `work/kernel-sdm845/cache/linux-7.1.2.tar.xz` | kernel.org mainline |
| 2 | **linux-firmware（GPU microcode）** | `https://gitlab.com/kernel-firmware/linux-firmware/-/raw/<REF>/<path>` | 极小（几十 KB） | `work/kernel-sdm845/cache/linux-firmware-<REF>/` | kernel-firmware.gitlab（重分发） |
| 3 | **wireless-regdb** | `https://git.kernel.org/pub/scm/linux/kernel/git/wens/wireless-regdb.git/plain/regulatory.db` | ~20 KB | `work/kernel-sdm845/cache/wireless-regdb/` | kernel.org（重分发） |
| 4 | **Alpine busybox-static** | `https://dl-cdn.alpinelinux.org/alpine/<branch>/main/aarch64/busybox-static-<ver>.apk` | ~1.1 MB | `tools/busybox-aarch64-static`（仓库预期路径，需手动放入） | Alpine Linux（重分发） |

**幂等**：`curl -fL --retry 3` + `[[ -s "$dest" ]] && return`，已下载文件存在即跳过。

### 阶段 1（可选，首次前）：设备签名固件（不从网络下载）

```bash
scripts/extract-dipper-firmware.sh <modem-dir> <vendor-dir> [OUT]
```

从 **自己设备** 的只读分区提取，重分发受限。清单：

| 分类 | 文件 | 体积 | 说明 |
|---|---|---|---|
| GPU | a630_zap.mbn | 14 KB | kernel `CONFIG_EXTRA_FIRMWARE` 内嵌，启动前必需 |
| 音频 DSP | adsp.mbn | 13 MB | vendor 分区 |
| IPA | ipa_fws.mbn | <1 MB | IPA GSI 固件 |
| 触摸 | tas2557_uCDSP.bin | <1 MB | TI 功放 DSP |
| Modem | modem.mdt + modem.b* | ~60 MB | mdtb 格式 |
| Wi-Fi/BT | wcnv21.bin, crnv21.bin, crbtfw21.tlv | <1 MB | bt_firmware 分区 + vendor |
| 视频 | venus.mdt + venus.b* | <5 MB | mdtb 格式 |

**说明**：这些是小米/QCOM 签名的专有 blob，版权不属本项目。请从自己的 dipper 设备（MIUI 只读分区）提取。详见 `scripts/extract-dipper-firmware.sh`。

### 阶段 2：rootfs（`scripts/fetch-steamos-rootfs.sh`）

| # | 资源 | URL | 大小 | 存储位置 |
|---|---|---|---|---|
| 1 | **RAUC bundle (.raucb)** | `https://steamdeck-images.steamos.cloud/vr/<build>/deckard-<build>-<ver>.raucb` | ~500 MB | `work/steamos-<build>/<build>-<ver>.raucb` |
| 2 | **casync chunk store** | `https://steamdeck-images.steamos.cloud/vr/<build>/<build>-<ver>.castr` + 全局 `chunks.castr` | ~3-4 GB | `work/steamos-<build>/<build>-<ver>.castr` |

**rootfs 构建版本**（versions.env 覆盖或环境变量）：
- STEAMOS_BUILD 默认 `20261002.6232440`
- STEAMOS_VERSION 默认 `0.5.3`
- Valve Frame 官方 aarch64，来自 SteamOS Deckard 版镜像

**幂等**：
- `.raucb` 存在即跳过下载
- `rootfs.img.ok` 存在即跳过 casync 重组
- `${R}/usr/bin/bash` 存在即跳过 rsync 解包

### 阶段 4：InputPlumber（`scripts/install-inputplumber.sh`，可选）

| 资源 | URL | 大小 |
|---|---|---|
| inputplumber aarch64 tarball | `https://github.com/ShadowBlip/InputPlumber/releases/download/v<ver>/inputplumber-aarch64.tar.gz` | ~1 MB |
| libiio 源码 | `https://github.com/analogdevicesinc/libiio/archive/refs/tags/v0.26.tar.gz` | ~5 MB |

---

## 三、磁盘占用

| 项目 | 大小 | 位置 |
|---|---|---|
| Linux 源码（解压 + patch + build） | ~15 GB | `work/linux-7.1.2/` |
| 缓存（tarball + linux-firmware + regdb） | ~200 MB | `work/kernel-sdm845/cache/` |
| SteamOS rootfs 目录树（解包后） | ~9 GB | `work/rootfs-dipper/` |
| casync chunk store | ~3-4 GB | 下载临时 |
| 设备固件 | ~80 MB | `work/dipper-firmware/` |
| **最终 userdata.img（ext4）** | 9 GB | `work/steamos-dipper/userdata.img` |
| **最终 boot.img** | 14 MB | `work/steamos-dipper/boot.img` |
| 构建日志 | 几 MB | — |

**建议预留磁盘空间**：30 GB（源码 + 缓存 + 中间产物 + 最终镜像）

---

## 四、重分发说明

| 资源 | 可重分发 | 说明 |
|---|---|---|
| 仓库源码（内核补丁/DTS/initramfs/脚本） | ✅ MIT | 本仓库 |
| Linux 内核源码 | ✅ GPL-2.0 | kernel.org |
| linux-firmware（GPU microcode） | ⚠️ 逐文件 | 部分固件有 restrictive firmware license，详见 `LICENSE` 文件 |
| wireless-regdb | ✅ ISC | kernel.org |
| Alpine busybox-static | ✅ GPL-2.0 | Alpine |
| SteamOS rootfs | ⚠️ Valve Frame EULA | 请自行判断是否可再分发 |
| 小米签名固件 | ❌ 专有 | QCOM/小米版权，禁止重分发；本项目只放构建必需的设备侧提取脚本 |
| boot.img（含 a630_zap 内嵌） | ⚠️ 边界 | GPU shader 体积极小、所有 sdm845 设备通用；但严格说仍是专有 blob |
| userdata.img（含完整签名固件树） | ❌ 禁止 | 内含 adsp/modem/venus 等完整小米 blob 集 |

**发布策略**（GitHub release）：
- 只挂 **boot.img**（内核 + initramfs + Alpine busybox + regulatory.db + a630_zap）
- **不挂 userdata.img**（9GB + 小米固件）
- 用户自己：从 Valve 拿 rootfs → 从自己设备提固件 → 按 README 构建完整镜像

---

## 五、构建流水线总览

```
┌─────────────────────────────────────────────────────────┐
│ 前置（一次）                                             │
│ 1. apt 装系统工具链                                      │
│ 2. tools/busybox-aarch64-static (Alpine apk 解包)        │
│ 3. work/dipper-firmware/ ← extract-dipper-firmware.sh   │
└─────────────────────────────────────────────────────────┘
                          ↓
┌─────────────────────────────────────────────────────────┐
│ 阶段 1: rootfs                                           │
│ scripts/fetch-steamos-rootfs.sh → work/rootfs-dipper/   │
│   下载: RAUC bundle + casync chunks (~3.5 GB)           │
└─────────────────────────────────────────────────────────┘
                          ↓
┌─────────────────────────────────────────────────────────┐
│ 阶段 2: 内核                                             │
│ build-dipper-kernel.sh → work/output/current/           │
│   下载: linux-7.1.2.tar.xz (~160 MB)                    │
│         linux-firmware GPU microcode (几十 KB)          │
│         wireless-regdb (20 KB)                          │
│   内置: initramfs (busybox + init + bootdebug) → 嵌 Image│
│   内嵌: a630_zap.mbn → CONFIG_EXTRA_FIRMWARE            │
└─────────────────────────────────────────────────────────┘
                          ↓
┌─────────────────────────────────────────────────────────┐
│ 阶段 3: 组装                                             │
│ make-steamos-dipper.sh --install → work/steamos-dipper/ │
│   rsync: 内核 modules + firmware + 设备签名固件 → rootfs │
│   叠加: 设备层 overlay (Wi-Fi/BT/音频/gamescope)         │
│   格式: mkfs.ext4 → userdata.img (9 GB)                 │
│   打包: mkbootimg → boot.img (14 MB, ramdisk=dummy)     │
└─────────────────────────────────────────────────────────┘
                          ↓
┌─────────────────────────────────────────────────────────┐
│ 阶段 4: 断言                                             │
│ assert-dipper-{firmware,kit,boot-image,rootfs,overlay,  │
│               flash}.sh 全 PASS 后再刷机                │
└─────────────────────────────────────────────────────────┘
                          ↓
┌─────────────────────────────────────────────────────────┐
│ 阶段 5: 刷机                                             │
│ fastboot flash boot boot.img                            │
│ fastboot erase userdata                                 │
│ fastboot flash userdata userdata.img                    │
│ fastboot reboot                                         │
└─────────────────────────────────────────────────────────┘
```
