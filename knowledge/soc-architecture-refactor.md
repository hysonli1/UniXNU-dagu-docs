# UniXNU-dagu 高通 SoC 公共底座：四层架构规范（现行）

> **权威定位**：本文是 `UniXNU-dagu/package/` **现行架构的唯一规范**，不再是施工台账。Wave 0–4 施工待办、缺陷审计账本与迁移步骤已全部完成并退出本文（`D-030`）。
> 相关入口：[`repo-placement.md`](repo-placement.md) · [`project-mechanics.md`](project-mechanics.md) · [`bringup-playbook.md`](bringup-playbook.md) · [`syshook-architecture.md`](syshook-architecture.md) · [`../../AGENTS.md`](../../AGENTS.md)

---

## §1 设计哲学

1. **对齐开源 Linux 内核（`refs/dagu/Xiaomi_Kernel_OpenSource/`）的机制精髓，不照搬其框架**：学「机制核心与 SoC/板级数据分离」（`pinctrl-msm` + `pinctrl-kona`、`clk-branch`/`gdsc` + `gcc-kona`、`arm-smmu` + `io-pgtable-arm`、`qcom-geni-se` + 三协议驱动）+「共享硬件单一主权 + 唯一写者」+「显式分级初始化表」+「驱动归属清晰」；**不抄** `device_model` / `kobject` / `regmap` / `EPROBE_DEFER` / 完整 `clk_core` 引用计数树 / 15 种 GDSC flags / `i2c_msg[]` / `spi_master` / 统一 `DaguBus` 基类。
2. **纯逻辑核心 + 函数指针后端注入**：如 `RpmhBackend`、`DaguSpmiV5Bus`、`SysHookKernelOps`。所有公共层必须可在 Mac 宿主机独立单测（链接必带 `-Wl,-adhoc_codesign` 防 `STAT=U` 僵死），内核无关逻辑与内核依赖面彻底切开。
3. **底层静态库强制 0 个静态构造器**：零 `__DATA,__mod_init_func` / `__GLOBAL__sub_I_*`，一律 `.bss` 零初始化 + TAS 原子字节自旋锁（早于 `IOWorkLoop` 可用）。门禁由 `scripts/dagu/macho_gate.py` 与 `scripts/dagu/dagu-cc.py` 强制，无例外。
4. **全仓唯一类型真源**：`package/core/Common/types.h` 双栈类型，内核与 host 单测编同一份头，禁止手写裸 `uint32_t`/`size_t`。
5. **零修改 `../UniXNU/`**：官方框架只读；能力全部经官方原生 `configs/dagu_defconfig` 的 `CONFIG_XNU_EXTRA_LD_ARCHIVES` 与 `board.toml` `[os_overrides]` 交付。

---

## §2 四层目录与单向依赖

### 2.1 硬依赖规则（只允许上层调下层，同层严禁互 `#include`）

- **DAG-1**：`core/Common/` 不依赖任何高通或板级头（换一颗 ARM64 芯片原样复用）。
- **DAG-2**：`soc/Qcom/` 只依赖 `core/Common/`，严禁依赖 `core/Board/` 与 `drivers/`。
- **DAG-3**：`core/Board/` 为纯数据真源表 + 编排，只引用 `core/Common/` 与 `soc/Qcom/` 的类型与位域枚举，不塞任何寄存器序列。
- **DAG-4**：`drivers/*` 只依赖 `core/*` 与 `soc/Qcom/`；同层之间严禁 `../../` 跨包 `#include` 或 `FOREIGN_PROVIDER` 借编。
- **DAG-5**：不在 `soc/Qcom/` 塞任何板级常量；板级常量唯一落点是 `core/Board/` 五张真源表。

### 2.2 现行目录树（19 个模块目录 = 19 个 `.a`）

```text
package/
├── core/                                # Layer 0/2：芯片无关底座 + 板级真源 + Hook 底座
│   ├── Common/        → libCommon.a   types.h / debug/ / hwmonitor/ / init/ / mmio/ / fs/ / bootlog/
│   ├── Board/         → libBoard.a    五张真源表 + DaguBoardInit(L0..L6) + DaguBoardCmds
│   └── OsProfile/     → libSysHook.a  OS 适配/Hook 底座 + PacCompat/OsIdentity/DaguHidStage/OsAbiOffsets + hooks/<os>/*.toml
├── soc/
│   └── Qcom/          → libQcom.a     QcomSocConfig.h + 18 IP（adc/apr/clk/dpu/epss/geni/ipc/iris/pcie/pinctrl/rpmh/scm/slpi/smmu/spmi/tsens/ufs/usb）
├── drivers/           # Layer 3：15 个纯功能/外设驱动，只留器件协议、状态机与 IOKit 胶水
│   ├── Adreno650/ Audio/ Backlight/ Bluetooth/ Buttons/ Display/ KeyStore/
│   ├── Performance/ Power/ Sensors/ Touch/ UfsDisk/ Usb/ Video/ Wifi/
│   └── （各产 lib<Module>.a；Audio/kernel/DaguAudioService.* + 纯用户态 Audio/userland/；
│       Usb→libUsb.a；UfsDisk→libUfsDisk.a；Display→libNativeLegacyDisplay.late.a）
└── _NO_USE/           # 归档：旧三容器 NativeUfs 与旧脚本，不参与构建与门禁
```

**构建接线**：每个模块目录一个 `build.mk`，由 `scripts/dagu/dagu.mk` 显式 `include`（注释即禁用），`scripts/dagu/module.mk` + `scripts/dagu/dagu-cc.py` 负责编译、依赖自动补齐与 Mach-O 门禁。全仓 19 个 `build.mk` 与 19 个 `.a` 一一对应。

### 2.3 公共层内容对照（`soc/Qcom/`）

| 子系统 | 目录 | 单一主权内容 |
|---|---|---|
| RPMh | `soc/Qcom/rpmh/` | cmd-db 单份映射 + 锁内 `used[2]` 软件所有权位图 + max 聚合 |
| SPMI | `soc/Qcom/spmi/` | 共享带锁总线单例 + `ReadBytes` / `ReadStable` 连读一致 |
| 时钟 | `soc/Qcom/clk/` | `KonaClkTable` + 唯一写 `0x52008` + CBCR halt 轮询 + GDSC 开关序 |
| 引脚 | `soc/Qcom/pinctrl/` | 单次映射 + 锁内只改 `ctl[9:0]` 的 RMW（保 `egpio` 高位）+ 192 页槽 |
| 串行引擎 | `soc/Qcom/geni/` | `QcomGeniSe` 公共 SE 核心 + `QcomGeniI2c`/`QcomGeniI2cBus`/`QcomGeniSpi` |
| 安全/加载 | `soc/Qcom/scm/` | 唯一 SIP `smc #0` 入口 + 全局锁 + `QcomMdt`(ELF32/64) + 参数化 `QcomPas` |
| IPC | `soc/Qcom/ipc/` | `QcomSmem` / `QcomSmp2p` / `QcomGlink`（去 APR）/ `QcomQmp` |
| SMMU | `soc/Qcom/smmu/` | `IoSmmuPgtable` 纯 4K LPAE 格式库 + `QcomAppsSmmu` 单例（Adopt/Bypass/Translate） |

---

## §3 8 类共享硬件单一主权红线

任何模块需要这些硬件时**只能调公共层**；公共层之外出现其物理地址即为门禁失败。

| # | 共享硬件 | 唯一归属 | 红线判据 |
|---|---|---|---|
| 1 | **RPMh Active TCS `0x18220000`**（硬件仅 2 槽） | `soc/Qcom/rpmh/` | 全仓唯一「申请槽位」入口；`static_assert(kActiveTcsCount == 2)`；其他模块运行期不得出现该地址 |
| 2 | **SPMI Arbiter v5 `0x0C440000`** | `soc/Qcom/spmi/` | 唯一共享带锁总线单例；EE ownership 双闸门不可拆 |
| 3 | **GCC 投票位 `0x52008`** | `soc/Qcom/clk/` | 全仓唯一写者且只做单调置位（不误清邻居位） |
| 4 | **TLMM `0x0F000000`** | `soc/Qcom/pinctrl/` | 唯一 `qcomTlmmConfig()` 锁内 RMW，禁整字盲写 `ctl` |
| 5 | **GENI SE / I2C / SPI** | `soc/Qcom/geni/` | 全仓仅此一处提供 SE 初始化与 I2C/SPI 事务；禁止再复制协议层 |
| 6 | **SCM / MDT / PAS carveout** | `soc/Qcom/scm/` | 唯一 `smc #0` 入口 + 全局锁；PAS 语义参数化，禁按子系统复制 |
| 7 | **SMEM / SMP2P / GLINK / QMP** | `soc/Qcom/ipc/` | 纯传输层归公共层，上层协议（APR）留 Audio |
| 8 | **Apps SMMU `0x15000000`** | `soc/Qcom/smmu/` | 唯一控制器单例：`Adopt()` 冻结 bootloader 路由 + `AttachBypass` + `CreateTranslateDomain`；禁模块裸写 CB/SMR/S2CR |

---

## §4 启动与命令收口（唯二编排层）

### 4.1 `DaguBoardInit`（`core/Board/DaguBoardInit.{h,cpp}` + `core/Common/init/DaguInitTable.{h,cpp}`）

显式 7 级启动表 `DaguInitTable`（`.bss` 固定 64 槽 + TAS 锁，每项至多执行一次，按 `(level, priority, reg_order)` 严格排序），替代散落在各驱动内的临时 probe 链：

| 级别 | 内容 |
|---|---|
| **L0_CORE** | `DebugUtil` / `hw_mon_init()` |
| **L1_SOC** | RPMh / SPMI / Clk / TLMM / `QcomAppsSmmu::Adopt()` / SCM |
| **L2_STORAGE** | 存储启动，严格早于 GPU 与依赖落盘的模块 |
| **L3_EARLY_SERVICES** | `gpu_bringup` / `video`——必须早于 `launchd` 发布的服务 |
| **L4_PERIPHERALS** | 已验证的冷启动外设序：`keystore` / `backlight` / `usb_debug` / `touch` / `buttons` / `sensors` / `battery` / `audio` / `charging` / `bluetooth` / `wifi` / `power_reset`（12 项） |
| **L5_POST_PERIPH** | 外设后暂存级别（当前无注册项，留作显示 preModLoad/postModLoad 接入点） |
| **L6_LATE_GPU** | `dagu_gpu_late_start`，严格晚于全部 `preModLoad` |

四个对外入口，XNU 侧只认这几个名字：
- `dagu_board_init_run_early()` — L0..L1，`bsd_init()` 早期；
- `dagu_board_init_run_bsd()` — L0..L3，**`bsd_init.c` 内的唯一统一早启入口**（全表 18 项，含 UFS/GPU/Video 早启钩子）；
- `dagu_board_init_run_peripherals()` — L0..L4；
- `dagu_board_init_run_late_gpu()` — L6。

### 4.2 `DaguCmdRegistry`（`core/Common/debug/DaguCmdRegistry.{h,cpp}` + `core/Board/DaguBoardCmds.{h,cpp}`）

外部控制台命令唯一注册与分发面：`dagu_cmd_dispatch()` 统一分发 11 族命令（含 `log.*` / `stats*` / `screen.*` / `reboot*` / `syshook.*` / `usb.*` 等）。**驱动不得再 `weak_import` 别的模块的命令实现**，只向注册表登记自己的族。

### 4.3 `HWMonitor` v3（`core/Common/hwmonitor/`）

无锁值槽（lock-free value slot）观测总线，取代 v2 注册中心：`hw_mon_init()` 在 L0 即可用，`hw_mon_register_value()` 不依赖 `hw_mon_init()`；发布分 `HW_MON_LVL_BASIC` / `HW_MON_LVL_DETAIL` 两级，BASIC 常开零负担。所有驱动只**发布**自己的节点（如 `hook.<name>.status`），不读别人的。

---

## §5 硬红线与不做边界

### 5.1 硬件/内核红线

| ID | 红线 | 守法要点 |
|---|---|---|
| **R1** | Active TCS 仅 2 槽 | 所有调用者必须经 `soc/Qcom/rpmh` 同一把锁 + 锁内 `used[2]` 仲裁 |
| **R2** | MDSS 连续扫屏与背光保活 | 绝不对 UEFI 已建 MDSS SMR/CB 清零或盲写；绝不关断 display 时钟与 WEST GPIO139 HWEN；`Adopt()` 把 bootloader 路由冻结为 `IMMUTABLE` |
| **R3** | GCC `0x52008` 唯一写者 | 仅 `soc/Qcom/clk/` 写它，且所有投票单调置位 |
| **R4** | 早期 TAS 锁早于 `IOWorkLoop` | `DaguMmioLock`/`Rpmh`/`Spmi`/`Clk`/`AppsSmmu` 必须 `.bss` 零初始化即用，禁依赖 `IOLockAlloc` |
| **R5** | EPSS `usable` 过滤不可放宽 | 仅允许 `core_count == maxCores` 的频点行（屏蔽 DCVSH 热降行） |
| **R6** | SPMI 双重写入闸门不可拆 | `ownerEe == EE0 && bus->ee == EE0` + 充电策略层 `FV/ITerm/Ship` 禁写与 ICL/FCC 上限双保险 |

### 5.2 启动时序与构建红线

| ID | 约束 | 依据 |
|---|---|---|
| **A1** | Video 必须早于 `mediaplaybackd`/`videocodecd` 发布 | L3（`bsd_init` 期、早于 `launchd`） |
| **A2** | GPU 必须晚于全部 `preModLoad` | `sKextLock ↔ sStalledClassesLock` AB-BA 死锁教训，L6 末尾 |
| **A3** | SensorHid 必须避开运行时 `preModLoad` | `DaguPowerSource` 留早期 1 slot，`DaguSensorHid` 走 late 串行 |
| **A4** | 存储启动早于 GPU 与依赖落盘模块 | L2 早于 L6 |
| **A5** | L1 SoC 底座早于所有外设与存储 | 避免冷启动未解析 cmd-db 或未冻结 MDSS SMR |
| **A6** | `CONFIG_XNU_EXTRA_LD_ARCHIVES` 官方不验文件存在性 | 由 `scripts/dagu/check-modules.py` 补足门禁 |
| **A7** | Display `build-report.json` 哈希追踪锁 | `scripts/dagu/dagu-gop-display.py` 追踪公共头依赖；改动被追踪头时必须同步重建显示归档 |

### 5.3 明确「不做」

- **不抽** QMP PHY / SoundWire / PCIe RC / DWC3 公共层（实测代码复用 = 0，Linux 内核自身也无共享寄存器表）。
- **不照搬** Linux `device_model` / `kobject` / `regmap` / `EPROBE_DEFER` / 完整 `clk_core` 引用计数树 / `i2c_msg[]` / `spi_master` / 统一 `DaguBus` 基类。
- **不替换**已在稳定工作的官方 `UniXNU/` 组件，不改 `UniXNU/` 任何文件，不替换自研 `Adreno650` 或 `Touch/GeniSpi` 类型体系。

---

## §6 落地状态

- **Wave 0–4 + 四层目录重组已于 2026-12-16~17 全部落地（`D-030` / `D-033` / `D-037`）**，19 个模块目录 = 19 个 `.a`，`check-device.sh` 全绿、完整 ARM64 内核重编 0 错 0 警、真机全子系统验收通过。
- 历史施工细节（逐波写边界、`D1–D9` 缺陷账本、`W0-1`..`W4-3` 任务状态、`U1–U4` 待核项）已随施工完成退出本文，权威记录见 `_work/decisions.md` `D-030` / `D-033` / `D-036` / `D-037` 与 git 历史。
- 本文后续只随**架构契约**变化而更新，不再作为任务台账使用。
