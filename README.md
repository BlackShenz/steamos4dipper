> [!NOTE]
> 本项目在开发过程中使用了 AI 辅助工具（DeepSeek Flash、HY4Flash）进行代码编写、
> 调试与文档整理，项目作者对最终成果负责。

# SteamOS for Xiaomi Mi 8（dipper）

把 SteamOS 的 Game Mode 移植到小米 8（`dipper`，Qualcomm SDM845）的工程。

目标是让这台 2018 年的手机变成一台能跑 Steam 库的掌机：屏幕、触摸、GPU、
音频（扬声器/听筒/麦克风三条独立节点）、Wi-Fi、蓝牙、电量充电、USB 网络与
游戏手柄输入都可用，开机直接进 Game Mode。

**非官方项目**，与 Valve、Xiaomi 无关，也不受其支持。

> [!WARNING]
> 安装会擦除 `userdata` 分区上的一切（Android 的 `/data`），也可能因固件或
> 分区差异导致设备无法启动。刷机前请确认 bootloader 已解锁、备份必要数据，
> 并了解如何用 fastboot 回滚。本项目与 Valve、小米没有任何关系，不受其支持，
> 也没有任何保证；作者不对任何设备损坏负责。

---

## 设计原则

- **原厂 bootloader 保持不动。** 不刷 OpenABL / ROCKNIX ABL，不写
  `bootloader`、`metadata`、`modem`；退路永远是 `音量下 + 电源` 进 fastboot。
- **Android 系统分区保持不动。** `super` 从未被写过，SteamOS 只住在
  `userdata` 里；这也是 `userdata` 被擦除后仍能恢复 Android 的原因。
- **关键约束用断言钉住。** `scripts/assert-dipper-*` 覆盖固件、overlay、
  rootfs、boot 镜像与 kit；刷机脚本在写入前还会校验 boot 镜像与 kit。

---

## 当前状态

| 子系统 | 状态 |
|---|---|
| 启动 / 显示 / 触摸 | 可用 |
| GPU（Adreno 630，freedreno + Turnip） | 可用 |
| 音频（扬声器 / 听筒 / 麦克风） | 可用，三个独立节点 |
| Wi-Fi（WCN3990 + ath10k_snoc） | 可用，2.4G / 5G |
| 蓝牙（WCN3990） | 可用；内核补丁修复了掉电后控制器失聪 |
| 电量 / 充电 / 电源键 | 可用 |
| USB 网络 / 调试 | 可用 |
| 手柄输入（InputPlumber） | 可用 |
| 系统 OTA 升级 | **不支持**（见下） |
| Android 双启动 | **不支持**（`userdata` 被覆盖） |

---

## 已知限制

**系统更新不可用，这是有意为之。** dipper 只有单 `boot` + 单 `userdata`，没有
A/B 槽位；SteamOS 的原子更新依赖 RAUC 与 partsets，因此 `rauc` 被删除、
`atomupd` 被 mask。Steam UI 里的 Software Updates 页面会显示"检查/下载/安装失败"，
实际上没有下载任何东西，也不会损坏系统。升级本移植的**唯一方式是重新刷机**。

**Steam UI 的蓝牙页在未登录时不刷新。** 客户端的 `BluetoothStore` 只在
`After Login` 阶段初始化，未登录时首次查询结果被永久缓存（`staleTime: Infinity`）。
这是 Steam 客户端自身的行为，不是移植缺陷。登录后搜索、列出、配对均正常。
未登录时如需配对手柄，用命令行：

```bash
bluetoothctl --timeout 25 scan on
bluetoothctl pair <MAC>; bluetoothctl trust <MAC>; bluetoothctl connect <MAC>
```

**设备固件不进版本库。** 蓝牙/Wi-Fi/GPU/ADSP 固件需从你自己的设备中提取
（见"准备固件"），这是授权与体积两方面的要求。

**root 密码默认锁定**，SSH 默认关闭。需要调试时在构建时显式开启（见下）。

---

## 构建

需要一台 Linux 构建机（WSL2 可用）、约 30 GB 空闲空间。

| 前置依赖 | 用途 |
|---|---|
| `aarch64-linux-gnu-` 交叉工具链、`cmake` | 编译内核与 libiio |
| `curl`、`unsquashfs`、`python3`、`rsync`、sudo | 下载、重组并解包 SteamOS rootfs（loop 挂载 + 保属主 rsync） |
| `mkfs.ext4`、`losetup`、`uuidgen`、`fastboot` | 组装镜像与刷机 |
| 静态 aarch64 busybox（`tools/busybox-aarch64-static`，取自 Alpine `busybox-static`） | initramfs |
| 从你自己设备提取的固件 | GPU / ADSP / Wi-Fi / 蓝牙签名固件，见第 2 步 |

### 1. 获取 SteamOS rootfs

SteamOS 的 rootfs 不随仓库分发，由 `scripts/fetch-steamos-rootfs.sh` 从 Valve
公开渠道下载并重组。需要 `curl`、`unsquashfs`、`rsync`、`python3` 和 sudo
（脚本要 loop 挂载镜像，并以 root 属主 rsync）：

```bash
./scripts/fetch-steamos-rootfs.sh
```

默认输出到 `work/rootfs`。脚本依次：

1. 下载 Valve Frame 的 RAUC bundle（`.raucb`），用 `unsquashfs` 取出
   `rootfs.img.caibx` 与 `manifest.raucm`；
2. 用 `scripts/extract_rootfs.py` 按 casync chunk 重组 `rootfs.img`，并按
   manifest 里的 SHA256 校验；
3. 只读 loop 挂载后 `sudo rsync -aHAX --numeric-ids` 解成 `work/rootfs` 目录树。

每一步都幂等：bundle 已存在就不重下，`rootfs.img.ok` 存在就不重组，
`work/rootfs/usr/bin/bash` 存在就直接返回。默认版本是
`STEAMOS_BUILD=20261002.6232440`、`STEAMOS_VERSION=0.5.3`，可用同名环境变量
覆盖（或写成 `versions.env`）。

**不要把 `STEAMOS_ROOTFS` 指到 `work/rootfs-dipper`。** `work/rootfs` 是干净
基线，`work/rootfs-dipper` 是 `make-steamos-dipper.sh` 用 `--delete` 从基线复制、
再叠加内核/固件/overlay 的构建树。`STEAMOS_ROOTFS` 在 `dipper.env` 里是后者的
目标路径，全局设置会让两者重合；fetch 的 rsync 也没有 `--delete`，强行解进
`rootfs-dipper` 会混入旧 overlay 和内核文件。要刷新基线就删掉 `work/rootfs`
再跑上面的脚本。

### 2. 准备固件

固件不能随仓库分发，需要从**你自己的设备**上提取。先把设备切到原厂 Android
（或 EDK2），导出这两个分区到本地目录：

```bash
./scripts/extract-dipper-firmware.sh <modem-dir> <vendor-dir> [OUT]
```

- `<modem-dir>` — `modem` 分区内容（FAT），含 `image/adsp.mdt` + `image/adsp.bNN`
- `<vendor-dir>` — 只读 `vendor` 分区内容，含 `firmware/a630_zap.elf`、
  `firmware/tas2557_uCDSP*.bin`
- `[OUT]` — 默认 `work/dipper-firmware`

产出的目录含 `SHA256SUMS`，构建前会用它做断言校验。

### 3. 编译内核

```bash
DIPPER_NATIVE=1 JOBS=16 \
  DIPPER_FW_DIR=$PWD/work/dipper-firmware \
  BUSYBOX=$PWD/tools/busybox-aarch64-static \
  ./build-dipper-kernel.sh
```

`DIPPER_FW_DIR` 是必需的：GPU 的 zap shader 要嵌进内核镜像，缺失时会直接
报错停止（`a630_zap.mbn needs DIPPER_FW_DIR`）。静态 aarch64 busybox 随仓库放在
`tools/busybox-aarch64-static`，取自 Alpine 的 `busybox-static` 包（aarch64、
静态链接）。需要重新获取时，从 [Alpine 官方下载站](https://dl-cdn.alpinelinux.org/alpine/)
选任一分支的 `main/aarch64/busybox-static-<版本>.apk`，解包取出
`bin/busybox.static` 放到该路径；构建脚本会校验它必须是 aarch64 且静态链接。

内核源码从 kernel.org 获取，`external-and-mods/kernel-sdm845/patches/` 下的
补丁按序应用（补丁集变更时会自动重新解包）。

### 4. 组装镜像

```bash
sudo DIPPER_FW_DIR=$PWD/work/dipper-firmware ./make-steamos-dipper.sh --install
```

产出在 `work/steamos-dipper/`：`boot.img`、`boot-debug.img`、`userdata.img`
与 `SHA256SUMS`。

可选：构建时开启 SSH 以便首次启动就能连入。

```bash
sudo DIPPER_SSH_ROOT_PASSWORD='steamos' DIPPER_FW_DIR=$PWD/work/dipper-firmware \
  ./make-steamos-dipper.sh --install
```

### 5. 刷机

刷之前先跑一遍完整断言（`flash-dipper.sh` 自身只校验 boot 镜像和 kit）。
除 `assert-dipper-flash.sh` 外，各脚本都需要参数；`assert-dipper-rootfs.sh`
要读 rootfs 里的 `/etc/shadow`，所以需要 sudo：

```bash
KREL="$(basename "$(readlink -f work/output/current)")"
DIPPER_FW_DIR="${DIPPER_FW_DIR:-$PWD/work/dipper-firmware}"

scripts/assert-dipper-firmware.sh "$DIPPER_FW_DIR"
scripts/assert-dipper-kit.sh "$PWD/work/steamos-dipper"
scripts/assert-dipper-boot-image.sh \
  "$PWD/work/steamos-dipper/boot.img" \
  "$PWD/work/steamos-dipper" \
  "$PWD/external-and-mods/kernel-sdm845/dts/sdm845-xiaomi-dipper.dts"
sudo scripts/assert-dipper-rootfs.sh "$PWD/work/rootfs-dipper" "$KREL"
python3 scripts/assert-dipper-overlay.py "$PWD"
scripts/assert-dipper-flash.sh
```

构建时若设置了 `DIPPER_SSH_ROOT_PASSWORD`，给 `assert-dipper-rootfs.sh` 再加
第三个参数 `ssh`。

设备进入 fastboot 后：

```bash
./flash-dipper.sh --install ERASE
```

`--install` 必须显式输入 `ERASE`，会擦除 `userdata`（包括 Android 数据）。
脚本只写 `boot` / `dtbo` / `userdata`，**不会**触碰 bootloader、metadata、modem。

刷完手动重启：

```bash
fastboot reboot
```

首次开机会由 `dipper-firstboot` 把 ext4 的 `userdata` 扩到整个分区，成功后
清除 `/var/lib/dipper-firstboot-pending`；**第一次开机不要断电**。

---

## 怎么把 Android 装回来

`super` 从未被写过，Android 的系统分区仍在；只要恢复原厂 `boot` / `dtbo`，
再清掉 `userdata` 就能回到 Android。从你这个机型的官方线刷包里取
`boot.img` / `dtbo.img`：

```bash
# 手机进 fastboot：音量下 + 电源
fastboot flash boot <原厂 boot.img>
fastboot flash dtbo <原厂 dtbo.img>
fastboot erase userdata
```

开始之前先把官方包留一份。bootloader 从未被改动，所以即使系统完全起不来，
`音量下 + 电源` 仍然能进 fastboot。

---

## 仓库结构

```
build-dipper-kernel.sh          内核构建入口
make-steamos-dipper.sh          boot/userdata 镜像组装
flash-dipper.sh                 安全 fastboot 刷机
dipper.env                      设备常量（分区大小、DTB 名等）
dipper-overlay/                 设备层 overlay（UCM、InputPlumber、systemd drop-in）
steamos-overlay/                Game Mode 会话与 SteamOS 组件适配
external-and-mods/
  kernel-common/                内核构建通用流程、initramfs
  kernel-sdm845/                设备补丁（28 个）、DTS、config fragment
work/                           构建产物与第三方下载缓存（含 inputplumber/，不入库）
tools/                          静态 busybox、WSL 侧诊断脚本
scripts/                        提取固件、断言、overlay 应用等
docs/                           设计、排查与验证记录
```

## 致谢与参考

本项目的思路与相当一部分基础文件来自社区已有的移植工程，尤其是
**[SteamOSforAlioth](https://github.com/ShouChenICU/SteamOSforAlioth)**：
它启发了我在 dipper 上实现同样的目标：让 Valve 的 ARM64 SteamOS 在非 Deckard
的高通手机上直接进入 Game Mode。本仓库的顶层布局（构建脚本 / 设备 overlay /
系统 overlay /
`external-and-mods/`）、内核通用构建层、去 VR overlay，以及 rootfs 提取、
镜像打包、刷机与断言脚本的结构都建立在它的工作之上。
`external-and-mods/kernel-common/` 与 `steamos-overlay/` 中的多数文件直接沿用
（仅统一 CRLF 到 LF）；`build-dipper-kernel.sh`、`make-steamos-dipper.sh`、
`flash-dipper.sh` 等则按 dipper 的单分区、竖屏和 SDM845 硬件重新改写。
没有这个项目的启发，就没有这版移植。

其余参考项目与本项目的关系（`reference/` 仅作对照，不随仓库分发）：

| 项目 | 仓库 | 贡献 |
|---|---|---|
| ROCKNIX distribution（20261101） | https://github.com/ROCKNIX/distribution | SDM845 内核配置与 18 个通用补丁的基线（PMI8998、a6xx、WLED、ath10k/WCN3990、WCD934x、charger、QMI、DSI、dispcc） |
| xiaomi-mi8-dipper | https://github.com/Mechres/xiaomi-mi8-dipper | dipper 设备树与 EA8074 面板补丁、UCM、`pil-squash.py`，以及屏幕/GPU/音频/触摸的硬件事实 |
| Linux 主线（polaris / beryllium 等 SDM845 设备） | https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git | dipper 同平台 DTS/驱动的主要参考；内核基线为 kernel.org 主线 |
| sdm845-mainline/linux | https://gitlab.com/sdm845-mainline/linux | 社区 SDM845 主线化树：FTS5 触摸、TAS2557 codec 与 EA8074 面板等未进 kernel.org 主线的补丁来源 |
| postmarketOS pmaports | https://gitlab.postmarketos.org/postmarketOS/pmaports | dipper 的 boot 地址/页大小等设备常量（`deviceinfo`），旧设备包作为内核配置参考 |
| postmarketOS msm-modem | https://gitlab.postmarketos.org/postmarketOS/msm-modem | modem / Wi-Fi 启动链路的参考资料 |
| ArmadaOS（armadaos-freedom） | https://github.com/mydanyi/armadaos-freedom | 掌机用户态栈、Turnip 变体管理与 VR 隔离策略的设计参考；未复制代码 |
| OpenABL / ROCKNIX ABL | https://github.com/OpenHandheldCollective/OpenABL · https://github.com/ROCKNIX/abl | 启动链与刷机流程的对照；未纳入构建依赖 |

另外感谢 [ShadowBlip / InputPlumber](https://github.com/ShadowBlip/InputPlumber)
提供输入映射守护进程与 deck-uhid 目标，感谢 kernel.org、Valve、Xiaomi
以及所有记录高通手机 bring-up 经验的社区成员。各组件的许可证见
[`LICENSE`](LICENSE)。

---

## 许可

项目自有代码以 GPL-2.0 授权；第三方组件保留各自许可证。详见
[`LICENSE`](LICENSE)。
