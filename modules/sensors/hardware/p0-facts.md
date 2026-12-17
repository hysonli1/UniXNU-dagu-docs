# M1 P0 硬件与 21H461 ABI 精核事实（S0）

> 状态：**S0 取证完成（2026-12-07）；P0-1..P0-3 已 v11b 验收、P0-4 合成 Motion HID 已 v12h 实机落地（`p`/`ud` 旋转通过），本文件对应事实已按实机回读标 ✅ 实测；90°/270° 横屏已定因为用户态 Metal rotation 拒绝（§4.2），非内核问题**。本文件只记硬件/ABI 事实与实现抓手，不记进度与计划（进度见 [`../design.md`](../design.md)、[`../../../knowledge/dagu-roadmap.md`](../../../knowledge/dagu-roadmap.md) §M1）。
>
> 记号：**✅** = 本仓内可复核（给出行号/符号偏移，任何人能重跑）；**📄** = 来自 Android 下游内核源码行号（源码不在本仓，需按行号回查）；**⚠️** = 推断；**❓** = 未确认，真机再判。
>
> 路径约定：代码/取证路径一律按**仓库根**（`UniXNU-dagu/`）写；md 互链用相对路径。
>
> **2026-12-17 路径迁移（四层 `package/{core,soc,drivers,_NO_USE}`）**：文中路径已换新——`Sensors/*` → `package/drivers/Sensors/*`（Hall/Clamshell 在 `qcom/hall/`、合成 Motion 在 `simulated/motion/`），电量/PMIC/电源上报随供电域拆到 `package/drivers/Power/battery/{fuel,pmic,source}/`；`package/_Qcom/` → `package/soc/Qcom/`（旧单片 `Sm8250Qcom.h` 已删除，TLMM 常量在 `pinctrl/QcomTlmm.h`、GCC 时钟位在 `clk/KonaClkTable.h`、GENI 原语在 `geni/QcomGeniI2c.h`/`QcomGeniI2cBus.cpp`）；`Backlight/`、`Buttons/`、`Touch/` → `package/drivers/*`。文中 `:NNN` 行号为**迁移前旧文件**的行号，引用时按符号名在新文件中检索。

## 0. 取证来源

| 来源 | 路径 | 用途 |
|---|---|---|
| 真机 stock FDT | `.cache/device-dump-20261201/fdt.dts`（41542 行，含 `dagu-sm8250.dtsi` 覆盖后的成品树） | 引脚/总线/PMIC/PPID 事实（✅ 本文件所有 `fdt.dts:NNNN` 均指此文件） |
| 21H461 内核（原厂） | `out/ipsw/21H461/kernelcache.decompressed`（46415872 B） | 导出符号、kext prelink 事实 |
| 21H461 内核（自建） | `out/dagu/ipados-17.7.11-21H461/dagu/kernel/kernel.macho` | 类/方法符号在位证明 |
| 21H461 SDK 头 | `out/dagu/.../tree/.cache/fakeroot/System/Library/Frameworks/Kernel.framework/Versions/A/Headers/IOKit/pwr_mgt/{IOPM.h,RootDomain.h}`、`PrivateHeaders/.../IOPMPrivate.h` | 电源命令位常量 |
| 下游内核驱动 | `bq27z561_fg_dagu.c`、`dual_fuel_gauge_class_dagu.c`、`dagu-pinctrl.dtsi`、`dagu-sm8250.dtsi`（📄，不在本仓） | 寄存器表、1S2P 合成规则、NFC 引脚冲突 |
| 板级公共头 | `package/soc/Qcom/{pinctrl/QcomTlmm.h,clk/KonaClkTable.h,geni/QcomGeniI2c.h}`（原 `package/_Qcom/Sm8250Qcom.h` 已拆分删除）、`package/drivers/Buttons/DaguButtonsCore.h`、`package/soc/Qcom/spmi/DaguSpmiV5.h` | GCC/TLMM/GENI/SPMI 的现成常量与访问原语（✅） |
| v11b 真机验收 | `gen/img/boot-v11b-sensors-p0-20261207-1640.img`（SHA-256 `00717b…5ac026`，`dagu-sensors=7`）+ 实机 `sensor.status` | 本文件所有标 **✅ v11b 实测** 的数值（GENI FW 预载 `on=0x3`、SID 2 APID `30/31/33`、FCC `8857 mAh`、`pull=3` 等）；650 s+ 零回归 |
| v12h 真机验收 | `gen/img/boot-v12h-6g-motion-20261208-0111.img`（SHA-256 `cbbe51…059a5`，`dagu-sensors=15`，`kernel_args` 611 B） | §4 的 Motion HID 实证（`SPU`/`Built-In`/`Unit Exponent -3`/Report ID 5/`0xff15/0x02`）与 6 GiB 内存、`A650BoArena` 归零；415 s 零报错 |

---

## 1. 霍尔翻盖（P0-2）

### 1.1 板上有两对霍尔，别混用

| 用途 | DT 节点（`fdt.dts`） | 引脚 | TLMM 窗口（绝对地址） | 电气/策略 | 证据 |
|---|---|---|---|---|---|
| 保护盖/合盖 | `gpio_keys/hall_key`（`39141-39149`）；键盘盖 MCU `nanosic@4c`（`33065-33076`，`hall_n_pin`） | **GPIO 110** → `EV_SW`(0x05)/`SW_LID`(0x00) | NORTH tile `0x0f96e000` | `GPIO_ACTIVE_LOW`(`gpios` flags=0x01)、`gpio-key,wakeup`、`debounce-interval=<0x0f>`=15 ms | ✅ |
| 保护盖/平板模式 | `gpio_keys/hall_key1`（`39150-39158`）；`nanosic@4c` 的 `hall_s_pin`（`33076`） | **GPIO 121** → `EV_SW`/`SW_TABLET_MODE`(0x01) | NORTH tile `0x0f979000` | 同上（ACTIVE_LOW / wakeup / 15 ms） | ✅ |
| 无线充电盖 | `idtp9418@3b`（`33459-33474`，`hall,int3=33464`、`hall,int4=33465`）+ pinctrl `hall_intr3/4_active/suspend`（`17746-17804`） | **GPIO 136 / 138** | WEST tile `0x0f188000` / `0x0f18a000` | `bias-pull-up` + `input-enable` + `drive-strength=2` | ✅ |

- 地址公式：`0x0f000000 + tile + gpio*0x1000`，tile 常量 `NORTH=0x900000`、`WEST=0x100000`、`SOUTH=0x500000`（`package/soc/Qcom/pinctrl/QcomTlmm.h:63-84`（迁移前行号）✅）。**P0-2 只用 110/121**；136/138 是无线盖/配件检测候选，不做熄屏（合盖熄屏会误判）。
- `nanosic@4c`（NS803 键盘盖 MCU）与 `gpio_keys` 引用**同一对物理霍尔**：MCU 也读 110/121。所以这两个脚只能当输入，任何人都不得驱动。
- 读法：单脚 0x1000 窗口，`CTL(+0x00)` = pull `1:0` / func `5:2` / drive `8:6` / OE `9`；`IO(+0x04)` bit0 = 输入电平（`package/soc/Qcom/pinctrl/QcomTlmm.h:68-95`（迁移前行号）✅，与 `pinctrl-msm` 一致）。ACTIVE_LOW ⇒ 读回 0 = 磁铁在位。

### 1.2 三个必须知道的坑

1. **GPIO 110 与 NFC 共用，且 DT 里没有 hall 的 pinctrl。** `nfc_enable_active`（`fdt.dts:16157-16171`，`pins="gpio83","gpio110"`，`function="gpio"`，`bias-pull-up`）+ `nfc_enable_suspend`（`16172-16186`，`bias-disable`）；对应下游 `dagu-pinctrl.dtsi:28-53`（📄）。`gpio_keys` 的 `pinctrl-0=<0x6a7>` 指向的是 `key_vol_up_default`（`fdt.dts:4290-4298`，只有 `gpio6`），**不含 110/121**。⇒ XNU 侧必须自己把 110/121 配成"裸 GPIO 输入 + pull-up + OE=0"，**绝不能回放 NFC 的 pinctrl**（suspend 组是 `bias-disable`，会把合盖检测悬空；active 组还带上 NFC 供电脚 `gpio83`）。
2. **GPIO 121 在 stock DT 里只出现在 `qupv3_se3_spi_*`（mux `qup3`，`fdt.dts:16524-16556`）**，同样没有 hall pinctrl；`qupv3_se3_i2c`（`i2c@98c000`）挂的是功放 `cs35l41@41`。⇒ 121 的默认 mux 不是 GPIO，XNU 必须显式写 `func=0`。
3. **GPIO 136/138 与 `pri_mi2s_mclk` / `pri_mi2s_sck` 复用**（`fdt.dts:14088-14151`，sleep 组 `bias-pull-down; input-enable`，active 组是 MI2S 输出）。M2 Audio 若启用 PRI MI2S，这两个脚会被抢走，翻盖的无线盖检测需让路或改判据（❓ 到 M2 再定，当前 P0 不依赖它们）。

### 1.3 21H461 上报面（`IOPMrootDomain`）

| 事实 | 值/结论 | 证据 |
|---|---|---|
| 入口 | `virtual IOReturn IOPMrootDomain::receivePowerNotification(UInt32 msg)` | SDK `Headers/IOKit/pwr_mgt/RootDomain.h:185`（✅） |
| 符号在位 | `__ZN14IOPMrootDomain24receivePowerNotificationEj` | 原厂 `kernelcache.decompressed`（偏移 `9931061`）与自建 `kernel.macho`（`_ZN14...Ej`，偏移 `85753086`）都有（✅ 非弱符号、可直接调用） |
| 合盖 | `kIOPMClamshellClosed` = `1<<4` = `0x10` | SDK `IOPM.h:512`（✅） |
| 开盖 | `kIOPMClamshellOpened \| kIOPMSetValue` = `(1<<10)\|(1<<16)` = `0x10400` | `IOPM.h:518` + `PrivateHeaders/.../IOPMPrivate.h:156`（✅）；`1<<16` 是"参数是新状态而非切换"标记 |
| 只在变化时发 | 开机初态若为"开盖"**不发** `kIOPMClamshellOpened`（否则 PM 以为刚开盖；root domain 已默认开盖） | 已落地实现 `package/drivers/Sensors/qcom/hall/DaguLidClamshell.cpp:83-103`（✅） |
| 背光联动 | `VOID dagu_backlight_lid(BOOL closed)`（弱符号，`package/drivers/Backlight/DaguBacklight.cpp` 提供；只投递请求，不直接碰 SE1/SE3） | `DaguLidClamshell.cpp:16-33,74-79`（✅） |
| 实机状态 | ✅ **已实证（v11b，2026-12-07）**：GPIO 110/121 在 NORTH tile 上读回 `pull=3`（`MSM_PULL_UP`）+ OE=0，`sensor.status` 回 `hall v=1 lid=0 tab=0 raw=1/1 ovr=0`；合盖熄屏 / 开盖亮屏 + 背光联动实机 OK | 实机 `sensor.status` 回传 |
| 禁止 | **不要手写 `setProperty("AppleClamshellState")`**：绕过 root domain 的状态机，PM 不认 | — |

### 1.4 唤醒/中断（备用路由，P0 不需要）

`pinctrl@f000000` 的 `irqdomain-map`（`fdt.dts:12045`，父 = PDC phandle `0x75` = `interrupt-controller@b220000`，`fdt.dts:3664-3668`）逐条给出 GPIO 唤醒线；PDC `qcom,pdc-ranges=<0,480,94>,<94,609,31>,<125,63,1>,<126,716,12>` ⇒ 换算 GIC SPI：

| GPIO | PDC pin | GIC SPI | 备注 |
|---|---|---|---|
| 110（合盖） | 95 | **610** | 95 ≥ 94，走第二段 `609+(95-94)` |
| 121（平板模式） | 51 | **531** | 第一段 `480+51` |
| 136 | 62 | 542 | |
| 138 | 64 | 544 | |

- 现在按"3 样本去抖轮询"（10 ms 心跳）实现（`package/drivers/Sensors/qcom/hall/DaguHall.cpp` 已落地，✅）；上面这张表只在需要"休眠中开盖唤醒"时才用（`INTR_CFG/+0x08`、`INTR_STATUS/+0x0C` 就在同一个 0x1000 块内，`package/soc/Qcom/pinctrl/QcomTlmm.h:71-74`（迁移前行号）✅）。

---

## 2. 双 TI BQ27Z561 —— 1S2P 并联包（P0-3）

### 2.1 两颗电量计，各走一条独立 GENI SE

| 实例 | DT 节点（`fdt.dts`） | 总线 / 引擎 | QUP 物理 SE | 时钟表位（`GCC+0x52008`） | 引脚 |
|---|---|---|---|---|---|
| `bq27z561_slave@55` | `qupv3_se0_i2c:i2c@980000`（`32940`），节点 `32957-32966` | **全局 SE0 = wrap0 S0**，`0x980000` | wrap0 core `0x9c0000`（`32862,32868`） | **BIT(10)** = `S0` | GPIO 28/29，mux `qup0`（`15944-16000` 段） |
| `bq27z561_master@55` | `qupv3_se13_i2c:i2c@a94000`（`33677`），节点 `33694-33704` | **全局 SE13 = wrap1 S5**，`0xa94000` | wrap1 core `0xac0000`（`33399,33405`） | **BIT(27)** = `S5`（下游名 `GCC_QUPV3_WRAP1_S5_CLK`） | GPIO 36/37，mux `qup13`（`16864-16896`，active `bias-disable`） |

- **"SE13"是全局 QUP 编号，物理上是 wrap1 的第 5 个 SE**：`0xa80000 + 5*0x4000 = 0xa94000`（✅ 算术自证），所以时钟位是 `S5` 不是 `S13`。同理 `SE9=wrap1 S1 (0xa84000)`、`SE11=wrap1 S3 (0xa8c000)` —— 完整对照见 `package/soc/Qcom/geni/QcomGeniSe.h`（原 `package/_Qcom/Sm8250Qcom.h:23-48` 的 SE 对照表；旧头已删除）（✅）。
- **GENI FW 已由 ABL 预载（✅ v11b 实测，2026-12-07）**：SE0 / SE13 两条引擎的固件在 ABL 阶段就加载完毕，XNU 侧**未**做 GENI FW 加载握手即直接读到有效数据；实机 `sensor.status` 回 `on=0x3`（`DaguFuelSample.gaugesOnline` bit0=master、bit1=slave，两计同时在线）。⇒ 实现只需写 `CGC_CTRL` / `SCL_COUNTERS` / `OUTPUT_CTRL` 等引擎参数与 `FORCE_DEFAULT`，不必复刻 `S_FW_REQ/INIT/DONE` 序列；若日后读到全 0，先按"FW 被复位"排查而不是先怀疑 I2C。
- 两条 SE 都**不**与背光共用：背光是 wrap1 SE1 `0xa84000` + SE3 `0xa8c000`（`package/drivers/Backlight/DualKtz8866.cpp:41` ✅）。
- `0x52008` 的 bit 分配（`package/soc/Qcom/clk/KonaClkTable.h`（原 `Sm8250Qcom.h:13-19,50-57`）✅）：wrap1 `core_2x=18, core=19, m_ahb=20, s_ahb=21, s1=23, s3=25, s5=27`；wrap0 `m_ahb=6, s_ahb=7, core=8, core_2x=9, s0=10, s4=14`。绝对地址 `GCC(0x100000)+0x52008 = 0x152008`。
- 400 kHz：GENI 初始化只在该引擎 `SCL_COUNTERS` 为 0 时才写 `(7<<20)|(10<<10)|24`（`{div=2,high=7,low=10,cycle=24}`），另需 `GENI_CGC_CTRL|=0x7f`、`SE_DMA_GENERAL_CFG|=0xf`、`OUTPUT_CTRL=0x7f`、`FORCE_DEFAULT=1`（`package/drivers/Backlight/DualKtz8866.cpp` + `package/soc/Qcom/geni/QcomGeniI2cBus.cpp`（Wave 1 起 GENI 状态机收口到 SoC 层；旧 `DualKtz8866.cpp:318-331` 序列已上移）✅）。
- BQ 是"1 字节命令 + 2 字节读"，用 `geni_i2c_start_read_bytes(g, cmd, 1, 2)`（`package/soc/Qcom/geni/QcomGeniI2c.h:104`（迁移前行号，`qcom_geni_i2c_start_read_bytes`）✅）；单字节 `start_read` 不够。

### 2.2 内部 PMIC FG 已禁用，别去碰

| 事实 | 值 | 证据 |
|---|---|---|
| PM8150B `qpnp,fg`（`qcom,fg-gen4`） | `status="disabled"`（node `fdt.dts:4753-4760`，`status` 在 `4759`） | ✅ |
| 外部 FG 使能 | `qcom,support-ext-fg;`（`fdt.dts:4646`，在 `qpnp-smb5` 下） | ✅ |
| 双电量计合成节点 | `dual-FuelGauge`（`compatible="xiaomi,dual-FuelGauge"`，`fdt.dts:39386-39394`） | ✅ |
| 电量计禁用脚（下游用，XNU 不驱动） | `fg-master-disable-gpio = <&tlmm 117 0>`、`fg-slave-disable-gpio = <&tlmm 91 0>`（`fdt.dts:39392-39393`，flags=0 ⇒ ACTIVE_HIGH） | ✅（下游行号 `dagu-sm8250.dtsi:826-827`，📄） |
| 单包标称容量 | `bq,charge-full-design = <0x4c4b40>` = **5000000 µAh = 5000 mAh/包** ⇒ 1S2P 标称 **10000 mAh** | ✅（两节点同值）；`bq,recharge-voltage = <0x111c>` = 4380 mV |

> 实现注意：117/91 是"把电量计断电/复位"的脚，Android 用它做掉电重初始化。XNU 侧**只记录不驱动**，否则会把两颗 gauge 打掉。

### 2.3 1S2P 合成规则（`dual_fuel_gauge_class_dagu.c:506-522,696,854`，📄）

| 量 | 规则 | 理由 |
|---|---|---|
| 电压 | `MAX(master, slave)` | 1S 并联，取高压侧；单节上限 ~4.5 V |
| 容量 `RM`/`FCC` | `master + slave` | 2P 并联容量相加（运行时默认 2×4500 = 9000 mAh；标称 2×5000 = 10000 mAh）。**✅ v11b 实测：`8364mAh/8857mAh`（RM 8364 / FCC 8857），FCC 低于 10000 设计值 = 电池老化 + 双计校准差，属正常范围；实现不得把 FCC 硬编成 10000** |
| 电流 | `-(s16)master + -(s16)slave` | 两计都按"放电为正"下发，取负后**负 = 放电** |
| RSOC / 温度 / `TTE`/`TTF` | 取 master（slave 仅备份/交叉校验） | ⚠️ 下游行号未覆盖这三项，实现先按 master，真机比对（见 §5） |

### 2.4 SMBus 寄存器表（`bq27z561_fg_dagu.c:110-131`，📄；全部 16-bit 小端）

| Cmd | 名称 | 单位 / 换算 |
|---|---|---|
| `0x06` | Temperature | 0.1 K；减 `2730`（或 `2731`）→ 0.1 °C |
| `0x08` | Voltage | mV，u16 |
| `0x0A` | Flags | u16 位域 |
| `0x0C` | InstantaneousCurrent | s16，**取负**（负 = 放电） |
| `0x10` | RemainingCapacity | mAh |
| `0x12` | FullChargeCapacity | mAh |
| `0x14` | AverageCurrent | s16，**取负** |
| `0x16` | TimeToEmpty | min |
| `0x18` | TimeToFull | min |
| `0x2A` | CycleCount | 次 |
| `0x2C` | RelativeStateOfCharge | % |
| `0x3C` | DesignCapacity | mAh |

> 结构体已冻结为 `DaguFuelSample`（`package/drivers/Sensors/hub/DaguSensorTypes.h:52-72`（迁移前行号）✅）：`voltageMv`/`currentMa`（有符号）/`tempDeciC`(0.1 °C)/`remMah`/`fccMah`/`designMah`/`cycleCount`/`tteMin`/`ttfMin`/`flagsMaster`/`flagsSlave`/`gaugesOnline`（bit0=master、bit1=slave）。采集层只填原始单位，hub 再格式化。

---

## 3. `qpnp-smb5` SPMI 充电器 + 21H461 `IOPMPowerSource`（P0-3）

### 3.1 PM8150B 在 **SID 2**，PPID 表

SID 对照（`fdt.dts` 里的 `qcom,pmXXXX@N`，N 就是 SID）：`pm8150@0`（`4158`）、`pm8150@1`（`4428`）、**`pm8150b@2` = 充电器/GPIO/FG（`fdt.dts:4435-4437`，`reg=<0x02 0x00>`）**、`pm8150b@3` = PM8150B 的第二个 slave（`4951-4964`，`qcom,pwms@b100` + `qcom,leds@d000`，PWM/LED——**别拿错**）、`pm8150l@4`/`@5`（`5068`/`5229`）、`pm8009@a`/`@b`、`pmxprairie@8`/`@9`。

PPID 编码 = `(SID << 8) | (外设字节地址 >> 8)`（先例 `package/drivers/Buttons/DaguButtonsCore.h:44` ✅：PON 在 `0x800` ⇒ PPID `0x008`）。

| 外设 | DT 节点（`fdt.dts`） | 外设地址 | **PPID** | **APID（✅ v11b 实测）** |
|---|---|---|---|---|
| `chgr` | `qcom,chgr@1000`（`4670`） | `0x1000` | `0x210` | **30** |
| `dcdc` | `qcom,dcdc@1100`（`4676`） | `0x1100` | `0x211` | **31** |
| `batif` | `qcom,batif@1200`（`4682`） | `0x1200` | `0x212` | —（未读） |
| `usbin` | `qcom,usb@1300`（`4688`） | `0x1300` | `0x213` | **33** |
| `dc` | `qcom,dc@1400`（`4694`） | `0x1400` | `0x214` | —（未读） |
| `typec` | `qcom,typec@1500`（`4700`） | `0x1500` | `0x215` | —（未读） |
| `misc` | `qcom,misc@1600`（`4706`） | `0x1600` | `0x216` | —（未读） |

> **SID 2 已实机确认（✅ v11b）**：`sensor.status` 在 PPID `0x210/0x211/0x213` 上按上表 PPID→APID 表查到 `30/31/33` 并读到有效寄存器（`usbin=1 chg=1 full=0 flt=0 st=3 apsd=17/1 qc=0 path=149 jei=0`），证明充电器确实在 `pm8150b@2` 而**不是** `pm8150b@3`（后者是 PWM/LED 的第二个 slave）。

### 3.2 只读通道（复用现成 SPMI v5 observer）

`spmi@c440000`（`fdt.dts:4143-4155`，✅）：`core=0x0C440000`(0x1100)、`chnls=0x0C600000`、`obsrvr=0x0E600000`(0x100000)、`intr=0x0E700000`、`cnfg=0x0C40A000`(0x26000)，`qcom,ee=0`。

- 通道地址 = `obsrvr + 0x10000*ee + 0x80*apid`；APID 由 `core+0x900+4*apid` 的 PPID→APID 表按 `(entry>>8)&0xFFF` 查，`cnfg+0x700+4*apid` 低 3 位给出属主 EE（`package/drivers/Buttons/DaguButtonsCore.h:36-78`、`DaguButtonsRuntime.cpp:100-127` ✅）。
- 一次读 = `cmd=(1<<27) | ((ppid<<8 | reg) << 4)`（opcode `EXT_READL`，byte count 0），轮询 `STATUS`(`+0x08`) bit0=done、bits1..3=错误，数据在 `RDATA0`(`+0x18`)，最多 1000 次 ×1 µs（`DaguButtonsCore.h:64-76` ✅）。

### 3.3 充电状态寄存器位（语义来自下游 smb5，📄；插入态已 v11b 实测）

| 地址 | 位 | 含义 |
|---|---|---|
| `0x213:0x10` | bit4 | USBIN 在位（插上电源） |
| `0x213:0x07` | bit0 / bit1 | APSD 完成 / QC 协商中 |
| `0x213:0x08` | — | APSD 结果（SDP / OCP / CDP / DCP / FLOAT / QC2 / QC3） |
| `0x213:0x09` | — | QC 电压档（5 V / 9 V / 12 V） |
| `0x211:0x0B` | — | power path 状态 |
| `0x210:0x06` | bits2:0 | 充电器状态：1..4 = 充电中；0/5 = 充满/禁止；6/7 = 暂停/禁用 |
| `0x210:0x07` | bit1 | 过压（OV） |
| `0x210:0x0D` | — | JEITA 温度档 |

> 全部"原样上报、不解释"地进 `DaguPmicSample`（`DaguSensorTypes.h:75-87` ✅：`usbinPresent`/`isCharging`/`isFull`/`hasFault`/`chgrStatus`/`apsdStatus`/`apsdResult`/`qcStatus`/`powerPath`/`chgrFault`/`jeitaTemp`），便于真机逐字节比对。
>
> **✅ v11b 实测（普通 5 V 插入充电中，2026-12-07）**：`usbin=1 chg=1 full=0 flt=0 st=3 apsd=17/1 qc=0 path=149 jei=0` —— `st=3` 落在"1..4 = 充电中"区间、`usbin=1` 证明 `0x213:0x10` bit4 语义正确、`apsd=17/1` 给出 APSD 结果码 `17` + 状态 `1`。9 V/12 V 快充与其余 APSD 结果码仍属 §5 U4 待确认项。

### 3.4 21H461 `IOPMPowerSource` ABI

| 事实 | 结论 | 证据 |
|---|---|---|
| 是否在核内 | **是**：`IOPMPowerSource` 直接编进 XNU 内核，不是外部 kext | 自建 `kernel.macho` 内有 `_ZN15IOPMPowerSource*` 共 61 条符号（含 `gMetaClass`/`superClass`/`metaClass`/`updateStatus`/`setExternalConnected`/`setCurrentCapacity`/`setMaxCapacity`/`setVoltage`/`setAmperage`/`setIsCharging`/`setTimeRemaining`/`setCycleCount`/`setAdapterInfo`/`setLocation`/`setAtWarnLevel`/`setAtCriticalLevel`/`adapterInfo`/`legacyIOBatteryInfo`）（✅ 可重跑：按前缀 `_ZN15IOPMPowerSource` 抓 Mach-O 字符串） |
| 与 stock 头一致性 | 对 `xnu-10063.141.1` stock 头逐个方法签名比对 **43/43 全中** ⇒ **不需要自定义 vtable patch**（本项目最大的 ABI 风险点已排除） | S0 比对结论（对比对象是工程里 `xnu-10063.141.1` 头；本仓可复核的旁证见左格符号表） |
| 链接方式 | **正常内核对象，保留自己的 `__DATA,__mod_init_func` 槽**：`DaguPowerSource.cpp` 与其它 TU 一样编译/归档，早期单线程引导时该槽自动跑，完成 `IOPMPowerSource` 子类注册（同 `DaguGpuBringUpService` 的既有做法）。**禁止**剥离该 section 改编 `.late.o`、`--globalize-symbol=__GLOBAL__sub_I_DaguPowerSource.cpp` 后在运行期调 `OSMetaClass::preModLoad()` | ✅ **已根治（v11b 实机）**。v11 正是"剥槽 + 运行期 `preModLoad`"导致死锁：`preModLoad`/`postModLoad` 持 `sStalledClassesLock` 且经 `OSKext::lookupKextWithIdentifier()` 去拿 `sKextLock`，而 `OSKext::load()` 反向持锁 ⇒ AB-BA。构建侧由 `package/drivers/Power/build.mk` + `scripts/dagu/module.mk` 硬校验：`DaguPowerSource.cpp` 走 `CTOR_SRCS`（恰 1 条 `__mod_init_func`），`FORBID_IMPORTS` 禁 `OSMetaClass::preModLoad`/`postModLoad`，其余普通 TU 不得带 `__mod_init_func` 条目或 `__GLOBAL__sub_I_*` 定义（原校验脚本 `scripts/dagu/dagu-sensors.py` 已删除） |
| 挂接 | 继承 `IOPMPowerSource`，`attach(IOService::getPMRootDomain())`；**首次读数有效前 gate 住不 publish**（否则会出现一瞬间 0 %），首读成功再 `registerService(kIOServiceSynchronous)` + `updateStatus()` | 设计约束 |
| 外接电源变化 | `root->receivePowerNotification(kIOPMSetACAdaptorConnected \| (ext ? kIOPMSetValue : 0))`；`kIOPMSetACAdaptorConnected=(1<<18)` | SDK `IOPMPrivate.h:160`（✅） |
| 频率 | 只有**外接电源/充满状态变化**才调 `receivePowerNotification`；电量百分比变化走 `updateStatus()` 刷属性，别每次 poll 都通知 PM | 设计约束 |

---

## 4. 合成 Motion HID（P0-4；✅ v12h 已实机落地 `p`/`ud`；90°/270° 拒因 2026-12-10 已钉死，见 §4.2）

### 4.1 21H461 的 kext/prelink 事实

| 事实 | 结论 | 证据 |
|---|---|---|
| `IOHIDEventDriverSafeBoot.kext` | dagu 的 prelink 根**没有**这个 kext；`(0x20,0x73)` SensorEvent / `(0x20,0x8a)` Orientation 这组 personality 就在它里面 ⇒ 不能靠“发布 `(0x20,0x73)` 让系统自己驱动” | 21H461 `__PRELINK_INFO`（❓ 结论来自 S0 反查；`kernelcache.decompressed` 里存在该 kext 描述，但不在 dagu 的 prelink 根中） |
| 存活路线（✅ 已实机走通） | **自己 owned 的 `IOHIDDevice` 直报**：3 台独立设备（Accel / Gyro / Orientation），`Transport="SPU"`、`Built-In=true` | v12h 实机（✅） |
| `Transport="SPU"` 的由来 | 参考机对这些 HID service 发布的就是 `SPU`（不是 `Virtual`）；HID service 的名字/传输参与 `locationd`、`backboardd` 的服务选择 | `DaguSensorHid.cpp` 注释 + 实机（✅） |
| Accel/Gyro 描述符 | `Unit Exponent = 0x55,0x0d`（**-3**），Logical/Physical 均 `-32768..32767`，即每个 count = 1 mg / 1 mrad 的 int16 | `DaguSensorHid.cpp:146,166`（✅） |
| Orientation 上报面 | **10 字节原生 Report ID 5**：usage page `0xff0c` + usage `0x64..0x6a`（7 项方向标志）+ `0xff00/0x23` Physical collection 包裹 `0xff15/0x02`（64 bit 时间戳） | `DaguSensorHid.cpp:172-246`（✅） |
| 时间戳 | 走**报告内嵌**（`0xff15/0x02` 字段，由 `handleVendorMessageReport()` 消费），不是额外子事件；`ts 0\|1\|2` 可切 0/`mach_absolute_time`/自增 | `DaguSensorHid.cpp:22-24,225`（✅） |
| 内核侧 accept 面 | `IOHIDFamily` 机器码接受 usage page `0x20` 的 `{0x453-0x455,0x457-0x459,0x485-0x487}`，或 vendor `0xff0c` + `{9,10,11}` | 反汇编（📄/❓ 未逐字节复核；实机以 `0xff0c` 路线成功，见 4.2） |
| HID install 陷阱 | `DaguHidInput` 的 `edge::install` 用全局单例 latch `gInstallStarted`；第二个 keyboard-first 的 HID 设备会被 hijack ⇒ motion 三台设备必须走独立 install 路径 | 代码事实（✅ `package/drivers/Touch/DaguHidInput.cpp`，v12h 已按此实现） |

### 4.2 结论与实测边界

**✅ 已成立（v12h，2026-12-08）**
- 零 prelink 改动即可自建 motion 上报面：3 台 `IOHIDDevice`、`SPU`/`Built-In`、Report ID 5 + `0xff15/0x02`；
- 开机默认 `p`（竖屏），`sensor.orient <p|ll|lr|ud|raw X Y Z>` 与 `sensor.motion <on|off|ts 0|1|2>` 实机可切；
- **`p`（0°）与 `ud`（180°）旋转流畅、可交互**——说明重力矢量链路与 iPadOS 旋转消费者已打通。

**⏳ 未成立：90°/270° 横屏——拒因已钉死（2026-12-10，`v51`）**
- `ll`/`lr` **能触发**旋转（`SBRotateScenesWorkspaceTransaction` 在 **`0.09 s`** 内完成），但画面仍竖屏；内核侧（槽 178 `swap_submit` `0xfffffff00578f224`、槽 347 `0xfffffff0057941f8`、槽 296 `validateSwap` `0xfffffff005795bb4`、`surface_fallback`、`A650BoArena`）**一直零报错** ⇒ 不是内核提交/映射问题，也不是 UI-session stall；
- 实机未缓冲 syslog（`PYTHONUNBUFFERED=1`）给出明确拒绝：`backboardd{QuartzCore}[58] <ERROR>: Failed to allocate [740 x 1600] BGRA framebuffer MTLPixelFormatBGRA8Unorm` 与连续 `Failed to allocate [2560 x 1600] ...`；内核 `gpu bo` verbose 证 `pid=58 (backboardd)` 对 `[2560×1600]` 零 `BoAlloc`/`BoImport` ⇒ 请求根本没进内核；
- 用户态拒绝点：`NativeBridgeMetalFrontend.mm:6269-6295` 读 `MTLTextureDescriptor.rotation` → `bridge/NativeMetalTexture.rs:73-75` `if self.rotation != 0 { return Err("texture rotation needs the consumer's coordinate transform") }`（已对打包的 `NativeAdrenoMetal` 二进制 `strings` 确认编入）；`NativeLegacyDisplay.cpp:1939-1953` 也只接受未变换 `1600×2560`（`options==0`）；
- ⇒ 90°/270° 需在**用户态 `AdrenoMetal` 实现旋转渲染目标**（或补 consumer 侧坐标变换），与扫描器/DPU/swap 无关。用户已拍板主线性能优先（M4-A2 `dpu-scanout=2` → M4-B EPSS 调频 → M4-C GPU M6 真中断），横屏专题延后。取证方法见 [`../../display/notes.md`](../../display/notes.md) §2.3。

**⚠️ 勘误（旧假设作废）**
- 旧记录写"`gts7xlwifi` 同 SoC 同 21H461 已实证横屏"——**错**。`UniXNU-gts7xlwifi/README.md:24,29` 原文："rotation currently triggers a GPU-side reset under investigation, so the default holds portrait" ⇒ 参考机**同样只做到竖屏**，dagu 并未比它落后；不要再按"参考机已通"排优先级。另：旧「90°/270° 稳态 = UI-session stall」结论也已作废（2026-12-10 定因为用户态 Metal rotation 拒绝，见 §4.2）。
- `0xff15/1` vs `/2` 的 A/B（旧 §5 U2）已有答案：**报告内嵌 `0xff15/0x02` 可行**，`ts` 三档实机切换无事件风暴。

---

## 5. 未确认项（真机再判，别在 PR 里当结论用）

| 编号 | 待确认 | 判据 |
|---|---|---|
| U1 | slave 的 RSOC/温度/TTE/TTF 是否参与合成（当前先取 master） | ✅ v11b 已能同时读到两计（`on=0x3`）并合成出 `soc=94%` / `28.6C` / `avg=1130mA`；但**尚未逐计打印 raw 值**，slave 与 master 是否一致仍待真机并列对比（对比 Android `dual_fuel_gauge` 日志） |
| U2 | ~~时间戳 `0xff15/1` vs `/2`~~ | ✅ **已解（v12h）**：报告内嵌 `0xff15/0x02` 字段可行；`sensor.motion ts 0\|1\|2` 三档实机切换无事件风暴、`p`/`ud` 旋转正常 |
| U3 | 无线盖 136/138 是否要做配件检测 | 有/无配件的电平差（P0 不做，仅记录） |
| U4 | SPMI 位定义（`0x210:0x06` 状态编码、APSD 结果码） | 已实测基础非快充插入态：`st=3`（充电中）、`apsd=17/1`、`path=149`、`jei=0`、`flt=0`；**9 V/12 V PD 诱骗与 APSD 各结果码仍未逐字节 dump** |
| U5 | GPIO 110 的 NFC 共存是否影响 NFC 功能（XNU 现在不跑 NFC，但别配 OE） | 配置后读回 `CTL`：OE 必须为 0、pull 必须为 up；v11b 实测 110/121 均已置 `pull=3` + OE=0 且翻盖检测正常（❓ 对 NFC 本体影响未验证，XNU 当前不跑 NFC） |
| U6 | `perr=4`：`DaguButtons`（10 ms）与 `DaguPmicPower`（2 s）并发访问 SPMI v5 observer 未共锁 | ✅ v11b 实测 650 s 内偶发 4 次读错、`ferr=0`、UI 无感知；加一把共享轻量锁后应归零（判据：长跑 `perr=0`） |
| U7 | **90°/270° 横屏**（`ll`/`lr` 已能触发旋转、画面不转） | ✅ **已定因（2026-12-10，`v51`）**：不是 UI-session stall——用户态 `AdrenoMetal` 硬拒 `rotation != 0` 的 texture（`bridge/NativeMetalTexture.rs:73-75`），`backboardd` `[2560×1600]` framebuffer `Failed to allocate` 且零 `BoAlloc`/`BoImport`；待办转为「在用户态实现旋转渲染目标」（专题延后），不再需 stackshot |

---

## 6. 与代码的对照（本仓现状）

| 事实块 | 落地文件 | 状态 |
|---|---|---|
| 霍尔引脚/去抖/覆盖 | `package/drivers/Sensors/qcom/hall/DaguHall.{h,cpp}` | ✅ 已落地（3 样本去抖、override 0/1/2） |
| clamshell 上报 | `package/drivers/Sensors/qcom/hall/DaguLidClamshell.{h,cpp}` | ✅ 已落地（只在变化时发、初态开盖不外发、弱符号背光钩子） |
| 冻结样本类型 | `package/drivers/Sensors/hub/DaguSensorTypes.h` | ✅ 已冻结（`DaguHallSample`/`DaguFuelSample`/`DaguPmicSample`/`DaguSensorSnapshot`） |
| GCC/TLMM 常量 | `package/soc/Qcom/pinctrl/QcomTlmm.h` + `package/soc/Qcom/clk/KonaClkTable.h`（原 `package/_Qcom/Sm8250Qcom.h`，已拆分删除） | ✅ |
| GENI I2C 原语 | `package/soc/Qcom/geni/QcomGeniI2c.h`（`qcom_geni_i2c_start_read_bytes`/`_buffer`） | ✅（原 `package/Backlight/GeniI2c.h`，Wave 1 起归 SoC 层） |
| SPMI observer | `package/drivers/Buttons/DaguButtonsCore.h` + `DaguButtonsRuntime.cpp` | ✅（PON/GPIO6 已在用；P0-3 按同法扩 PPID `0x210..0x216`） |
| 双 BQ / SMB5 采集 | `package/drivers/Power/battery/fuel/DaguFuelGauge.*`、`package/drivers/Power/battery/pmic/DaguPmicPower.*` | ✅ 已落地并 **v11b 实机验收**（`on=0x3 soc=94% 4298mV 1135mA avg=1130mA 28.6C 8364mAh/8857mAh cc=390`；`usbin=1 chg=1 full=0 flt=0 st=3 apsd=17/1 qc=0 path=149 jei=0`） |
| `IOPMPowerSource` 上报 | `package/drivers/Power/battery/source/DaguPowerSource.cpp` | ✅ 已落地并 **v11b 实机验收**（`Kext __kernel__ registered class DaguPowerSource.`；状态栏电量与充电图标正常；注册走正常 `__mod_init_func`，§3.4） |
| Hub 分发 / 轮询 / 门控 | `package/drivers/Sensors/hub/DaguSensorHub.*`、`DaguSensorHubProbe.cpp` | ✅ 已落地（v11b `dagu-sensors=7`、`polls=52641 ferr=0 perr=4 ps=1`；v12h 起 `=15` 含 Motion） |
| 合成 Motion HID | `package/drivers/Sensors/simulated/motion/DaguSensorHid.{h,cpp}`、`package/drivers/Sensors/simulated/motion/DaguMotionCore.h` | ✅ **v12h 实机验收**（3 台 `SPU`/`Built-In` 设备、Report ID 5、`p`/`ud` 旋转通过）；90°/270° 拒因见 §5 U7（用户态 Metal rotation，专题延后） |
| Motion 主机单测 | `package/drivers/Sensors/tests/sensors_motion_test.cpp`（+ `run-host-tests.sh`） | ✅ 173 CHECK 全过；`DaguMotionCore.h` 纯头实现，四向重力与 10 字节布局可直接在 host 断言 |

> **当前引导基线（2026-12-10，v51）**：`gen/img/boot-v51-display-vsync60-20261210.img`（`169,926,656 B`，SHA-256 `b437eae0…56e3970`）——`vsync=60` 刷新属性门控 + 250 ms idle watch，`backboardd` 空闲 CPU `31.3%`→`9.6%`；本文件 §4.2 的横屏取证即在该镜像上完成。
> **上一验收基线（2026-12-08，v12h）**：`gen/img/boot-v12h-6g-motion-20261208-0111.img`（169,926,656 B），SHA-256 `cbbe51b4b78cbb0af4a66da7c8caf4ccf09a2035ea68529f21ad7a9142e059a5`，`dagu-sensors=15`，`kernel_args` 611 B，415 s 零报错（6 GiB 内存 + Motion + Display VSYNC 绑定同镜像）。
> 上一基线 v11b（P0-1..P0-3，`dagu-sensors=7`，650 s 零回归，`perr=4`）仍可作为回退参照。
