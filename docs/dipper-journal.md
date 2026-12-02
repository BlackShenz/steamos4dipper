# dipper 移植过程总结

> 本文是项目的公开过程记录，可独立阅读。它只保留修改思路、判断依据和最终取舍，不堆命令输出和逐条补丁细节。

---

## 0. 一句话现状

目标是把 Valve 的 ARM64 SteamOS（Steam Frame 镜像）移植到 dipper（SDM845 / Adreno 630 / 竖屏 AMOLED）。设备层 D0–D7 已实质闭环：系统能启动，显示、触摸、GPU、音频、电量、Wi-Fi、蓝牙都做过真机验证；MVP 已完成。完整版未完成，头号阻塞是 x86_64 游戏在 FEX JIT 上崩溃，而不是 Mesa/Turnip/gamescope。

---

## 1. 起点与边界

### 1.1 目标分级

一开始就把目标分成两级，避免把“能开机”和“完整游戏体验”混为一谈。

| 级别 | 范围 | 状态 |
|---|---|---|
| MVP | 进 Game Mode；屏幕、触摸、蓝牙手柄、音频、电量、充电、USB-C 网络可用 | 已完成 |
| 完整版 | Wi-Fi/modem、电源键/音量键、性能调校、长待机、更多游戏兼容 | 未完成 |

这个分级决定了后续所有取舍：**只要设备层没冻结，就不碰 FEX profile、逐游戏 env、Turnip 变体、调度、HDR、Freedom Control 等 O0 优化**。

### 1.2 “主线”的确切含义

这里说的“主线”不是“kernel.org 官方已经支持 dipper”。它指的是 sdm845-mainline / postmarketOS 社区内核路线：有 SDM845 的 dtsi/binding 和大量开源驱动，但 dipper 板级 DTS、EA8074 面板、Wi-Fi/modem 和不少固件路径仍需项目自己维护。

这条澄清很重要，因为早期容易把“用主线内核”误读成“硬件工作已经做完”。实际做法一直是：主线提供 SoC 骨架，项目提供 dipper 事实。

### 1.3 参考工程的复用边界

| 来源 | 可复用 | 不可直接复用 |
|---|---|---|
| `SteamOSforAlioth` | 系统骨架、刷机模型、断言模型、overlay 组织方式 | SM8250 特定的 Wi-Fi/modem、Audio、DT 分支 |
| `xiaomi-mi8-dipper` | dipper 硬件事实：DTS、固件路径、面板/触摸线索 | 没有游戏兼容层，不是完整系统 |
| ROCKNIX SDM845 | 内核 7.1.2 基线、构建配方、通用 SDM845 补丁 | Odin 专属 DTS、ADC 手柄、风扇、TD4328 面板补丁 |
| ArmadaOS Freedom | 用户态游戏机制的思路 | A740/A830 Mesa 补丁、Y700 面板/kShimC、整机切换方案 |
| Valve / SteamOS ARM | rootfs、Steam、gamescope、PipeWire、NetworkManager | 假定 Deckard 硬件存在的一堆服务 |

结论不是“找一个 dipper 适配包装进 SteamOS”，而是：从原厂/社区资料拿闭源固件、校准和设备事实；从社区主线化内核拿内核与开源驱动；在 SteamOS 的 glibc / NetworkManager / PipeWire 用户态重新接通硬件。

---

## 2. 时间线速览

| 时间 | 阶段 | 关键结果 |
|---|---|---|
| 2026-11-24 | 立项、基线构建、首刷 | 确认非 A/B 设备；内核与 rootfs 组装成功；首批黑屏/触摸问题暴露 |
| 2026-11-24 第二轮 | 驱动补全 | WCN3990 走 SNOC；TAS2557 回移；配置 fragment 改成硬失败 |
| 2026-11-25 | 集中修复 | 触摸旋转错位、Wi-Fi quirk、去 VR、Steam 更新卡死、FEX 崩溃定位 |
| 2026-11-26 | 固件与触摸 resume | wlanmdsp alias 路径回归；Steam UI 资源清零；触摸 resume 根因修复 |
| 2026-11-27 | 收敛复盘 | 挂起屏蔽加上又撤销；服务收敛；Odin 命名清理；可搬运层清单形成 |
| 2026-11-28 | 音频事故与 MAC | 扬声器过热定下测试规范；音频无声两因定位；Wi-Fi/BT MAC 改内核派生 |
| 2026-11-29 | 音频终局、MSS 架构 | 三个显式 PipeWire 节点；modem 改为内核自启；用户态启动脚本删除 |
| 2026-11-30 | 蓝牙假象与真实缺陷 | Steam 蓝牙空列表分层排除；区分交互假象与 WCN3990 掉电脉冲 |

这些日期是过程记录，不代表当天只有一件事；很多结论在后续被更正，被推翻的结论单独保留在方法论部分。

---

## 3. 总体技术路线

### 3.1 设备层优先

执行顺序固定为 D0–D7：

1. D0：基线与事实收集，不刷机。
2. D1：最小 boot 与调试通道。
3. D2：显示、背光、触摸。
4. D3：GPU 与固件。
5. D4：音频、电池、充电。
6. D5：蓝牙、USB、RTC、基础网络。
7. D6：Wi-Fi / modem 专项。
8. D7：系统组装与 Game Mode。

这条顺序的价值在于：先把“能不能看见日志、能不能点亮、能不能输入”解决，再谈 Steam 和游戏。否则黑屏时无法区分是 DTS、固件、PipeWire、Steam 还是 FEX 的问题。

### 3.2 用户态只补内核边界外的事

原则是：**能进内核或 DTS 的，绝不留用户态脚本**。

最终从用户态上移的典型例子：

- MAC 地址从 SoC 唯一标识派生，放进内核补丁，不再用用户态 dispatcher。
- modem 自启用 DT 属性 `qcom,auto-boot` 控制，删掉用户态唤醒脚本。
- 触摸 resume 在驱动里恢复扫描模式并复位 GPI 通道，删掉 unbind/bind 重绑服务。
- 蓝牙掉电脉冲在内核里按控制器型号跳过，不再靠用户态定时上电。

保留在用户态的都是内核接不了的事：QMI 代理（`qrtr-ns`、`rmtfs`、`tqftpserv`）、分区裸 MAC、按卡名的 PipeWire 节点、分区首次扩容、Steam/gamescope 环境。

### 3.3 删除优于 mask

无效 workaround 要删除，不是 mask。触摸 resume 重绑服务就是例子：它只是制造新的 input 编号、掩盖真实回归；真因修复后就整段删除。保留禁用状态会让人误以为还有一层“保险”，下次回归更难定位。

---

## 4. 构建、镜像与刷机安全

### 4.1 构建策略的修改思路

最早尝试复用 Alioth 的容器构建链，后来改成 Debian 交叉编译，并加 `DIPPER_NATIVE=1` 跳过容器预检。原因是容器环境变量白名单会静默吞掉变量，产物归属也会变成 root，反而增加不确定性。

关键改动不是“换个编译器”，而是把构建前提变成断言：

- 固件来源缺失直接 die，不 WARN。
- 静态 busybox 必须验架构，不能只验“静态链接”。
- 配置 fragment 写进去但被 `olddefconfig` 丢掉，构建失败。
- `SHA256SUMS` 不把自身算进去，避免自检永远失败。
- Steam UI 关键资源非空、大小合理，防止坏镜像刷入。

教训是：**配置写了不等于生效，文件存在不等于正确**。断言要检查最终产物，不检查意图。

### 4.2 镜像构成

整机 kit 由 `boot.img`、`userdata.img`、`DEVICE-FIRMWARE`、`SHA256SUMS` 组成。boot 镜像用 v0 头加 appended DTB、内嵌 initramfs；这是小米 ABL 的加载要求，与 ROCKNIX 无关，不因“去 ROCKNIX”而改。

设备签名固件只由脚本从原厂分区提取，不进仓库。运行时连接可用 SSH、fastboot 和串口；凭据与连接地址按部署环境提供。注意某些连接工具失败时不返回错误码，脚本必须加超时或显式探测。

### 4.3 刷机安全

真机纠正了早期假设：dipper 是非 A/B 设备，没有 `current-slot`，也不需要 `--set-active`。`--install` 固定写 `boot` / `dtbo` / `userdata`，并要求显式输入 `ERASE`；bootloader、metadata、modem 分区禁止写。

早期误把 `fastboot boot` 的 `OKAY` 当成启动成功，后来明确：协议里的 OKAY 在跳转之前发出，不能证明内核起来。判断依据是主机侧 USB 是否发生 disconnect，以及日志是否真的出来。刷机验证只认已证明过的 `flash` 路径。

---

## 5. 内核与设备树

### 5.1 内核基线选择

ROCKNIX 20261101 的 SDM845 7.1.2 被选作基线，而不是 Alioth 的 SM8250 7.2.8 树。后者缺 SDM845 SoC dtsi、时钟、电源、UFS、GPU、音频基线，强行移植成本更高。旧 pmOS 5.12.8 只作声明参考。

ROCKNIX Odin 专属补丁被剔除：Odin DTS、ADC 手柄、TD4328 面板、风扇、音量键等与 dipper 无关。保留的是通用 SDM845 修复和 s2idle 相关补丁。

### 5.2 DTS 复用策略

旧 DTS 被当作“硬件事实清单”，目标内核的 dtsi/binding 被当作“语法接口”，新 DTS 是二者对照产物。分块移植：reserved-memory / TZ GPIO → 显示 → 触摸 → GPU → 音频 → 电池 → BT → 按键 → Wi-Fi/modem。每块单独编译、`dtc`、看启动日志和 sysfs。

最重要的原则是：**DTS 只放事实，不放 workaround**。

典型误判是触摸 I2C：曾尝试用补丁改 geni-i2c 绕过 `GPI transfer failed`，结果 DMA/PIO 两边都不稳。最后确认是新增补丁叠加破坏了 `i2c14`，恢复原版 geni-i2c + 400kHz GPI DMA 后触摸正常。教训是不要在 DT 里写“为了规避某 bug 而改成非硬件事实的值”。

### 5.3 设备树审计的结论

项目只有一个自有板级 DTS 文件，没有自有 `.dtsi` 或 append。相对参考工程的主要改动是：

- Wi-Fi/MSS 一起启，SLPI/CDSP/相机仍关。
- 充电上限写进电池 DT 属性，不再硬编码在驱动里。
- qcrypto 禁用从共享 `sdm845.dtsi` 下沉到 dipper 板级 `&crypto`，缩小影响范围。
- BT 固件路径指向原厂签名固件，不写死蓝牙地址。
- modem 启用并加 `qcom,auto-boot`。
- 触摸保持 GPI DMA，不加 `qcom,no-dma-support`。
- TAS2557 固件名、Venus/IPA、Wi-Fi quirk 按板级事实补齐。

### 5.4 可移植性批次

可移植性计划的落地顺序是“先删死代码，再缩范围，最后才碰配置”：

1. 删除已跳过的死补丁和 `PATCH_SKIP` 项，把后续小补丁折回主补丁。
2. 把 qcrypto 禁用从通用 dtsi 移到板级 DTS。
3. 充电上限改为读标准 `simple-battery` 属性，驱动保留 fallback。
4. SoC/家族/板级三级 DTS 拆分暂缓：当前只有一块板，拆了没有收益，等第二块 SDM845 板或同机型面板变体再做。

补丁数从 31 降到 28。每批都跑自测、补丁链校验和完整交叉编译；DTB 反编译抽查关键节点。静态审计和编译验证不能替代真机，因此优化审计同时保留了“真机退化时优先回看”的回滚清单。

---

## 6. 显示、背光与触摸

### 6.1 显示

EA8074 面板补丁从社区 7.1-rc1 rebase 到 kernel.org 7.1.2。早期黑屏有两层：

- SQE 微码版本低于内核要求，且 `rsync` 因时间戳未覆盖旧文件。改成不复制 stock 微码，统一用固定来源，并让同步按校验和判断。
- CEF 视图停在 `0×0`，是 Steam 睡眠流程没收到 `PrepareForSleep(false)`，与 UI 资源清零不是同一层问题。

面板驱动审计发现没有 regulator 管理，靠 DTS `always-on` 侥幸工作；suspend 后亮度被重置为 0。修复是补 regulator 上下电顺序并重放亮度。当时否决了“unprepare 传播错误”的建议：DRM 会保留 `->prepared` 反复重试，比吞错误更糟。

### 6.2 触摸

触摸问题分几段：

1. `-EIO` 阶段：dipper 是 FTS5，把 compatible 改成 FTS4 只会让错误驱动 probe。引入带 FTS5 的驱动后解决。
2. 坐标错位阶段：根因是 gamescope-session 把竖屏强制横屏再旋转。修法是读 device profile，`FORM_FACTOR=portrait` 时保持原生 W/H，不旋转，触控坐标自然对齐。
3. resume 失效阶段：真因有两个——resume 时没重开扫描模式，以及 s2idle 后 GPI DMA 通道状态失效。修法是驱动层补扫描命令，并在 resume 路径复位 DMA 通道；重绑服务删除。
4. 代码审计阶段：发现坐标钳制 off-by-one 导致最后一行/列点不到，configure 在 `enable_irq()` 后失败会造成 IRQ 已开但芯片断电，`input_open` 失败不回滚等。这些都按“小改高风险优先”的顺序修掉。

触摸相关的一个长期建议是：FTS5 改动源自社区的未合并 WIP，本项目本地改写较多；长期应收敛回该系列并推动上游，而不是维护永久分叉。

---

## 7. GPU 与固件

GPU 方面最大的判断是：**黑屏不要先怪 Mesa/Turnip/gamescope**。

项目对比过 ROCKNIX、ArmadaOS、Alioth 的 Mesa/Turnip 组合，也试过 zink、wrapper 和不同的 mangoapp 配置。最终游戏黑屏主线定位为 FEX JIT SIGSEGV：opengl3 与 Vulkan 两条路径都崩，和渲染后端无关。图形栈因此从嫌疑列表里移除。

固件方面，机器签名固件不入库，由脚本从原厂分区提取；Wi-Fi 的 `wlanmdsp.mbn` 路径曾“精简”掉机型目录 alias，干净重刷后证明 alias 是 tqftpserv 按目录拼 basename 所必需，于是恢复。这个更正说明：运行时路径问题不能只靠静态“看起来多余”判断，必须做干净重刷验证。

---

## 8. 音频

音频是事故最多、结论也改得最多的一块。

### 8.1 安全规范

一次连续正弦测试约 30 秒后扬声器出现焦味。TAS2557 没有硬件音量或增益控件，唯一衰减是软件音量。此后定下规范：禁止连续正弦和满刻度测试；用真实音乐、低音量、短时间；用 DAPM/PCM 状态判断链路；闻到异味立即断电；不对功放总线跑 `i2cdetect`。

这条规范比任何音频补丁都重要，因为它防止把“调试”变成硬件损坏。

### 8.2 无声问题的演进

早期“完全没声音”有两个根因：

1. Frame 的权限规则按节点名剥夺 link 权限，dipper sink 名与之撞名。切到不含空间音频的权限配置后解决。
2. `api.acp.auto-port=true` 让默认 sink 指向不存在节点。关掉自动端口后解决。

同时被推翻的假设是“sink 休眠吞短音”和“麦克风跟踪器崩溃导致无声”。真正有效的判据是 `pw-cli` / DAPM 状态和 link 权限，不是自写轮询脚本。

### 8.3 显式节点终局

音频方案从 ACP 自动建节点演进到三个显式 PipeWire 节点：扬声器、听筒、麦克风各一条，用卡名而不是 `hw:0,N` 寻址。具体原则：

- `period-size` / `headroom` 不写，交给协商，实测落在 480 帧。
- `format` / `rate` / `channels` 必须写，因为后端 AFE 固定 S16LE 2ch。
- `priority.driver` / `priority.session` 和 `node.suspend-on-idle=true` 必须保留，否则来回切设备会永久无声。
- `alsaucm` 必须在 PipeWire 之前打开路由。
- 验证必须整机冷启动；`systemctl restart` 会产生假阳性。

TAS2557 审计还修了 probe 忽略 DT 解析返回值、异步固件加载未取消导致 UAF、固件解析器缺长度校验、首次启用不等固件就绪、suspend/resume 缺失等问题。音质和增益未做标定，日常音量仍建议保守。

---

## 9. 电量与充电

电量计审计发现没有 `.remove`，notifier/delayed work 和 power supply 引用会泄漏；容量值域只覆盖 1..99，导致满电分支是死代码、0% 显示成 1%。修复包括补 `.remove`、容量映射到 0..100、报 `FULL`，并修正 IMA 读失败时使用未初始化值的问题。

审计中特意澄清：这个驱动不做库仑计积分，直接读硬件 SOC 再线性映射，所以不存在积分漂移问题；代价是没有电量累积和健康度。对“IMA/MEMIF 是否必要”的疑问保留待硬件确认，不靠静态代码猜。

充电上限从驱动硬编码改为标准 battery DT 属性，驱动保留 fallback。这样数值归设备树所有，再把同一补丁搬到别的 SDM845 板时不会强制套用 dipper 的 1.95 A 上限。

---

## 10. Wi-Fi、modem 与 MSS

### 10.1 架构差异

WCN3990 over SNOC 与 Alioth 的 QCA6390 over PCIe/MHI 架构完全不同。WLAN DSP 跑在 modem 子系统上，`wlanmdsp.mbn` 由 modem 经 QMI TQFTP 向用户态 `tqftpserv` 请求；内核没有 TQFTP 实现。这决定了用户态代理不能全删。

早期把 Wi-Fi 问题归为“板级 RF 故障”过于悲观；后续证明 modem 起来后 Wi-Fi 能用。

### 10.2 Wi-Fi 打通的几个台阶

- tqftpserv 固件路径 alias 必需。
- `qcom,snoc-host-cap-skip-quirk` 解决 `msa info req rejected` 一类的拒绝响应。
- NM 后端优先级冲突：Valve 的 drop-in 覆盖 dipper 的 drop-in，改名让 dipper 后加载。
- NM 连接 profile 绑定了不存在的 MAC，导致能搜到但连不上；改成不绑定，由驱动和固件决定。
- Wi-Fi 重启后“忘记密码”的根因是永久 MAC 每次开机变化，而 NM 的 `mac-address` 是匹配条件。改由内核从 SoC 唯一标识派生稳定地址，用户态 MAC 脚本删除。

### 10.3 regulatory.db 的早期内嵌与运行时监管域

`CONFIG_CFG80211=y` 在 rootfs 挂载前请求 `regulatory.db`；只在 rootfs 时会报 `cfg80211: failed to load regulatory.db`。这是规则库加载失败，不是区域名读取失败；db 本身包含 CN/US/JP 等全球规则。

现在把 `regulatory.db`/`.p7s` 放进 `BUILTIN_FW_EARLY`，cmdline 不写死国家码。默认 `COUNTRY=CN` 写在 `/etc/steamos-arm/regulatory.conf`，NetworkManager dispatcher 在 Wi‑Fi `up` 和 `connectivity-change` 时执行 `iw reg set`；改文件即可切到 US/JP，无需重建、无新增服务。补丁 0040 去掉 ath10k 的 EEPROM/board hint，避免 `wiphy->regd` 锁成 US、使 `iw reg set` 只改 global。

### 10.4 MSS 方案更正

项目追过 ROCKNIX / pmOS / OpenABL 的全部相关仓库，结论是所谓“Odin 方案”在代码里并不存在：没有谁写了 MSS 启动，推测靠引导器预启动 modem；dipper 原厂 ABL 实测不预启动，不能照搬。

最终链路被精简为：

1. 证明 `modprobe ath10k_snoc` 不是必需，驱动会持续查询 FW_READY。
2. 发现 dipper 的 rootfs 在 MSS probe 前已挂载，固件可读。
3. 补丁 0038：把 `auto_boot` 改为受 DT 属性 `qcom,auto-boot` 控制，内核自启 modem。
4. 用户态启动脚本全部删除，只保留上游必需的三个协议组件。

残留时序依赖：MSS 比 `rmtfs` 早约 2 秒，目前靠 60MB modem 加载耗时兜底，尚未加固。

---

## 11. 蓝牙

### 11.1 hci0 不出现

控制器停在 `HCI_UNCONFIGURED`，NVM 里的地址是通用值。破局点是 `btmgmt public-addr`：该操作对未配置设备放行。明确禁止 `power off`，因为 WCN3990 的掉电脉冲会让控制器“变聋”，且 BT/Wi-Fi 共用稳压器，关蓝牙会影响 5G。

### 11.2 Valve 服务的隐性伤害

`set-bluetooth-mac-address.service` 假定 Deckard EEPROM 存在，在 dipper 必然失败，并且失败后提前 `return`，把后面的 `rfkill unblock` / `btmgmt power on` 全部跳过，hci0 留在 off。修法是 mask 该服务；不是“也许有用先留着”。

### 11.3 Steam 蓝牙页空列表

硬件、驱动、固件、BlueZ 都正常，三个交互点造成误解：

- `bluetoothctl devices` 在两次扫描之间为 0 属正常。
- 不要随手 `systemctl restart bluetooth`，Steam 注册的 agent 不会自动重注册。
- `/var/lib/systemd/rfkill/` 的值语义反直觉：0 表示未屏蔽。

唯一真缺陷是 WCN3990 掉电脉冲，最终用内核补丁按控制器型号跳过。未登录时 Steam 蓝牙页不刷新是客户端设计，不是镜像缺陷。

---

## 12. 系统层、gamescope 与 Steam

### 12.1 系统层残留清理

A/B、RAUC、by-partsets 是 Alioth 模板留下的残留，dipper 非 A/B，全部移除。去 VR 相关配置按 Alioth 经验补齐：SteamVR stub、RUNSTEAM flag、空间音频与麦克风跟踪配置。

Odin 命名也清理：`sm8550-fixpad` 死代码删除，`99-odin.conf` 改为通用名，保留运行 marker。最近一轮又把 gamescope 里的 SM8550/SM8650/AYN/Thor/Retroid/Legacy 设备分支整块移除，只保留 dipper 竖屏路径和通用能力。

### 12.2 竖屏与触控坐标

触摸错位不是驱动问题，而是 gamescope-session 强制横屏加旋转。现在的规则是：

- 设备常量来自 `dipper-overlay/etc/steamos-arm/device.conf`，由 profile 决定。
- `FORM_FACTOR=portrait` 时保持面板原生 W/H，不旋转画面。
- 触摸用 gamescope mode 4 加 identity calibration，避免 pointer emulation 造成 hover-only。
- 横屏设备仍可走 shader rotation；旋转 shader 是否可用要探测，不能假定补丁版 gamescope 一定在。

这条规则被断言钉住：profile 必需键存在，脚本里无机型硬编码。

### 12.3 Steam 常见问题

- NM 后端优先级用 `99-zz` 确保 dipper 后加载。
- Steam bootstrap 更新死循环用版本桩解决，版本值只在 device.conf 写一次。
- “游戏没反应”一度是 Steam Input interstitial 加首次着色器预缓存，不是游戏没启动。
- 电源键短按导致 suspend 循环，先设 `HandlePowerKey=ignore`；后来放行真挂起，但睡眠按钮下的 DSI 重亮稳定性仍未闭环。
- .NET 大块虚拟地址预留被拒，加 `vm.overcommit_memory=1`。
- FEX SIGSEGV 会触发 coredump 卡黑屏，禁用 coredump 只是避免 5 分钟等待，不是修 FEX。

服务收敛原则是：能进内核/DTS 的删除，依赖分区内容或 QMI 时序的保留。最终保留的是协议组件、音频路由、MAC 派生相关内核补丁的配套能力、InputPlumber 和 firstboot。

---

## 13. 输入与游戏兼容

dipper 没有实体手柄按键映射，也没有触摸虚拟手柄。普通游戏可能只有画面和鼠标输入。曾临时验证把 `--default-touch-mode` 改成 1 看点击行为，长期方案是移植 Armada 的触摸虚拟手柄/D-pad，但属于 O0，未启动。

当前头号未解阻塞是 FEX JIT SIGSEGV：x86_64 游戏启动后约 80–110 秒崩溃，opengl3 和 Vulkan 两条路径都崩。下一步应换 FEX 版本/配置或对比 Box64，不要再改 Mesa/Turnip/gamescope。

InputPlumber 方面：使用上游固定版本，deck-uhid 加键盘 target 覆盖触摸 OSK 震动；USB/BT HID 不进 composite，避免被抓取。tarball 自带的其他掌机 composite 配置靠 DT model 匹配，本机不会命中；安装脚本保留运行时清理函数，但这些配置不进仓库。缓存放在 `work/inputplumber`。

---

## 14. 驱动审计与回滚意识

驱动优化审计按用户可感知错误排序，处理了震动 brake-pattern 位宽、锁未初始化、电量计无 `.remove`、面板无 regulator、触摸 IRQ 回滚、GPI 中断标志、Wi-Fi/BT MAC 派生相同等问题。tas2557 的问题是 SDK 移植风格：解析返回值被忽略、异步固件加载未取消、长度校验全线缺失。

审计不是“全部照改”，有三处有意偏离：

1. 保留 `IRQF_EARLY_RESUME`：`dpm_resume_noirq()` 阶段确实存在 IRQ 未恢复窗口；真正危险的是 `IRQF_NO_SUSPEND`，已删。
2. 电量计 IMA 异常不 fail probe：改成重试一次后 warning 继续，避免瞬时状态把电量计整个摘掉。
3. 面板 `unprepare` 仍返回 0：让 DRM 反复重试比吞错误更糟，改为记日志、强制断电、返回 0。

这类“审计建议 vs 最终决策”的记录很重要：它说明项目不是机械修 bug，而是在理解内核子系统行为后做取舍。

---

## 15. 最近一轮收尾清理

- 删除 KONKR OTA 恢复钩子及 install/init 中的调用，保留 dipper 自身日志路径。
- bootdebug 去掉 Legion Y700、FAT/USB hotplug、gofile 上传与 `steamos.screenlog` 分支；dipper 日志留在 `/var/log` 下。
- gamescope-session 去掉 KMS rotation 旗标、双屏 DRM lease、Thor/Pocket DS 背光、Retroid 60Hz、ODIN3、Y700 cmdline 覆盖；保留 profile 驱动的竖屏原生 W/H、触控对齐、`panel-modes --max/--rates` 和旋转 shader 探测。
- gamescope-onready 删除不存在的 `sm8550-*` 用户服务和 KONKR 重试哨兵；保留 PipeWire/WirePlumber 启动与 Steam 环境变量导入。
- InputPlumber 缓存迁到 `work/inputplumber`，修正误导性机型注释；运行时清理函数保留，外部掌机配置不入库。

验证：`bash -n` 语法检查通过；`assert-dipper-overlay.py` 全部通过；目标机型关键字在 gamescope 脚本中无残留；`git diff --check` 无空白错误。

---

## 16. 当前状态

| 项目 | 状态 |
|---|---|
| 顶层目标 | MVP 已完成；完整版未完成 |
| D0–D7 设备层 | 8/8 实质闭环，均有真机或构建级证据 |
| O0 优化 | 未启动 |
| 内核版本 | 7.1.2，源码来自 kernel.org，本地补丁 28 个 |
| 设备层服务 | 大量用户态 workaround 已删除或上移到内核/DTS |
| 音频 | 三个显式 PipeWire 节点，冷启动验证通过；未做音质标定 |
| Wi-Fi | 5G 可用，modem 内核自启；`regulatory.db` 已早期内嵌，监管域由可编辑的 `/etc/steamos-arm/regulatory.conf` 经 NM dispatcher 设置，补丁 0040 去掉 ath10k driver hint 使 phy 域跟随配置，cmdline 不写死国家码；`rmtfs` 时序仍靠加载耗时兜底 |
| 蓝牙 | 常规连接可用；登录界面回连未实现 |
| 游戏 | FEX JIT SIGSEGV 是头号阻塞 |
| 输入 | 无实体按键映射/触摸虚拟手柄，长期方案未做 |

---

## 17. 未完成与风险

1. FEX JIT SIGSEGV：换 FEX 版本/配置或对比 Box64，别再改图形栈。
2. 游戏输入：验证 touch mode，长期移植触摸虚拟手柄/D-pad。
3. 电源键长按关机的真机实测：逻辑已进镜像，未实测。
4. Steam 睡眠按钮在放行真挂起下的 DSI 重亮稳定性。
5. 登录界面蓝牙回连：两个方案均未实施。
6. `rmtfs` 比 MSS 晚起，未做排序修复。
7. TAS2557 音质/音量/增益未标定；音量建议保守。
8. GPU cooling device 注册失败、ath10k key install 超时、GPU 固件早期失败日志等低优先级告警。
9. 待硬件确认：电量计 MEMIF/IMA 是否必要、面板 cmd/video mode、原厂 BT 固件 RF 兼容性、`vddch1-supply` 语义。
10. 发布前重建 boot 镜像：当前产物早于 initramfs 清理。
11. `regulatory.db`：已早期内嵌；补丁 0040 去掉 ath10k 的 EEPROM 监管域 hint，国家码由 `/etc/steamos-arm/regulatory.conf` 经 NM dispatcher 设置。最终镜像冷启动实测：cmdline 无国家码、`COUNTRY=CN`、无 `failed to load regulatory.db`、`iw reg get` 为 global CN / phy 99；带 Wi‑Fi profile 的零写入验证已连接 5GHz `901_5G` 且 ping 8.8.8.8 3/3。全新 userdata 没有保存的 Wi‑Fi profile，需用户重新添加网络。

---

## 18. 修改思路与方法论

这一节是整份汇总最值得保留的部分。

### 18.1 先建立观测通道

调试 shell、串口、可靠的日志路径比单个假设更值钱。触摸排查时，手工 rebind 能十几秒砍掉整类时序假设，前提是设备还连着串口 shell。

### 18.2 把推断写成断言，而不是结论

早期把三处推断写成断言，结果误导后续判断。现在的做法是：推断必须写成待验证问题；验证方式必须能真正失败。配置 fragment 被 `olddefconfig` 丢掉就 build 失败，比 WARN 可靠。

### 18.3 区分“配置打开”和“功能生效”

`CONFIG_U_SERIAL_CONSOLE=y` 只多出一个 configfs 属性，没人写 `console`，ttyGS0 就没有控制台。cpio 没有 `/dev/console`，PID 1 的 stdio 无效。两者都编译期无错，只有真机日志能暴露。

### 18.4 验证要贴近真实路径

`systemctl restart` 会掩盖音频设备切换后的永久无声；`find` 不穿越符号链接会让成功构建被判失败；`fastboot boot` 的 OKAY 不证明内核跳转。结论必须来自真实路径：冷启动、跟随链接、看 USB disconnect 或日志。

### 18.5 对比参考项目前先确认边界

Alioth 是 SM8250，ROCKNIX 面向掌机，Armada 没有 845 机型，xiaomi-mi8-dipper 没有游戏兼容层。盲抄会把别人的硬件事实或用户态 workaround 带进来。

### 18.6 黑屏有多层，不要单点归因

SQE 微码版本、同步时间戳、UI 资源清零、CEF 视图 `0×0`、FEX 崩溃，都表现为“黑屏”。每轮只改一处并保留证据，才不会把不同层的问题混成一个结论。

### 18.7 危险操作要有回路

改 MAC、停 NetworkManager、跑功放测试，都必须留独立恢复回路和 `trap EXIT`，判据用真正反映状态的接口。日志写到持久路径，不写到易失路径。改配置前先备份。

### 18.8 被推翻的结论要保留

自动回退从“不存在”改为“存在但不能当退路”；FW_BUILTIN 从“阶段 1 必需”改为“不需要”；wlanmdsp alias 从“多余”改为“必需”；触摸 GPI 从“加 workaround”改为“恢复原版”；挂起屏蔽加上又撤销。保留旧结论和推翻依据，比只留最终结论更有价值。
