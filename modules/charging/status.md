# `dagu` 充电子系统状态（PM8150B SMB5 安全提流 + 软件 JEITA · Wave D-2 快充/USB-PD）

> **当前（2026-12-28 · Wave D-2 主线已收口，新增 R1/R2/R3 长跑取证待处理）**：Stage 1（`3ebce7e` / `512d6ed`）→ Stage 2a（`e4862ea`）→ Stage 2b（`a111466`）→ Stage 3a（`17a867b`）→ Stage 3b（`9cd5dbc` → `02df537`）全部真机验通并本地提交——事件驱动 USB-PD 3.0 Sink/AMS 串行化、非 PPS 默认 Fixed 9V/2A（纯 5V 主机保留 15W）、双 SC8551A 2:1 直充 50/50 均流（默认开启，热机头端 **59.0 W** / 平板端 **53.0 W** / 电池净充 **+42.4 W**；25°C 冷机按原厂阶梯表稳跑 ~44 W）、实时管脚 `masterVbatMv` 窗口守卫 + `ENABLE_CP→PRE_TUNE` 自愈、`DaguBatteryHub` 零延迟唤醒与 `power.cp.*` / OSD / `DaguDiag` / `web-diag` 有符号净功率及输入功率展示闭环完成。**2026-12-27 晚长时实机充电只读取证（`usb-20261227-233636.log`）新发现 R1/R2 两项长跑直充缺陷及 R3 温控抖动观察，已登记于 `§0.4` 待次日确认修复方案（充电代码暂未改动）**。

> 状态：**M5 充电 Step 1（`v59` 只读摸底）+ Step 2（`v60` 提流）均已真机验收（2026-12-10）**——Mac USB-C 口从「广告 3.0 A、实跑 500 mA」提到 `icl=2500/2500/2500/2500 mA` + `fcc=2500 mA`，电池由**持续掉电**翻转为**净充入 `−1305 mA`**。
> **唯一事实源**：代码 `package/drivers/Power/charging/`（`DaguCharging.{h,cpp}` / `DaguChargingCore.h`、`DaguUsbPd.{h,cpp}` / `DaguUsbPdCore.h`、`DaguSc8551.{h,cpp}` / `DaguSc8551Core.h`、`DaguDirectChg.{h,cpp}` / `DaguDirectChgCore.h`、`DaguFastChgProbe.{h,cpp}` / `DaguFastChgProbeCore.h`）、`package/drivers/Power/battery/`（`DaguBatteryHub.*` + `fuel/DaguFuelGauge*` + `source/DaguPowerSource.*`）、公共层 `package/soc/Qcom/spmi/QcomSpmiV5.h`（SPMI PMIC arbiter v5，全树唯一一份）、构建 `package/drivers/Power/build.mk` + `scripts/dagu/module.mk`、控制台 `chg.*`（含 `chg.fastprobe`、`chg.pd`、`chg.cp`）、遥测 `power.cp.*`（`active`/`vbus_mv`/`ibus_ma`/`input_mw`）。本文只记录**策略与红线、验收证据、后续优化**，不重复寄存器细节与代码注释。
> 证据级别沿用 `work-rules.md` §2 四档：`已实测` / `已读取` / `待验证` / `已排除`。Wave D-2 地址/哈希/计数于 2026-12-27 核实。
> **提交状态（2026-12-27 更新）**：Wave D-2 已依次本地提交 `3ebce7e` + `512d6ed`（Stage 1）→ `e4862ea`（Stage 2a）→ `a111466`（Stage 2b）→ `17a867b`（Stage 3a）→ `9cd5dbc`（Stage 3b 均流与 `slave-shed`）→ **`02df537`**（Stage 3b 默认启用、USB-PD 策略/AMS 架构重构、SC8551A 窗口守卫/自愈、`DaguBatteryHub` 可中断快醒、`power.cp.*` 与 `dagu-osd` 收口）；全部为本地提交，未经用户同意不 push。

---

## 0. Wave D-2：67W 双电荷泵快充 & USB-PD 进度

| 阶段 | 范围 | 状态 / 证据 |
|---|---|---|
| **Stage 1a** | `DaguPowerSource` 完整属性审计（OSBoolean/PD contract、迟发布/单次发布、有效电量保真） | ✅ **2026-12-24 真机确认**：充电中状态栏电量百分比自动刷新上升（10% → 35%+），Stage 1a 遗留 UI 检查关闭；代码 `3ebce7e` |
| **Stage 1b–c** | QUPv3 wrap2 `0x52010` clk halt guard + `QcomSpmiV5` 外设 IRQ / slot 锁 + 双 SC8551A / `0x217` 只读探针 | ✅ 已落地（`3ebce7e`，`512d6ed` 加固 wrap2 halt guard / PDPHY `irqApid` / SPMI IRQ slot 锁） |
| **Stage 1d** | `chg.fastprobe` 只读探针：双 SC8551A（SE15/16 `0x66`）+ `pm8150b_pdphy`（PPID `0x217`）+ GPIO 68 | ✅ 已落地 / 加固（`3ebce7e` 引入，`512d6ed` 收口）：严格只读、仅控制台触发，不写 ACC_ENABLE/IRQ_CLEAR/PDC 等快充寄存器 |
| **Stage 2a** | `PM8150B` PDPHY IRQ + 事件驱动 USB-PD 3.0 Sink 协议栈 + 安全 5 V 合约 RX/TX smoke | ✅ **2026-12-24 真机验通**（`e4862ea`）：TYPEC `0x215` attach/detach IRQ + PDPHY `0x217` IRQ + Hard Reset 全量 reopen + `ldoa2` RPMh vote；小米 90W C-to-C（6 PDO）/ 120W A-to-C（Hard Reset 恢复 + 4 PDO）/ Host PC（1 PDO，控制台不中断），57/57 SPMI IRQ、0 spurious、0 错误 |
| **Stage 2b** | 开机默认 `dagu-pd=1` + SMB5 `0x1344` 白名单 + Fixed 9V/PPS 升压 + 5 s keep-alive + `IOPMPowerSource` PD 瓦数上报 | ✅ **2026-12-24 真机验通**（`a111466`）：小米 90W C-to-C 6 PDO；Fixed 9V/2A 18 W（`allow 0x08 -> 0x02`，`pd-hv icl=2000mA fcc=3000mA`）；PPS 8.5V/2A 17 W 持续 22.6 s（`ppsKA=4/0`）；72/72 SPMI IRQ、0 spurious、`tx=13/0`、`rx=26`、0 错误；host 7,201 checks PASS |
| **Stage 3a** | SC8551A 单 Master 2:1 电荷泵直充 + 5 点温控 / JEITA / step-chg / 5 s WDT + SPI 481 风暴防护 | ✅ **2026-12-24 真机验通**（`17a867b`）：小米 90W PPS 验通单泵闭环与 `sensor.adc.conn` 接入 |
| **Stage 3b** | 双 SC8551A 2:1 直充 50/50 均流 + 默认开启 + USB-PD 策略/AMS 串行架构重构 + `power.cp.*` / OSD | ✅ **2026-12-27 真机验通收口**（`9cd5dbc` + `02df537`）：热机 14% SOC 头端 **59.0 W** / 平板端 **53.0 W**（ΔI 11 mA）；最终 `pdarch` 镜像 410/0 PD TX、3× C-to-C 一次拉起零 `HARD_RESET`/零 `cp-no-switch`、交叉 A-to-C 18 W / Mac 15 W 全通；`check-device.sh` 44/44（charging 8,672 / battery 253 / diagd 542 checks） |

- 阶段提交：`3ebce7e`（Stage 1a–c）→ `512d6ed`（Stage 1d）→ `e4862ea`（Stage 2a）→ `a111466`（Stage 2b）→ `17a867b`（Stage 3a）→ `9cd5dbc`（Stage 3b 初版）→ `02df537`（Stage 3b 最终收口）。`57716d9` 为 Safari `WebKit.GPU` 修复中间基线，`bd94919` 为 SMP/SPMI 加固基线。
- 物理口径：满流上限保持当前已验通的 `12000 mA / 6000 mA`（与原厂 `12400 / 6200 mA` 在充电头 `PDO#5 6100 mA` 封顶下仅差 `100 mA` ≈ `0.9 W`），未再改动。

### 0.1 Wave D-2 Stage 2a（`e4862ea`）：事件驱动 USB-PD 3.0 Sink + TYPEC/PDPHY IRQ — ✅ 已实测

- 镜像 `gen/img/boot-waved2-stage2a-typec-irq-20261224-2002.img`（`169,926,656 B`，SHA-256 `90e6d8990937c23db178425b92f98b4b184dae5e8b36a0d9abbe4854afbed675`）；日志 `gen/bootlog/usb-20261224-200835.log`、`gen/bootlog/usb-20261224-201324.log`。
- 代码面：`package/soc/Qcom/spmi/QcomSpmiV5.h` 新增 `qcomSpmiV5WriteBytes()`；`package/drivers/Power/charging/DaguUsbPdCore.h` + `DaguUsbPd.cpp` 落地 TYPEC `0x215` attach/detach IRQ、PDPHY `0x217` IRQ、Hard Reset 全量 reopen 与 `ldoa2` RPMh vote。
- 真机三场景：Xiaomi 90W C-to-C（6 PDO）、Xiaomi 120W A-to-C（经 Hard Reset 恢复并解出 4 PDO）、Host PC USB-C（1 PDO，控制台不中断）；**57/57 SPMI IRQ、0 spurious、0 错误**。
- 关键日志：`rx HARD_RESET; full PHY reopen=1 (#5)` 后重新收到 4 PDO 并 `contract READY`。

### 0.2 Wave D-2 Stage 2b（`a111466`）：9V/PPS 升压 + 5 s keep-alive + PowerSource 上报 — ✅ 已实测

- 镜像 `gen/img/boot-waved2-stage2b-usbpd-elevate-20261224-2039.img`（同尺寸，SHA-256 `305a8c50a6e4ff3b1f108b64ace02d198a7e13e5d4701cecd9b509edf1365f7e`）；日志 `gen/bootlog/usb-20261224-204458.log`、`gen/bootlog/usb-20261224-205515.log`。
- 策略与红线：
  * 开机默认 `dagu-pd=1`（`SAFE_5V`；`dagu-pd=0` 关闭 PD；`dagu-pd-9v=1` 显式选 Fixed 9 V）。
  * SMB5 `USBIN_ADAPTER_ALLOW_OVR (0x1344)` 白名单仅 `{0x01 FORCE_5V, 0x02 FORCE_9V, 0x08 CONTINUOUS}`，拒绝 12 V、`0x00`、多 bit、部分掩码；`CONTINUOUS -> REQUEST -> PS_RDY -> FORCE_9V/FORCE_5V` 精确时序；PPS 保持 `CONTINUOUS` + 每 5 s Keep-Alive REQUEST，连续 2 次失败或 JEITA 热挂起自动回 5 V。
  * 9 V 合约只夹输入 `ICL <= 2000 mA`，电池 `FCC` 保持 `3000 mA`（正常温区）。
  * `DaguBatteryHub -> DaguPowerSource` 发布 `kIOPSFamilyCodeUSBCPD (0xE000400A)` + AdapterInfo `0x400A` + 真实电压/电流/瓦数。
- 真机（Xiaomi 90W C-to-C）：解出 6 PDO（含 `PDO#5 PPS 3600-11000mV 6100mA 67.10W`）；Fixed 9 V/2 A = 18 W，`allow 0x08 -> 0x02`，`chg pd-hv icl=2000mA fcc=3000mA`；PPS 8.5 V/2 A = 17 W 持续 22.6 s，`ppsKA=4/0`（4 次 5 s keep-alive、0 失败）；总 **72/72 SPMI IRQ（0 spurious）、`tx=13/0`、`rx=26`、0 错误**；拔出回 `FORCE_5V`、PC 重插不中断。
- host：**7,201 checks PASS**（charging 5,771 + battery 253 + spmi 1,177），`check-modules.py --check-unixnu-clean` PASS。

### 0.3 Wave D-2 Stage 3a/3b（`17a867b` / `9cd5dbc` / `02df537`）：双 SC8551A 2:1 直充 + USB-PD 架构收口 — ✅ 已实测

- **最终架构**：
  * **双泵默认策略与热/压阶闭环**（`DaguDirectChgCore.h` / `DaguDirectChg.cpp` / `DaguSc8551.*`）：开机默认双 SC8551A 2:1 直充（逃生口 `dagu-cp=0` / `dagu-cp-dual=0`）；200 ms 活跃 PDPM 节拍（空闲 500 ms 且无 PPS 零 I2C，`programPump()` 按需重武装）；`rampingUp` 爬坡期禁卸副泵；`CHG_EN=1` 50 ms 软起轮询；`BUS_OCP (0x08)` 回读掩码 `0xAF`（屏蔽清零前残留的 RO 位 `0x50`）；VBAT 压阶 `4200 / 4450 mV` 对齐 `jeita-step-cfg-dagu.dtsi` 并带 `100 mV` 下行迟滞（`vbatStepBand`）。
  * **USB-PD 策略单一权威与 AMS 串行化**（`DaguUsbPdCore.h` / `DaguUsbPd.cpp`）：将 `cpPpsActive/Volt/Curr`、`dagu_pd_select_cp_pps_pdo()`、`dagu_pd_clamp_cp_pps()` 与 `dagu_pd_sink_build_cp_pps_request()` 收口进 Core FSM；统一入口 `dagu_pd_sink_select_rdo_for_state_ex()` 在直充中收到充电头动态降额 `Source_Capabilities` 时原地重钳位保持 PPS（仅无可用 APDO 时设 `cpPpsDropped=TRUE` 回退基线）。非 PPS PD 默认 `FIXED_MAX 9V/2A (18W)`（`dagu-pd-9v=0` 逃生口，纯 5V 主机保留 `5V/3A = 15W`）。worker 先排空 Type-C/PDPHY 中断再执行命令，`pdWaitUntilReady()` 串行化 `REQUEST → ACCEPT → PS_RDY`，`pdTransmitFrame()` 全失败分支恢复相位并配合 `dagu_pd_sink_abort_pending_request()` + 1.0 s `waitStuckSlices` 看门狗防卡死。
  * **实时管脚 `VBAT` 匹配与零延迟唤醒**（`DaguDirectChgCore.h` / `DaguBatteryHub.cpp`）：`dagu_dc_cp_vbat_mv()` 优先使用 SC8551A 管脚实时 `masterVbatMv`（对齐原厂 `pd_policy_manager_dagu.c`）；`PRE_TUNE` 同时校验 `VBUS_ERRORHI/LO`；`ENABLE_CP` 越窗/报错即关泵退回 `PRE_TUNE` 自愈（受 `DAGU_DC_PRETUNE_RETRY_MAX` 上限保护）。`DaguBatteryHub` 用 `sleepPollInterruptible()`（`assert_wait_timeout` + `gWakePending` + `thread_wakeup`）让 `dagu_battery_set_fast_poll(TRUE)` 立即唤醒刷新 `VBAT`。
  * **电流符号与可观测性**（`DaguFuelGaugeCore.h` / `DaguPowerSource.cpp` / `dagu_osd.mm`）：BQ27Z561 恢复 Apple/SBS「充正放负」原生符号；直充挂起 SMB5 buck 期间保持 `IOPMPowerSource IsCharging=true`；导出 `power.cp.*` 给 `dagu-osd`、`DaguDiag` 与 `web-diag` 展示有符号电池净功率及直充输入功率。
- **三轮真机实测证据**：
  * `boot-waved2-stage3b-rampfix-20261227-1758.img`（`usb-20261227-202234.log`，14% SOC、`Tbatt=33.1°C`）：20 s 拉满 `req=9860mV/6000mA`、`VBUS=8854mV`、`IBUS=5983mA (M=2997/S=2986, ΔI=11mA)`，头端 **59.0 W** / 平板端 **53.0 W** / 电池净充 **+42.4 W（10.11 A）**，`shed=0`，触 `4200 mV` 平滑降 `step1 (4950 mA)`。
  * `boot-waved2-stage3b-polish-20261227-2047.img`（`usb-20261227-205934.log`）：验通小米 A-to-C `Fixed 9V/2A (18W)`、Mac `5V/3A (15W)` 与热重插零 `BUS_OCP` 报错，并抓出动态降额 `HARD_RESET` 与滞后 `VBAT` `cp-no-switch`。
  * **`boot-waved2-stage3b-pdarch-20261227-2118.img`**（SHA-256 `f62482d866cf69a5021314cdbda62ea39b70ececbf557bb5b6c8598436a8edac`，`usb-20261227-213720.log`）：**全通验收**——410 笔 PD TX 零失败/零超时/零拒包/零 AMS 超时；3 次 C-to-C 90W PPS 全部一次拉起零 `HARD_RESET`/零 `cp-no-switch`（ΔI 3–39 mA；25°C 冷机内阻升高在 8.2 A 触 `4200 mV` 按原厂 `jeita-step-cfg-dagu.dtsi` 降 `4950 mA` 稳跑 ~44 W 平板端 / 47.5 W 头端）；交叉插拔 A-to-C 18 W 与 Mac 15 W 正常。
- **物理功率口径澄清**：`PDO#5 11 V × 6.1 A = 67.1 W` 是充电头铭牌及 220V 市电端标称；1S2P + 2:1 电荷泵把平板口 `VBUS` 物理钳在 `2×VBAT + I·R_cp ≈ 8.85–8.95 V`（`<4200 mV` 满流段），因此平板端 `VBUS×IBUS` 物理极值约 **53–54 W**（头端 ~**59–60 W**、市电端 ~**65–66 W**）。

### 0.4 2026-12-27 晚长时实机充电只读取证与待处理项（R1/R2/R3，待次日处理）

- **取证产物与现场复查**（未改充电代码、未执行写命令）：
  * 主日志：`gen/bootlog/usb-20261227-233636.log`（`1,048,577 B` / `7,176` 行，uptime `1187–7699 s`）；首抓切片：`gen/bootlog/charging-extract-usb-20261227-231819.txt`（`184,579 B` / `928` 行，首抓原件在 ~23:30 被外部删除，充电行已按原行号留存）。
  * 23:18–23:59 接 Mac 5V/3A 复查无残留硬件故障：`flt=0`、`wdt=0`、`txFail=0`、`txTmo=0`、`rej=0`、`amsTmo=0`、`spurious=0`、`fuelErr=0`、`pmicErr=0`，两颗 SC8551A `id=0x51` 应答正常（`chg.fastprobe` 仅见 5V 空闲期正常的 `0A=0x20 VBUS_ERRORLO`）。
- **R1（高优先 · 22:14–22:15 复现 9/9 次 / 75 s · 动态降额 caps 致 `HARD_RESET` 循环）**：
  * 现象与链条：双泵起振拉流（`IBUS=1867 mA`，`L941`）后源端发降额 `Source_Capabilities`（`L943`：PDO#3 `15V/1800mA`、PDO#4 `20V/1350mA`、PDO#5 PPS `6100→4850 mA / 53.35 W`、PDO#6 `90→72 W`，`L948`）→ `cp: tune -> exit (why=pps-lost)`（`L950`）→ sink 回 **Fixed 9V/2A**（`allow=0x02` → `contract READY: Fixed pdo#2 9000mV 2000mA`，`L955–956`）→ 源端发 `HARD_RESET`（`L958`，共 9 次 `#10..#27`，对应 9 次降额 `L948/1140/1198/1291/1439/1691/1811/1870/2007`）→ 断链自动重插循环。全程无 `Source_Capabilities dropped CP-PPS` WARN、无 `AMS timeout`。
  * 涉及代码：`DaguUsbPdCore.h:1004-1030,1060-1097,1225-1249`、`DaguUsbPd.cpp:917-1030,1226-1288,1925-1963`、`DaguDirectChg.cpp`。
  * 未确认：降额拍 `gPd.fsm.cpPpsActive` 的真实值及为何未生效；源端为何从 21:35 不降额变为 22:14 拉流即降额。
  * 验收判据：CP 拉流后收到降额 caps 时应出现 `contract READY: PPS pdo#5 …4850mA`，无 `allow=0x02` / `Fixed pdo#2 9000mV` / `HARD_RESET`；`chg.pd` 的 `hr=` 不增、`cpPps=1(xxxxmV/4850mA)`、`IBAT > 4 A`。
- **R2（高优先 · 23:14 26 min 直充末段 · `TUNE` VBUS 过冲致 `slave-hard-fault` 锁 `FAULT_LATCHED`）**：
  * 现象与链条：`cap` 从 `7400 mA` 回升 `9800 mA`（`L5260→L5271`）后 `4.17 s` 内（`6365.02→6369.19 s`）`TUNE` 抬压 `req 9780→10080 mV / 4950 mA`，实测 `VBUS` 由 `9131` 冲至 **`10256 mV`**（超 `deadHi = 2×cpVbat+900 = 9150 mV` 约 `1.1 V`；`PRE_TUNE`/`ENABLE_CP` 有 `deadHi` 守卫，而 `TUNE` 仅在 `vbusErrHi` 时 `−20 mV/拍`，`DaguDirectChgCore.h:1232-1256`）→ master `VBUS_ERRORHI` + `slave-hard-fault`（`L5274–5281`）→ `dagu_sc8551_emergency_stop_all()` 锁 `FAULT_LATCHED`。拔线自动清锁，重插（`L5318–5352`）可正常起振。
  * 涉及代码：`DaguDirectChgCore.h:686-696,733-751,1062-1108,1232-1256`、`DaguSc8551Core.h:463-490`、`DaguSc8551.cpp:715-825`、`DaguDirectChg.cpp:174-190`。
  * 未确认：故障拍具体锁存位（候选 `REG0A CONV_OCP_FLAG/SS_TIMEOUT_FLAG` 或 `REG10/11 BUS_OCP`；`DaguSc8551.cpp:779` 遥测默认仅 `LOG_DEBUG` 未落盘，且 `0x11/0x0E` 读即清）。
  * 次日修复选项：① 为 `TUNE` 补 `deadHi` / `vbusErrHi` 主动降压守卫；② 将硬故障拍 SC8551A 故障寄存器（`REG0A/0B/0D/10/11`）升级为 `LOG_INFO`/`LOG_WARN` 打印。
- **R3（低优先 · 非故障、设计内温控抖动）**：`Tskin` 在 `40.9–41.0°C` 无迟滞触发 5 次 `slave-shed` / 5 次 `reengage`（`L4337–L5135`，`5489–6268 s` 持续 13 min 在 ~22 W ↔ ~31 W 间切换；`DaguDirectChgCore.h:134-136,1173-1212`），次日评估是否增加迟滞。
- **已排除**：热关断（峰值 `Tdie 52.0°C` / `Tbatt 36.2°C` / `Tskin 41.8°C` / `Tconn 34.3°C` / `Tpmic 60.2°C`，均远低于阈值）、看门狗（`wdt=0`、`0B=0x42`）、`BAT_OVP`/`BUS_OVP`/`BUS_OCP`（故障前单泵最大 `~2.53 A`）、SPMI/PD IRQ 故障（`txFail=0, txTmo=0, rej=0, amsTmo=0, spurious=0`）。
- **次日复现抓日志命令**：D-038（`521073d+`）镜像使用 `log.level power d 0x18`（仅 `PD|CP`）或 `log.level power d 0x3f`（全部 power 子通道；旧 `02df537` 镜像为 `log.level core power d`），捕获故障拍 `sc8551:` 寄存器与 `usbpd:` 降额重钳位日志。


---

## 1. Step 1（`v59`）：只读摸底，先回答「瓶颈在哪」（已实测）

Step 1 由 `package/drivers/Power/battery/pmic/DaguPmicPower.*`（原 `package/Sensors/qcom/DaguPmicPower`）的 `sensor.status` 只读镜像充电器，一个 `v59` 镜像采到的事实：

| 项 | 实测值 | 含义 |
|---|---|---|
| `own` | `0/0/0/0` | CHGR `0x210` / DCDC `0x211` / USBIN `0x213` / TYPEC `0x215` 四个外设**全归 AP EE0 所有** ⇒ 本 EE 有写权限，提流在权限上可行 |
| `apsd` | `17/1` | DTC 已完成，协商结果为 **SDP**（标准下行口） |
| `cc` | `3.0 A` | Type-C 口广告能力 3.0 A（Rp 档位） |
| `icl` | `500/500/500/500 mA` | cfg / max / now / aicl 四值一致停在最保守的 SDP 地板 |
| `fcc` | `2000 mA` | 快充电流是 bootloader 留下的值，未被任何人改动 |
| `ovr` / `opt` | `0x00` / `0x03` | ICL_OVERRIDE 未置位（无人接管电流上限）；`opt` 只读镜像，证明未被碰过 |
| `jeita` | `0x00` | **PMIC 自带 JEITA 是关的**，且 iOS 不知道这颗充电器存在 |
| 电池 | `+596 mA`（正=放电） | 插着 Mac 仍在**持续掉电** |

**结论（Step 2 的存在理由）**：端口广告 3.0 A、充电器却只跑 500 mA，因为 APSD 把 Mac 口判成 SDP 后再没人抬过上限——实际只用到线材能力的五分之一。而 `jeita=0x00` 意味着**热保护这一层是空的**：提流必须在同一模块内自带软件 JEITA，不能指望 PMIC。

---

## 2. Step 2（`v60`）：提流 + 软件 JEITA（已实测）

- 镜像：`gen/img/boot-v60-chg-step2-boost-20261210.img`（`169,926,656 B`，SHA-256 `d2f57004b943f6eab127d7f31c302e9a8af1e1f994cd40046488fe0ec660fc98`）；`v59` 摸底镜像为 `gen/img/boot-v59-chg-step1-readonly-20261210.img`（同尺寸，SHA-256 `1f276fbce7af365ab77e962b5eaadf50a5606d6d127c7234721390e2ea0fd67a`）。
- 代码面：`package/drivers/Power/charging/` + 公共 `package/soc/Qcom/spmi/QcomSpmiV5.h`（arbiter 全树共用一份，`DaguCharging.cpp` 自己不再算地址）；host 三套 **329 + 4669 + 93 checks PASS**（`spmi-v5` 329、`charging core` 4669 含 ASan/UBSan 与假 SPMI 端到端、共享 SPMI 消费方 `sensors_hw_test` 93）。

真机验收（Mac USB-C，同一台机、同一份 `chg.status` 只读快照）：

| 项 | `v59`（Step 1） | `v60`（Step 2） |
|---|---|---|
| `icl`（cfg/max/now/aicl） | `500/500/500/500 mA` | **`2500/2500/2500/2500 mA`** |
| `fcc` | `2000 mA` | **`2500 mA`** |
| `ovr`（ICL_OVERRIDE） | `0x00` | **`0x01`**（AP 已接管） |
| 电池净电流 | `+596 mA`（放电） | **`−1305 mA`（充入）**，avg `−1337 mA` |
| 温度区间 | 未判 | `26.6°C`、`zone=normal` |
| 巡检 | 无 | **1 s** SW JEITA 巡检（`100 × 10 ms` hub 心跳） |
| 计数器 | — | `w=5 r=0 e=0`（5 次写全部回读通过、0 拒绝、0 错误） |

- 同一口径下电池电流由 `+596 mA` 变为 `−1305 mA`，跨度约 `1.9 A` ⇒ 提流确实作用在电池端，不只是寄存器读回好看。
- `fcc=2500 mA` 是 `cc=3.0A` 行的策略值（ICL/FCC 同 2500），不是 PMIC 上限。

---

## 3. 安全红线（踩过才写进代码）

1. **只写四个寄存器，多一个都不行**：`0x1340` USBIN_CMD_IL（bit0 = USBIN_SUSPEND）、`0x1342` USBIN_CMD_ICL_OVERRIDE（bit0 = ICL_OVERRIDE）、`0x1370` USBIN_CURRENT_LIMIT_CFG、`0x1061` CHGR_FAST_CHARGE_CURRENT_CFG，全部 **50 mA/LSB**（不是 25 mA——那只是 JEITA CCC 降压寄存器 `0x92/0x93`，本模块不碰）。
2. **绝不写**：`0x1070` CHGR_FLOAT_VOLTAGE_CFG（充电截止电压是电池安全参数，属 bootloader 的 pack 专属设定）、`0x1067/0x1068` ADC_ITERM_UP_THD（终止电流错了要么永不终止、要么早停）、BATIF `0x1240` SHIP_MODE_REG（船运模式必须是操作者的显式动作，绝不能是充电周期的副作用）。**这些在策略层就被拒，不到传输层**。
3. **EE0 校验**：写之前先查 arbiter ownership 表（`cnfg 0x700 + 4*apid` 低 3 位），与 arbiter 自身的判据（`write_ee != ee` ⇒ `-EPERM`）一致；`qcomSpmiV5WriteByte()` 对每个字节再验一次 ⇒ 即便 PPID 解析错，也放不进 FIFO。
4. **3000 mA 硬夹**：ICL/FCC 双轨上限 3000 mA（raw ≤ 60），编码器同样夹。PM8150B 参数表允许更高（`usb_icl` 5 A / `fcc` 8 A）——**正因如此夹在策略层**，不留给寄存器位宽。
5. **软件 JEITA**（`jeita=0x00` 的直接后果）：`≥42.0°C` 或 `≤10.0°C` → 双轨降到 `≤1000 mA`；`≥48.0°C` 或 `≤0.0°C` → suspend（CMD_IL bit0 = 1）；恢复窗口 `3.0..45.0°C` 带迟滞（47°C 不复充、3°C 才复充）；温度不可得或不可信（`-50..150°C` 窗外）→ 走 `1.5 A` 保守行，**绝不猜温度**。
6. **写后回读**：每次写都读回比对，不一致计 `mismatches`（`v60` 为 0）；写序照 Linux `smblib_set_icl_current`——先 ICL cfg、再 override、再 FCC、**最后 unsuspend**。
7. **Stage 2b 增补白名单**：在 Step 2 四寄存器之外仅新增 `0x1344` USBIN_ADAPTER_ALLOW_OVR，且只接受 `{0x01,0x02,0x08}` 单 bit 值（见 §0.2）；不改变本节其它红线。

---

## 4. 命令与门控

| 项 | 值 |
|---|---|
| 引导参数 | D-038（`521073d`）起已收口为单条显式小写十六进制位掩码 `dagu-power=0x7f`（缺省 `0` 关闭/静默，替代旧 `dagu-chg`/`dagu-pd`/`dagu-cp`/`dagu-cp-dual`，详见 `package/drivers/Power/ARCHITECTURE.md`） |
| 节拍 | `dagu_charging_tick()` 由板级 10 ms 心跳驱动，每 `100` tick（1 s）跑一轮；不自己开定时器 |
| 控制台 | `chg.status`（端口档位/温区/上次决策/已编程寄存器/计数器）、`chg.limit <mA>`（双轨临时上限，0 = 清除，夹到 3000 mA 且不超端口行）、`chg.en <0/1>`（立刻挂起/恢复输入）、`chg.apply`（无视寄存器现状整轮重下）、`chg.help` |
| 依赖方向 | 温度经 `dagu_sensor_get_battery_temp_dc()` **弱导入**（无 Sensors 也能链接，缺读数走保守行）；`chg.*` 由 `package/drivers/Usb` 弱导入 |

---

## 5. 后续优化（不阻塞已验收能力）

- **SPMI observer 与 Sensors 合并采样**：现在 `DaguPmicPower`（2 s）与 `chg.*`（1 s）各走一遍 `obsrvr` 通道，偶发 `perr=3` / `errs=8`（读失败计数，UI 无感知）。计划把两侧合并成一次共享采样，既消掉重复读也把 `perr` 归零——与 M1 遗留项「`DaguButtons` 10 ms 与 `DaguPmicPower` 2 s 未共锁」是同一笔账。
- 端口档位表（`cc=3.0A` / `cc=1.5A` / DCP / SDP）已按类别固定，后续可按实测温升与线材再收一格；`chg.limit` 已提供运行期临时上限，不需要重新烧镜像。

---

## 6. 复现与证据索引

```sh
# 决策引擎 + 内核半（-fsyntax-only + 无静态构造函数检查，ASan/UBSan）
sh package/drivers/Power/charging/tests/run-host-tests.sh
# 公共 arbiter v5
sh package/soc/Qcom/{spmi,rpmh}/tests/run-host-tests.sh
# 共享 SPMI 消费方回归
sh package/drivers/Sensors/tests/run-host-tests.sh
```

| 证据 | 位置 |
|---|---|
| Wave D-2 Stage 1 / 只读探针契约 | `UniXNU-dagu@3ebce7e`、`512d6ed`；`package/drivers/Power/charging/DaguFastChgProbe.h` 文件头（Stage 1d 严格只读红线） |
| Stage 1a 状态栏电量自动刷新真机确认 | 用户 2026-12-24 确认（充电中 10% → 35%+）；黄金基线 `57716d9`、镜像 `gen/img/boot-webkit-gpu-mig-clean-20261224-1833.img`（`90fc33ff…`） |
| 策略/白名单/写序的设计理由 | `package/drivers/Power/charging/DaguChargingCore.h` 文件头（含 `v59` 原始读数与「50 mA/LSB 不是 25」的证据链） |
| arbiter v5 事实与写闸门 | `package/soc/Qcom/spmi/QcomSpmiV5.h` |
| 内核半：映射/ownership/一轮 observer pass/`chg.*` | `package/drivers/Power/charging/DaguCharging.cpp` |
| 镜像与哈希 | `gen/img/boot-v59-chg-step1-readonly-20261210.img`、`gen/img/boot-v60-chg-step2-boost-20261210.img` |
| 路线图归口 | [`../../knowledge/dagu-roadmap.md`](../../knowledge/dagu-roadmap.md) §M5 |
| Wave D-2 Stage 2a / 2b 镜像与日志 | `gen/img/boot-waved2-stage2a-typec-irq-20261224-2002.img`（`90e6d899…`）、`gen/img/boot-waved2-stage2b-usbpd-elevate-20261224-2039.img`（`305a8c50…`）；`gen/bootlog/usb-20261224-{200835,201324,204458,205515}.log` |
| Wave D-2 Stage 3a / 3b 镜像与日志 | `UniXNU-dagu@17a867b` / `9cd5dbc` / **`02df537`**；`gen/img/boot-waved2-stage3b-rampfix-20261227-1758.img`、`boot-waved2-stage3b-polish-20261227-2047.img`、`boot-waved2-stage3b-pdarch-20261227-2118.img`（`f62482d8…`）；`gen/bootlog/usb-20261225-010126.log`、`usb-20261227-{202234,205934,213720}.log` |
| Stage 2a–3b 策略、白名单与架构 | `package/drivers/Power/charging/{DaguUsbPdCore.h,DaguDirectChgCore.h,DaguSc8551Core.h,DaguChargingCore.h}`、`package/drivers/Power/battery/DaguBatteryHub.cpp` |
| Stage 3b 最终门禁 | `scripts/check-device.sh` **44/44 PASS**（charging **8,672** + battery **253** + diagd **542** checks）；`DaguDiag` `CoreTests` **494/494 PASS**；`check-modules.py --check-unixnu-clean` PASS |
| 2026-12-27 晚长时充电取证（R1/R2/R3） | `gen/bootlog/usb-20261227-233636.log`、`gen/bootlog/charging-extract-usb-20261227-231819.txt`、`§0.4`（待次日处理，充电代码暂未改） |
