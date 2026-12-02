#!/usr/bin/env python3
"""Static assertions for the dipper device layer overlay."""
from pathlib import Path
import re
import sys

root = Path(sys.argv[1] if len(sys.argv) > 1 else ".")
fails = 0

def check(name, ok, evidence):
    global fails
    print(("PASS  " if ok else "FAIL  ") + name + " — " + evidence)
    if not ok:
        fails += 1

def text(path):
    try:
        return (root / path).read_text(encoding="utf-8")
    except OSError:
        return ""

profile = text("dipper-overlay/etc/steamos-arm/device.conf")
dev = text("dipper-overlay/etc/inputplumber/devices.d/02-xiaomi-dipper.yaml")
keys = text("dipper-overlay/etc/inputplumber/capability_maps.d/dipper_keys.yaml")
rules = text("dipper-overlay/usr/lib/udev/rules.d/70-dipper.rules")
ucm = text("dipper-overlay/usr/share/alsa/ucm2/Xiaomi/dipper/HiFi.conf")
firstboot = text("dipper-overlay/usr/lib/steamos-arm/dipper-firstboot")
pwrconf = text("dipper-overlay/etc/systemd/user/gamescope-session.target.d/99-dipper-powerbuttond.conf")

check("设备 profile 必需键",
      all(k + "=" in profile for k in ("DEVICE_NAME", "FORM_FACTOR", "PANEL_W", "PANEL_H",
                                       "OUTPUT_MM", "UCM_CARD", "AUDIO_CARD", "STEAM_CLIENT_VERSION")),
      "device.conf 提供全部用户态设备常量")
# No assertion on the Steam client version stub: the value tracks whatever
# client the packaged rootfs ships, so pinning a literal here would fail the
# build the moment the rootfs is updated. device.conf keeps the fallback value
# and apply-dipper-devr.sh only writes steam.inf when it is missing or 0.
check("InputPlumber 匹配 DT model", "@DEVICE_NAME@" in dev, "profile 使用 @DEVICE_NAME@ 模板")
check("InputPlumber 音量下源设备", "pm8941_resin" in dev and "phys_path: pm8941_resin/input0" in dev,
      "实际 evdev 名为 pm8941_resin（非 pm8998_resin）")
check("无摇杆/触摸虚拟手柄优化", "joystick" not in dev.lower() and "Touch" not in dev,
      "设备层没有 gamepad 摇杆源或 touch emulation")
check("音量上→Guide", "KEY_VOLUMEUP" in keys and "Guide" in keys, "按键映射含两者")
check("音量下→QuickAccess", "KEY_VOLUMEDOWN" in keys and "QuickAccess" in keys, "按键映射含两者")
check("电源键 udev 标记", "pm8941_pwrkey" in rules and "STEAMOS_POWER_BUTTON" in rules,
      "70-dipper.rules 标记 pm8941_pwrkey")
# libinput 自己从绝对轴认出触屏，尺寸取自 DT 的 touchscreen-size-x/y（实测
# 108x225mm）；恒等校准矩阵就是它的默认值。udev 再设一遍是冗余，而且会让人
# 以为内核/udev 没正确上报。
_rule_lines = [l for l in rules.splitlines() if l.strip() and not l.strip().startswith("#")]
check("触屏不依赖 udev 规则",
      not any("ID_INPUT_TOUCHSCREEN" in l or "LIBINPUT_CALIBRATION_MATRIX" in l
              for l in _rule_lines),
      "分类与尺寸由 libinput + DT 提供，无需 udev 覆盖")
check("udev 不绑定 evdev 名字",
      not any("stmfts" in l for l in _rule_lines),
      "驱动或 compatible 改名后规则会静默失效")
# 三个设备各一个显式节点。不用 ACP 是因为它给一张卡只发一个 device，所有节点
# 都挂在那个 device 下，而 Steam 按 device 列设备 —— 两个输出会合并成一条
# （实测 device.id 都是 47、描述都是 Built-in Audio）。
nodes = text("dipper-overlay/etc/pipewire/pipewire.conf.d/99-dipper-nodes.conf")
check("三个设备各一个节点", nodes.count("factory = adapter") == 3,
      "Steam 只有无 hosting device 的节点才会用 node.name 单独列出")
check("扬声器节点", 'node.name        = "@DEVICE_NAME@ Speaker"' in nodes
      and 'api.alsa.pcm.sink' in nodes, "默认输出")
check("听筒节点", 'node.name        = "@DEVICE_NAME@ Earpiece"' in nodes,
      "与扬声器分开的一条")
check("麦克风节点", 'node.name        = "@DEVICE_NAME@ Microphone"' in nodes
      and 'api.alsa.pcm.source' in nodes, "输入单独一条，不再挂在扬声器的 device 下")
# 卡号不写死 index：hw:CARD=@AUDIO_CARD@,DEV=n 按卡名寻址，探测顺序变了也不会错位。
# 卡名由 device.conf 提供，不同机型只需换 profile，不改通用脚本。
_paths = re.findall(r'api\.alsa\.path\s*=\s*"([^"]+)"', nodes)
check("节点按卡名而非 index 寻址",
      _paths and all(p.startswith("hw:CARD=") for p in _paths),
      f"不依赖 hw:0,N，避免换卡顺序后错位：{_paths}")
# period 不写：PipeWire 自协商，实测落在 q6asm 要求的 480 帧下限（且为其倍数）。
check("不硬编码 period",
      "api.alsa.period-size =" not in nodes and "api.alsa.headroom =" not in nodes,
      "写死 1440 从来不是必需，自协商即落在 480")
# 但 suspend-on-idle 必须写。没有它，来回切换默认 sink 会让上一个 PCM 卡死：
# PipeWire 保持打开、q6asm 不再服务，日志刷
# "snd_pcm_avail after recover: Broken pipe"，直到重启 PipeWire 才恢复。
check("每个节点都 suspend-on-idle",
      nodes.count("node.suspend-on-idle = true") == 3,
      "缺它时来回切设备会让 PCM 卡在 XRUN，之后永久无声")
# format/rate/channels 是真实硬件约束，不是魔数：不写的话 DEV=0 会被协商成
# S24_LE 8ch，后端 AFE 固定 S16LE 2ch，那样没有可用音频（实测过）。
_formats = set(re.findall(r'audio\.format\s*=\s*"([^"]+)"', nodes))
_rates = set(re.findall(r'audio\.rate\s*=\s*(\d+)', nodes))
_channels = set(re.findall(r'audio\.channels\s*=\s*(\d+)', nodes))
check("格式是后端约束而非魔数",
      _formats == {"S16LE"} and _rates == {"48000"} and _channels == {"2"},
      f"不写会被协商成 S24_LE 8ch：format={_formats} rate={_rates} ch={_channels}")
# 默认设备完全由 priority 决定（WirePlumber get_node_ranking）。driver 和
# session 都要写：只写 session 时实测默认落到了听筒。
check("扬声器优先于听筒",
      nodes.count("priority.driver  = 1000") == 2 and "priority.driver  = 100\n" in nodes,
      "driver 与 session 都要写，否则默认设备会漂")
# 节点在 PipeWire 启动时就开 PCM，早于路由就绪会让 pipewire 退出并进入
# start-limit-hit（整机冷启动实测过）。alsaucm 与 drop-in 都是必需的。
ucm_svc = root / "dipper-overlay/usr/lib/systemd/user/dipper-alsa-ucm.service"
check("路由服务在 pipewire 之前",
      ucm_svc.is_file() and "Before=pipewire.service" in ucm_svc.read_text(),
      "节点启动时开 PCM，路由必须先由 alsaucm 打开")
dropin = root / "dipper-overlay/etc/systemd/user/pipewire.service.d/10-dipper-require-ucm.conf"
check("音频服务依赖显式化",
      dropin.is_file() and "Requires=dipper-alsa-ucm.service" in dropin.read_text(),
      "alsaucm 失败时直接不启动，而不是崩溃循环")
alsa_conf = text("dipper-overlay/etc/wireplumber/wireplumber.conf.d/99-dipper-alsa.conf")
check("ACP 不建节点", "device.disabled = true" in alsa_conf,
      "ACP 建的节点会挂在同一 device 下，和显式节点重复且合并显示")
check("UCM 仍让 alsaucm 可用", 'SectionDevice."Speaker"' in ucm,
      "alsaucm 拒绝没有 device 的 UCM，verb 就不会被应用")
check("UCM verb 含全部路由",
      all(k in ucm for k in ("QUAT_MI2S_RX Audio Mixer MultiMedia1",
                            "SLIMBUS_0_RX Audio Mixer MultiMedia2",
                            "RX0 Digital Volume",
                            "MultiMedia3 Mixer SLIMBUS_0_TX")),
      "三路 FE->BE 路由由 alsaucm 在 PipeWire 之前打开")
access_conf = text("dipper-overlay/etc/wireplumber/wireplumber.conf.d/77-dipper-access.conf")
check("音频权限管理器",
      "steamos-default-nospatial" in access_conf and "access.rules" in access_conf,
      "steamos-default 会剥夺 HiFi__Speaker__sink 的 link 权限")
check("无空间音频", "steamos.spatial-node-config" in text(
          "dipper-overlay/etc/wireplumber/wireplumber.conf.d/99-dipper-disable-spatial.conf"),
      "缺 vraudiocompositor.so 会让 wireplumber SIGSEGV")

# WCN3990 Bluetooth 固件不在 overlay 里：crnv21.bin / crbtfw21.tlv 是小米
# 签名产物，不可提交。DT 明确指定 qca/Xiaomi/dipper/ 下这两个文件，
# 由 extract-dipper-firmware.sh 从原厂 bt_firmware 分区提取，
# assert-dipper-firmware.sh 负责校验。overlay 里若又出现同名文件，
# 说明有人把二进制塞回仓库了。
btfw = root / "dipper-overlay/usr/lib/firmware/qca"
for fw in ("crbtfw21.tlv", "crnv21.bin"):
    check(f"WCN3990 BT 固件不进 overlay {fw}", not (btfw / fw).exists(),
          "固件由 extract-dipper-firmware.sh 提供，不应提交到仓库")

pkey = text("dipper-overlay/etc/systemd/logind.conf.d/99-dipper-powerkey.conf")
check("电源键长按关机", "HandlePowerKeyLongPress=poweroff" in pkey,
      "长按走 logind poweroff；短按沿用基础镜像的 HandlePowerKey=ignore，本 drop-in 不再重复声明")

overcommit = text("dipper-overlay/etc/sysctl.d/99-dipper-overcommit.conf")
check("FEX/.NET 虚拟地址预留", "vm.overcommit_memory = 1" in overcommit,
      "允许 .NET 大块虚拟地址预留，避免启动前 SIGABRT")

gs = text("steamos-overlay/usr/lib/steamos/gamescope-session")
check("竖屏触摸坐标由 profile 决定",
      "DEVICE_PROFILE_FILE" in gs and "FORM_FACTOR" in gs and "PORTRAIT=1" in gs
      and "IS_DIPPER" not in gs,
      "gamescope-session 只读 device.conf，无机型硬编码")
check("firstboot 哨兵", "dipper-firstboot-pending" in firstboot and "resize2fs" in firstboot,
      "成功后才删除哨兵")
check("firstboot 只处理 ext4", "findmnt -no FSTYPE" in firstboot and "!= ext4" in firstboot,
      "非 ext4 跳过 resize，便于移植到其他文件系统")

wifi_mod = text("dipper-overlay/usr/lib/modules-load.d/dipper-wifi.conf")
nm_conf = text("dipper-overlay/etc/NetworkManager/conf.d/99-zz-dipper-wifi-backend.conf")
regulatory_conf = text("dipper-overlay/etc/steamos-arm/regulatory.conf")
regulatory_hook = root / "dipper-overlay/etc/NetworkManager/dispatcher.d/99-dipper-regulatory"
check("Wi-Fi 模块加载", all(m in wifi_mod for m in ("qrtr_smd", "ath10k_snoc", "qcom_q6v5_mss")),
      "dipper-wifi.conf 含 qrtr_smd/ath10k_snoc/qcom_q6v5_mss")
# BT HID（键盘/鼠标/手柄）。CONFIG_BT_HIDP=m 但没有设备能从 modalias 触发它，
# 不手动加载的后果是设备配对了、连上了，却不在 /proc/bus/input/devices 里，
# 也产生不了输入。hidp 加载后才会打印 "HIDP socket layer initialized"。
bt_mod = text("dipper-overlay/usr/lib/modules-load.d/dipper-bluetooth.conf")
check("BT HID 模块加载", "hidp" in bt_mod,
      "缺 hidp 时蓝牙键盘/手柄能连接但不产生输入设备")
# 内核自己启动 modem：0038 让 q6v5_mss 支持 qcom,auto-boot，DTS 打开它。
# 实测连续 3 次重启，MSS 在 5.9 s 被内核拉起，wlan0 出现且自动连接。
check("MSS 由内核自启",
      (root / "external-and-mods/kernel-sdm845/patches/0038-remoteproc-q6v5-mss-allow-dt-auto-boot.patch").is_file()
      and "qcom,auto-boot" in text("external-and-mods/kernel-sdm845/dts/sdm845-xiaomi-dipper.dts"),
      "0038 + DTS 属性，内核在 probe 后异步启动 MSS")
for svc in ("qrtr-ns", "rmtfs", "tqftpserv"):
    body = text(f"dipper-overlay/usr/lib/systemd/system/{svc}.service")
    check(f"Wi-Fi 守护服务 {svc}", "WantedBy=multi-user.target" in body,
          f"{svc}.service 可独立启用（不被 oneshot cgroup 回收）")
check("Wi-Fi wpa_supplicant 后端", "wifi.backend=wpa_supplicant" in nm_conf,
      "NetworkManager 使用 wpa_supplicant")
check("监管域配置可编辑",
      bool(re.search(r"^\s*COUNTRY=[A-Z]{2}\s*$", regulatory_conf, re.MULTILINE)),
      "regulatory.conf 提供 ISO alpha2 国家码（默认 CN，可按地区修改）")
regulatory_hook_body = regulatory_hook.read_text(encoding="utf-8") if regulatory_hook.is_file() else ""
check("监管域 dispatcher 可执行",
      regulatory_hook.is_file() and bool(regulatory_hook.stat().st_mode & 0o111),
      "99-dipper-regulatory 随 overlay 安装并保留可执行位")
check("监管域由 dispatcher 设置",
      '/usr/bin/iw reg set "$COUNTRY"' in regulatory_hook_body
      and '"up"' in regulatory_hook_body
      and "connectivity-change" in regulatory_hook_body,
      "Wi-Fi up 与 NM connectivity-change 都执行 iw reg set，不写死地区")
check("无独立监管域服务",
      not (root / "dipper-overlay/usr/lib/systemd/system/dipper-regulatory-reload.service").exists(),
      "只复用 NetworkManager dispatcher，不新增 systemd 服务")
check("ath10k 不提交 EEPROM 监管域 hint",
      (root / "external-and-mods/kernel-sdm845/patches/0040-wifi-ath10k-drop-driver-regulatory-hint.patch").is_file(),
      "0040 去掉 driver hint，避免 phy 域锁死并压过用户 hint")
# Valve 的 set-bluetooth-mac-address.service 在 dipper 上会把蓝牙关死：
# 它从 Deckard EEPROM 读地址（dipper 没有），失败 20 次后 return，
# 而 rfkill unblock / btmgmt power on 写在那之后，永远不执行。
# 那个 btmgmt power off 还会切断与 WiFi 共用的稳压器（l7a/l17a/l25a/l23a）。
devr = text("scripts/apply-dipper-devr.sh")
check("蓝牙 MAC 服务已 mask",
      "set-bluetooth-mac-address.service" in devr,
      "否则开机把 hci0 置为 power off，蓝牙搜不到设备")
check("WiFi MAC 服务已 mask",
      "set-wifi-mac-address.service" in devr,
      "Deckard EEPROM 在 dipper 上不存在")

check("DTS 不再硬编码蓝牙地址",
      not re.search(r"^\s*local-bd-address\s*=",
                    text("external-and-mods/kernel-sdm845/dts/sdm845-xiaomi-dipper.dts"),
                    re.MULTILINE),
      "每台设备地址不同，DT 里不能写死某一台的工厂值")
# Wi-Fi MAC 由驱动从 SoC serial 派生（补丁 0037）。它必须稳定，因为 NM 把
# profile 里的 mac-address 当作"匹配设备的永久地址"；WCN3990 每次开机随机生成
# 永久地址，会导致保存的 profile 全部匹配失败、反复索要密码。
check("ath10k 从 serial 派生 MAC 的补丁",
      (root / "external-and-mods/kernel-sdm845/patches/0037-wifi-ath10k-mac-from-soc-serial.patch").is_file(),
      "0037 让永久地址跨重启稳定")
# Drop-in ordering: must actually carry the Wants= line, and it lives in /etc
# so it is applied after the steamos-overlay's /usr/lib …/99-handheld.conf that
# clears Wants=. Checking str(root) here was a no-op that always passed.
check("电源键 drop-in 内容", "Wants=steamos-powerbuttond.service" in pwrconf,
      "99-dipper-powerbuttond.conf 含 Wants=steamos-powerbuttond.service")
dipper_dropin = root / "dipper-overlay/etc/systemd/user/gamescope-session.target.d/99-dipper-powerbuttond.conf"
check("电源键 drop-in 排序", dipper_dropin.name.startswith("99-"),
      "drop-in 文件名以 99- 开头，晚于默认 unit 配置")

for forbidden in ("FEX", "Turnip", "DXVK", "gamescope --backend"):
    hits = []
    for p in (root / "dipper-overlay").rglob("*"):
        if p.is_file() and "etc/systemd/coredump.conf.d/" not in str(p):
            try:
                if forbidden in p.read_text(encoding="utf-8", errors="ignore"):
                    hits.append(str(p.relative_to(root)))
            except OSError:
                pass
    check(f"设备层无优化：{forbidden}", not hits, "无" if not hits else "出现在 " + ", ".join(hits))

print()
print("全部通过。" if fails == 0 else f"{fails} 条断言失败")
sys.exit(1 if fails else 0)
