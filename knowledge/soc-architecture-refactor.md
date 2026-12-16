# UniXNU-dagu 整仓高通 SoC 公共底座解耦重构蓝图与主台账（living）

> **权威定位**：本文档是 `UniXNU-dagu/package/` 整仓架构解耦（Wave 0 → Wave 4）的**跨会话唯一权威规格与任务进度台账**（living document）。  
> **维护纪律**：每完成一个子任务/波次，**就地更新** §0 现状、§2 缺陷状态、§4 台账状态与 §6 变更记录，严禁只在文末追加；重大架构/契约由 Lead 亲自把关并就地修订。  
> 相关入口：[`../index.md`](../index.md) · [`repo-placement.md`](repo-placement.md) · [`project-mechanics.md`](project-mechanics.md) · [`bringup-playbook.md`](bringup-playbook.md) · [`../../AGENTS.md`](../../AGENTS.md)

---

## §0 元信息、备份基线与已拍板决策

- **最后更新**：2026-12-16（v1.7：Wave 0–4 收官后已完成 `HWMonitor` v3 / `SysHook` / 19 目录 GNU Make `dagu.mk` 统一收口并经 `boot-mk-build-20261216-1721.img` 真机全绿验证）
- **当前一句话状态**：**Wave 0 (`ca7559e`) / Wave 1 (`35bd0e8`) / Wave 2 (`25a03dc`) 已全部宿主机与内核全绿收官**（`libDaguCommon.a` 12 `.o` + `libDaguQcom.a` 15 `.o` 独立链接、**23/23 host 单测 PASS**、真实 `kernel.macho` SHA-256 `57c932fe…` 0 错 0 警）；**Wave 0 (`ca7559e`) → Wave 1 (`35bd0e8`) → Wave 2 (`25a03dc`+`59513ab`+`c1c26e0`，刷机节点 1 真机全绿验收) → Wave 3 (`e56416a`) → Wave 4 (`1e3b177`) 整仓四层架构解耦代码、单测、真核编链与双归档全部收官**（`libDaguCommon.a` 14 `.o` + `libDaguQcom.a` 17 `.o` 0 静态构造器、`check-device.sh` **28/28 PASS**、`check-modules` **3,684 强符号 0 重复**、真实 `kernel.macho` SHA-256 `be473de3…` 0w/0e）；**★ 刷机节点 2（`boot-refactor-w34-20261215-2148.img`）已真机全项验收通过**（U4 实证 DPU `ACTLR=0x103` + 新页表零 fault，Video IRIS2 局部 TLBI 零 fault，Audio/BT/Wi-Fi/GPU/Sensors/Charging/RTC/USB MUX/`DaguInitTable`/`DaguCmdRegistry` 全绿）；并顺手清零实机 KLOG 抓到的 1 条 `usb0` `StreamConflict (7)` 边界告警（`UniXNU-dagu@55900d7`，`QcomSmmuBypassReq::keepIfFirmwareBypass` + 81 项单测，`check-device.sh` **28/28 PASS**，修复版镜像归档至 `gen/img/boot-refactor-w34-usbfix-20261215-2345.img`，SHA-256 `48c50f18a47811e927533bf4b6bd9b683ee03590aa4f1de1c579e5d48fb81026`，`verify-boot-artifacts: OK`）。
- **重构前远端安全备份基线**（2026-12-15 已 push 到 `origin/main`）：
  - 设备仓 `UniXNU-dagu`：`7642fb6`（v166 `dagu-diagd`，`git@github.com:lihaisong1/UniXNU-dagu.git`）
  - 文档仓 `_work`：`d7f1bdf`（`git@github.com:lihaisong1/UniXNU-dagu-docs.git`）
  - 官方框架仓 `UniXNU/`：**零修改铁律**（禁止产生任何受跟踪改动）

### 0.1 已拍板核心决策（2026-12-15 用户确认）

| 决策项 | 定案 | 要点 |
|---|---|---|
| **1A 目录归属** | 独立顶层 **`package/_Qcom/`** | 与 `package/Common/`（Layer 0）、`package/Board/dagu/`（Layer 2）并列，对齐开源 Linux `drivers/soc/qcom/` 视角 |
| **2A 启动与命令收口** | 纳入 **Wave 4** | 将 `Display/DaguDisplayGlue.cpp` 的 12 路启动钩子收进显式分级表 `DaguInitTable`（L0–L6），将 `UsbDagu` 命令分发收进 `DaguCmdRegistry` |
| **3A 活文档权威** | 落盘本文件 + Lead 亲自定稿 | 完整记录目录蓝图、审计账本、红线、Wave 0–4 逐项写边界与验收判据，跨会话防遗忘 |
| **4A 验证与刷机节奏** | **选项 A（宿主机逐波全检 + 真机刷 2 次）** | 每波必过「全仓 host 单测 + 真实内核编链 + 独立本地 commit」；**第 1 次真机验证镜像**在 Wave 0+1+2 完成后出，**第 2 次终验镜像**在 Wave 3（Apps SMMU）+ Wave 4 完成后出 |
| **5A 并发与协作纪律** | 子代理单次并发 **≤ 5** | 写代码/编译/单测拆互斥写边界给子代理，架构蓝图与台账由 Lead 亲自撰稿/把关；派发耗时任务后先即时同步用户，不干等阻塞 |

### 0.2 架构设计总原则（参考开源 Linux 内核，但不盲抄重框架）

1. **对齐开源 Linux 内核（`refs/dagu/Xiaomi_Kernel_OpenSource/`）的 4 条精髓**：
   - **机制核心与 SoC/板级数据分离**（`pinctrl-msm` + `pinctrl-kona`、`clk-branch`/`gdsc` + `gcc-kona`、`arm-smmu` + `io-pgtable-arm`、`qcom-geni-se` + 三协议驱动、`qcom_scm-64` + `mdt_loader`）；
   - **共享硬件单一主权 + 唯一写者 + 影子状态表**（Apps SMMU `handoff_cbs`、RPMh 软件位图 `used[2]`、GCC `0x52008` 唯一写者、SPMI 共享锁、SCM 全局互斥）；
   - **显式分级初始化表**（对标 Linux `initcall` L0–L6）；
   - **驱动归属清晰**（`common/` = 换一颗 ARM64 芯片也能原样复用；`qcom/` = 高通私有硬件/协议；`board/dagu/` = 本板连线/地址/引脚真源表）。
2. **延续本仓已验证成功的 XNU 轻量化范式**（已在 `DaguRpmh`、`DaguSpmiV5`、`common/monitor` 实证领先官方 `sheng`）：
   - 全仓统一 `package/Common/types.h` 双栈类型（内核与 host 单测编同一份头，不手写裸 `uint32_t`/`size_t`）；
   - 纯逻辑核心 + 函数指针后端注入（如 `RpmhBackend`、`DaguSpmiV5Bus`），所有公共层必须支持 Mac 宿主机独立单测（链接必带 `-Wl,-adhoc_codesign` 防 `STAT=U` 僵死）；
   - 底层静态库强制 **0 个静态构造器**（零 `__mod_init_func` / `__GLOBAL__sub_I_`），使用 `.bss` 零初始化与 TAS 原子字节自旋锁（早于 `IOWorkLoop` 可用）；
   - 通过官方原生支持的 `configs/dagu_defconfig` `CONFIG_XNU_EXTRA_LD_ARCHIVES`（`UniXNU/scripts/build-xnu-4k-baseline.sh:793`）把 `libDaguCommon.a` / `libDaguQcom.a` 提为一等公民静态库，**零修改 `UniXNU/`**。

---

## §1 4 层单向依赖（DAG）与目标目录蓝图

### 1.1 四层硬依赖规则（只允许上层调下层，同层严禁互 `#include`）

- **DAG-1**：`Layer 0 (package/Common/)` 不依赖任何高通或板级头；
- **DAG-2**：`Layer 1 (package/_Qcom/)` 只依赖 `Layer 0`，严禁依赖 `Layer 2/3`；
- **DAG-3**：`Layer 2 (package/Board/dagu/)` 为纯数据真源表，只引用 `Layer 0/1` 的类型与位域枚举；
- **DAG-4**：`Layer 3` 各功能/外设驱动只能依赖 `Layer 0/1/2`，同层之间严禁 `../../` 跨包 `#include` 或 `FOREIGN_PROVIDER` 借编；
- **DAG-5**：官方 `UniXNU/` 零修改；不在 `package/_Qcom/` 塞入任何板级常量；
- **DAG-6**：`libDaguCommon.a` 与 `libDaguQcom.a` 为一等公民归档，去掉 GPU/Video 等任意可选模块后底层库仍能独立编链通过。

### 1.2 目标目录树

```text
UniXNU-dagu/package/
├── common/                        [Layer 0: 芯片无关底座 → libDaguCommon.a 一等公民]
│   ├── types.h                    # 全仓唯一类型真源
│   ├── mmio/                      # [W0-2] DaguMmio.{h,cpp}（统一映射/屏障/锁内RMW/轮询）
│   ├── DebugUtil/                 # DebugUtil v2 / DebugTrace v2 / DebugConsole + [W4-3] DaguCmdRegistry
│   ├── monitor/                   # DaguMonitor v2.1 注册中心 / KlogRing / Sysctl / HUD
│   ├── bootlog/                   # BootLog 持久化
│   ├── fs/                        # [W2-2] 平迁 DaguFatFs.{h,c} + DaguFirmware.h（统一固件读取契约）
│   ├── init/                      # [W4-2] DaguInitTable.{h,cpp}（显式 L0–L6 分级启动表）
│   └── gate/                      # [W0-1] macho_gate.py（13 个构建脚本共用 Mach-O 门禁）
│
├── qcom/                          [Layer 1: SM8250 SoC 公共子系统 → libDaguQcom.a 一等公民]
│   ├── rpmh/                      # [W1-1] DaguRpmh.{h,cpp}（cmd-db + 软件位图 used[2] + max 聚合）
│   ├── spmi/                      # [W1-2] DaguSpmiV5.{h,cpp}（共享锁回调 + ReadBytes + ReadStable）
│   ├── clk/                       # [W1-3] QcomClk.{h,cpp} + KonaClkTable.h（唯一写 0x52008 + CBCR + GDSC）
│   ├── pinctrl/                   # [W1-3] QcomTlmm.{h,cpp}（单次映射 + 锁内 RMW + 统一 pull/drive 枚举）
│   ├── geni/                      # [W1-4] QcomGeniSe.{h,c} + QcomGeniI2c.{h,c} + QcomGeniI2cBus.h + QcomGeniSpi.{h,c}
│   ├── scm/                       # [W2-1] QcomScm.{h,cpp} + QcomMdt.{h,c}(32/64) + QcomPas.{h,cpp}(4策略参数化)
│   ├── ipc/                       # [W2-2] 平迁 QcomSmem / QcomSmp2p / QcomGlink(去APR) / QcomQmp
│   ├── smmu/                      # [W3-1] IoSmmuPgtable.{h,cpp} + [W3-2] QcomAppsSmmu.{h,cpp}(Adopt+Bypass+Translate)
│   └── tests/                     # 每子系统独立 host 单测（假寄存器后端 + 0 静态构造器门禁）
│
├── board/                         [Layer 2: 板级硬件真源（等价 dagu-sm8250.dtsi）]
│   └── dagu/                      # [W4-1] 纯数据表
│       ├── DaguPinMap.h           # 全板 TLMM 引脚表（触控/背光/霍尔/TDM功放/BT/Wi-Fi）
│       ├── DaguBusMap.h           # 全板 QUPv3 SE 基址、GCC 投票位、I2C/SPI 从机地址
│       ├── DaguSmmuMap.h          # 全板 Apps SMMU SID/Mask/ACTLR/Bypass-or-Translate 规划表
│       ├── DaguPasMap.h           # PAS 1(ADSP)/9(IRIS2)/13(ZAP) carveout 与加载策略表
│       └── DaguPowerMap.h         # RPMh 轨名、SPMI SID/PPID、保留内存区间
│
└── [Layer 3: 13 个纯功能与外设驱动 — 只留器件协议、状态机与 IOKit 胶水]
```

### 1.3 Layer 3 的 13 个驱动瘦身目标（逐一核实）

| # | 模块 | 瘦身后保留职责 | 下沉到公共层 |
|---|---|---|---|
| 1 | `package/Adreno650/` | 保持既有 5 块结构（`include`/`services`/`kernel`/`diag`/`tests`）；**独立 GPU SMMU (`0x03da0000`) 控制器与多 VM/ASID/2MiB 逻辑留本包** | `IoSmmuPgtable` 纯格式层（通过 3 hook 接入）→ `qcom/smmu/`；ZAP PAS 13 → `qcom/scm/`；GCC/GDSC → `qcom/clk/`；清掉 8 个死 `ArmSmmu4K*.c` |
| 2 | `package/Display/` | 纯 GOP/DPU 显示呈现、VSYNC 与 `IOMobileFramebuffer` 胶水 | `DaguDisplayGlue.cpp` 中 12 路非显示启动钩子 → `common/init/DaguInitTable`（W4-2）；整理 A7 哈希追踪 |
| 3 | `package/Media/Video/` | IRIS2 HFI 协议、多会话管理、SPS 准入、`AppleD5500` + `VtParavirt` 服务层 | Venus SMMU（`0x2100/0x400`）→ `qcom/smmu/`（去每帧全局 `TLBIALLNSNH`）；PAS 9 → `qcom/scm/`；时钟/GDSC → `qcom/clk/`；`dagu_mon_init` 移回 L0 |
| 4 | `package/Media/Audio/` | CS35L41 功放、WCD938x SoundWire、Q6APR/AFE/ADM/ASM 协议与 Audio HAL | `QcomSmem`/`Smp2p`/`Glink`(去APR)/`Qmp` → `qcom/ipc/`；`QcomMdt`/`QcomScm`/PAS 1 → `qcom/scm/`；`DaguFatFs` → `common/fs/`；ADSP SMMU (`0x1801`) → `qcom/smmu/`；功放 I2C → `qcom/geni/`；删重复 cmd-db |
| 5 | `package/NativeUfs-dagu/` | UFS 3.1 控制器、QMP/SCSI 队列、`SHNGROOT` 卷发布与异步 I/O worker（无 SCM） | UFS (`0x0E0`) + DPU (`0x0820`) 两路 Apps SMMU 接管 → `qcom/smmu/`（补 DPU `ACTLR=0x103`、删 `l1[0]=self`、改 36-bit `TTBCR2`）；GCC UFS → `qcom/clk/` |
| 6 | `package/Wifi/` | QCA6390 PCIe0 RC、QMP PHY 99 步序列、MHI/BHIe、ath11k 与 `IO80211` 栈 | PCIe SMMU (`0x1C01`) → `qcom/smmu/`；GCC `0x52008`/GDSC → `qcom/clk/`；TLMM → `qcom/pinctrl/` |
| 7 | `package/Bluetooth/` | QCA6390 UART 协议（`S_CMD`/H4/IBS）、Skywalk 与 BlueTool 用户态 | **删私有 RPMh（抢 TCS 1）→ 接入 `qcom/rpmh/`**；GCC `0x52008` → `qcom/clk/`；TLMM → `qcom/pinctrl/`；GENI SE 公共寄存器/初始化 → `qcom/geni/` |
| 8 | `package/Touch/` | 奇景 Himax **`HX83121A`** 触控协议（`Hx83121.c`）与 `IOHIDDevice`（**Wrap0 SE4 `0x00990000`**） | `GeniSpi` → `qcom/geni/`；TLMM → `qcom/pinctrl/`（**修 `DAGU_TOUCH_PULL_UP 2u→3u`**）；参考官方 `QcomGeniSpi/Test/geni-spi.c` 补齐 host 寄存器仿真单测 |
| 9 | `package/Backlight/` | 双 KTZ8866 亮度曲线与 `AppleARMBacklight` 胶水（Wrap1 SE1/SE3） | **`GeniI2c.{h,c}` 整体迁出到 `qcom/geni/`**，彻底消灭 `../../../Backlight/` 与 `FOREIGN_PROVIDER` |
| 10 | `package/Buttons/` | 音量/电源按键事件解码与去抖 | 删私有 SPMI 实现 → 接入共享带锁 `qcom/spmi/`；TLMM → `qcom/pinctrl/`；补 host 单测 |
| 11 | `package/Sensors/` | 霍尔翻盖 (`DaguHall`) + 双 BQ27Z561 电量计 (`DaguFuelGauge`) + SMB5 PMIC (`DaguPmicPower`) + Motion HID | `DaguPmicPower` 删私有 SPMI → `qcom/spmi/`；`DaguFuelGauge` → `qcom/geni/` + `qcom/clk/`；`DaguHall` → `qcom/pinctrl/` |
| 12 | `package/Power/` | EPSS CPU 调频、SMB5 充电状态机/JEITA、PM8150 RTC、PSCI 1.1 重启/关机 | SPMI 全部走共享带锁 `qcom/spmi/`（RTC 吸收 `bc_read_stable`）；MMIO → `common/mmio/` |
| 13 | `package/UsbDagu/` | DWC3 USB、HS/femto PHY、CDC-ACM 串口、`usbmux` 与本地命令实现 | USB SMMU (`0x00`) → `qcom/smmu/BypassDomain`；删每传输 map 一页的私有 SPMI → `qcom/spmi/`；十几个 `weak_import` 命令分发 → `DaguCmdRegistry` |

### 1.4 开源 Linux 内核真实参考路径（`refs/dagu/Xiaomi_Kernel_OpenSource/`）

| 本仓目标模块 | 开源 Linux 内核实际路径 | 借鉴边界（学什么 / 不学什么） |
|---|---|---|
| `common/mmio/` | `arch/arm64/include/asm/io.h`、`include/linux/io.h` | 学 `readl/writel` + 屏障语义；不抄 `ioremap` 复杂管理 |
| `common/init/` | `include/linux/init.h`（`core..late_initcall`） | 学显式分层顺序表；不抄 `__init` 段回收与 `EPROBE_DEFER` |
| `qcom/rpmh/` | `drivers/soc/qcom/{cmd-db.c, rpmh.c, rpmh-rsc.c}` | 学锁内软件所有权位图 `used[2]`（`rpmh-rsc.c:126-129`）+ `CONTROL.TRIGGER` 判据；保留我们已领先的 `DaguRpmh` 租约与 max 聚合 |
| `qcom/spmi/` | `drivers/spmi/spmi-pmic-arb.c` | 学 EE ownership 写入硬门禁（`:1008-1012`）与单写者互斥 + `sheng/BoardClock.h:79-92` `bc_read_stable` |
| `qcom/clk/` | `drivers/clk/qcom/{clk-branch.c, gdsc.c, gcc-kona.c, videocc-kona.c, gpucc-kona.c}` | 学 `clk-branch` halt 轮询与 `gdsc` 开关序；**不抄** `clk_core` refcount 树与 15 种 GDSC flags |
| `qcom/pinctrl/` | `drivers/pinctrl/qcom/{pinctrl-msm.c, pinctrl-kona.c}` | 学 `pinctrl-msm.c:178-189` 锁内 `ctl` RMW（保护高位 `egpio`）与 `kona` 三 Tile 偏移；**不抄** pinctrl 框架 |
| `qcom/geni/` | `drivers/platform/msm/qcom-geni-se.c` + `include/linux/qcom-geni-se.h` + `drivers/{i2c/busses/i2c-qcom-geni.c, spi/spi-geni-qcom.c, tty/serial/msm_geni_serial.c}` | 1:1 学 `qcom-geni-se` 边界（~120 行公共 SE 核心：初始化/FIFO/packing/cancel-abort），外加 ~80 行轻量 I2C/SPI 同步事务层；**不抄** `i2c_msg[]`/`spi_master`/统一 `DaguBus` 基类 |
| `qcom/scm/` | `drivers/firmware/{qcom_scm.c, qcom_scm-64.c}` + `drivers/soc/qcom/mdt_loader.c` | 学全局 `qcom_scm_lock`（`qcom_scm-64.c:128`）、线程态 `msleep(30)` EBUSY 退避与 `mdt_loader` 解析；参数化 4 项 PAS 语义确保无损合一 |
| `qcom/ipc/` | `drivers/soc/qcom/{smem.c, smp2p.c, qmp.c}` + `drivers/rpmsg/qcom_glink_*.c` | 学纯传输层与上层协议（APR）分离；采用“每边缘独立实例”轻量扩展 |
| `qcom/smmu/` | `drivers/iommu/{arm-smmu.c, io-pgtable-arm.c}` | 学「格式库 + 控制器单例 + `handoff_cbs` 保留 bootloader SMR + `(a^b)&~(ma|mb)` 冲突检测 + 局部 `TLBIASID`」；结合 `sheng/SmmuBypass.h` 与 `ArmSmmu4K` `poisoned_`/`Audit` 不变式 |
| `board/dagu/` | `refs/dagu/kernel_devicetree/`（`xiaomi/dagu-sm8250.dtsi`、`kona*.dtsi`）+ 实机 `fdt.dts` | 等价 Device Tree 的板级静态硬件真源表 |

---

## §2 审计实锤缺陷与耦合账本（D1–D9，基线 `7642fb6`）

> 状态取值：`待销项` → `进行中` → `已销项` → `已归档`（附理由）。

### D1 — Apps SMMU (`0x15000000`)：6 个无锁独立写者、策略打架、每帧全刷与 DPU 偏差

| # | 落点（实证 `文件:行`） | 实锤问题 | 归属 | 状态 |
|---|---|---|---|---|
| D1-1 | `package/_Qcom/smmu/QcomAppsSmmu.{h,cpp}` + 6 消费方 | 6 处 Apps SMMU 写者全部收编至单主权锁内 `QcomAppsSmmu`；全仓非测试源码 `0x15000000` 仅命中 `qcom/smmu/` 与 `board/dagu/DaguSmmuMap.h`（`apps_smmu_test` 509 checks PASS） | W3-2 | **已销项（`e56416a`）** |
| D1-2 | `QcomAppsSmmu::AttachBypass()`（USB/Audio/UFS 共用） | 吸收 `SmmuBypass.h`（I-3）共享 bypass bank，加 `SCTLR.M==0` 硬守卫与向下回退，S2CR-before-SMR 顺序与回读校验全覆盖 | W3-2 | **已销项（`e56416a`）** |
| D1-3 | `Media/Video/core/Iris2Smmu.cpp` + `QcomAppsSmmu::InvalidateDomainTlb()` | 彻底删除 `SyncGlobalTlb()`，改走单 bank 局部 `CB_S1_TLBIASID(asid)` + `CB_S1_TLBIALL(0)` + `CB_TLBSYNC(0)`（Video 12 套件 11,078 checks 断言 0 次 `GR0_TLBIALLNSNH` 写） | W3-2 | **已销项（`e56416a`）** |
| D1-4 | `NativeUfs-dagu/{NativeUfs.cpp,SmmuTakeover.h}` | 三偏差全修：① 写 **`CB_ACTLR=0x103`**；② 删 `l1[0]=self` 环改用 Page 1 独立 L2 表（`IoSmmuAudit` 66 页零环通过）；③ 改 36-bit `TTBCR2=0x00038011`；保留 50ms 故障监控与 SMR-first 回退（1,127 checks PASS） | W3-2 | **已销项（`e56416a`）** |
| D1-5 | `package/_Qcom/smmu/{IoSmmuPgtable,QcomAppsSmmu}.{h,cpp}` + 4 消费方 | 统一 4K LPAE 格式库与 `IoSmmuCbFormat`；GPU/Video/WiFi/DPU 全部收编；`QcomAppsSmmu` 统一 `DAGU_MMIO_CACHE_INHIBIT` 单窗映射消除 `Iris2Smmu` 漏 uncached | W3-1 | **已销项（`e56416a`）** |

### D2 — RPMh Active TCS (`0x18220000`)：硬件仅 2 槽，BT 绕过仲裁硬占

| # | 落点 | 实锤问题 | 归属 | 状态 |
|---|---|---|---|---|
| D2-1 | `package/_Qcom/rpmh/DaguRpmh.cpp` | 公共层已迁至 `qcom/rpmh/` 并补齐锁内软件所有权位图 `g_tcsOwned[2]` + `static_assert(kActiveTcsCount==2)`（397 checks PASS） | W1-1 | **已销项（`35bd0e8`）** |
| D2-2 | `Bluetooth/DaguBtProbe.cpp`、`DaguBtCore.h` | BT 私有 `rpmhSendActive`/`0x18220000`/TCS 1 硬占已全部删除，改走 `dagu_qcom::QueryResource+SendActive`（`kBluetooth` 客户端，1978 checks PASS） | W1-1 | **已销项（`35bd0e8`）** |
| D2-3 | `Media/Audio/dsp/DaguRpmhVote.cpp`、`DaguBtProbe.cpp` | BT 与 Audio 私有 `0x80860000` 映射已删除，统一通过 `dagu_qcom::CmdDbImage()` / `ParseCmdDbEntry()` 复用单份映射 | W1-1 | **已销项（`35bd0e8`）** |

### D3 — GCC `0x52008`：6 处无锁 RMW（另：实证 7 个 QUP SE 物理地址无共用）

| # | 落点 | 实锤问题 | 归属 | 状态 |
|---|---|---|---|---|
| D3-1 | 全仓 6 处运行期模块 → `package/_Qcom/clk/QcomClk.cpp` | 6 个模块已全部迁移到锁内单调置位 `qcomGccVoteSet()`，全仓除 `package/_Qcom/clk/` 外运行期零命中 `0x52008`（224 checks PASS） | W1-3 | **已销项（`35bd0e8`）** |
| D3-2 | `package/_Qcom/clk/{KonaClkTable.h,QcomClk.{h,cpp}}` | GCC 共享窗 + `qcomClkEnableBranch()` + `qcomGdscSet()` + `QcomRegIo` HAL 适配器已落地，Wi-Fi/Backlight/Touch/Sensors/Audio/BT 全部接入 | W1-3 | **已销项（`35bd0e8`）** |
| D3-3 | 设计边界（已实证非缺陷） | dagu 活跃的 7 个 QUP SE（`0x980000/984000/98C000/990000/998000/A84000/A8C000/A94000`）物理地址两两互不重叠（Backlight 用 Wrap1 SE1/3，Audio 用 Wrap0 SE1/3），**无多外设共用同一 SE**，真正共享争抢点是 `0x52008` | W1-3 | 已归档（边界已定） |

### D4 — SCM / PAS / MDT：3 套无全局锁 + 600 ms 关中断 + 4 项 PAS 语义未参数化

| # | 落点 | 实锤问题 | 归属 | 状态 |
|---|---|---|---|---|
| D4-1 | `package/_Qcom/scm/QcomScm.{h,cpp}` + GPU/Video/Audio 4 处调用点 | 统一收口为唯一 SIP `smc #0` 入口 + 全局 `.bss` 原子锁 `g_scmBusy`（0 静态构造器，200 线程并发实测 `peak==1`）；PSCI 1.1 两处保持独立 | W2-1 | **已销项（`25a03dc`）** |
| D4-2 | `package/_Qcom/scm/QcomScm.cpp` | 仅单次 `smc #0` + INTERRUPTED 续调关本核中断，`-12` EBUSY 退避改为**开中断 `sleepMs(30)`（内核 `IOSleep(30)`）× 20**，单测硬断言 `irqOffSleeps==0` | W2-1 | **已销项（`25a03dc`）** |
| D4-3 | `package/_Qcom/scm/{QcomMdt,QcomPas}` + ZAP/IRIS2/ADSP | 统一 `QcomMdt`(ELF32+ELF64) + 参数化 `QcomPas`（`kQcomPas{Zap,Venus,Adsp}Policy`；carveout 单次 WC 映射 `memcpy` + AUTH 前必解映射；补齐 `dagu_audio_adsp_shutdown()`；299 checks PASS） | W2-1 | **已销项（`25a03dc`）** |

### D5 — SPMI Arbiter v5 (`0x0C440000`)：4 套实现并存且共享层无锁

| # | 落点 | 实锤问题 | 归属 | 状态 |
|---|---|---|---|---|
| D5-1 | `package/_Qcom/spmi/DaguSpmiV5.{h,cpp}` + 5 消费方 | 统一锁内 `daguSpmiV5SharedBus()`（`.bss` TAS 锁 + `DaguMmio` 一次性映射），Buttons/Sensors/Power(charging+rtc)/UsbDagu 全收编；全仓除 `qcom/spmi/` 外 `0x0C440000` 零命中（275 checks PASS，R6 双闸门保留） | W1-2 | **已销项（`35bd0e8`）** |
| D5-2 | `package/_Qcom/spmi/DaguSpmiV5.h` + `Power/rtc/DaguRtc.cpp` | `cnfg` 统一 `0x26000`；新增 `daguSpmiV5ReadBytes`（单事务 1..8B）与 `daguSpmiV5ReadStable`（吸收 `sheng` `bc_read_stable` 锁跨连读） | W1-2 | **已销项（`35bd0e8`）** |

### D6 — TLMM (`0x0F000000`)：整字盲写 `ctl` + Touch 常量错定义

| # | 落点 | 实锤问题 | 归属 | 状态 |
|---|---|---|---|---|
| D6-1 | `package/_Qcom/pinctrl/QcomTlmm.{h,cpp}` + 6 消费方 | 统一锁内 RMW `qcomTlmmConfig()`（只写 `ctl[9:0]` 保留 `[31:10]` egpio 高位，96 checks PASS）；Hall/Touch/Backlight/Audio/BT/WiFi 全部迁移 | W1-3 | **已销项（`35bd0e8`）** |
| D6-2 | `Touch/DaguTouchBoard.h` | 已修正 `DAGU_TOUCH_PULL_UP` → `QCOM_TLMM_PULL_UP (3u)`（RST ctl 现为 `0x283`），待刷机节点 1 顺手确认 U1 | W1-3 | **已销项（`35bd0e8`）** |

### D7 — MMIO 样板复制、GENI 三协议零复用与反向跨包引用

| # | 落点 | 实锤问题 | 归属 | 状态 |
|---|---|---|---|---|
| D7-1 | `package/` 全仓 `*.cpp` | `IOMemoryDescriptor::withPhysicalAddress + kIOMapInhibitCache` 样板复制 **53 处**，裸 `dsb sy` **89 处**（底座 `DaguMmio` 已就绪，Wave 1–3 消费方逐步接入） | W0-2 | 已销项（底座落地 `ca7559e`） |
| D7-2 | `package/_Qcom/geni/{QcomGeniSe,QcomGeniI2c,QcomGeniI2cBus,QcomGeniSpi}` | 统一落入 `libDaguQcom.a`（931 checks + Touch 186 checks PASS）；`Backlight/GeniI2c.{c,h}` 与 `Touch/GeniSpi.{c,h}` 已删除；BT UART 复用 `QcomGeniSe.h` | W1-4 | **已销项（`35bd0e8`）** |
| D7-3 | `DualKtz8866.cpp`、`DaguFuelGauge.cpp`、`DaguAudioAmpProbe.cpp` | 三者全部收编到 `QcomGeniI2cBus`（每事务加锁传 slave address、统一 400k 回退与 `quiesce`） | W1-4 | **已销项（`35bd0e8`）** |
| D7-4 | `dagu-media-audio.py`、`dagu-sensors.py`、`dagu-gop-display.py` | 跨包 `../Backlight/GeniI2c.h` 与 `FOREIGN_PROVIDER` 均已清零，全仓仅 `libDaguQcom.a` 提供 GENI I2C/SPI | W1-4 | **已销项（`35bd0e8`）** |

### D8 — 构建寄生、死链接、启动上帝文件与隐蔽哈希锁

| # | 落点 | 实锤问题 | 归属 | 状态 |
|---|---|---|---|---|
| D8-1 | `scripts/dagu/dagu-gpu-a650-gmu.py:255-273` | `libDaguCommon.a` (11 objs) 展开寄生进 `libDaguA650Gmu.a`，去掉 GPU 直接全核链接失败 | W0-3 | **已销项（`ca7559e` 全核验收）** |
| D8-2 | `scripts/dagu/dagu-gpu-a650-gmu.py:59-61` | 官方 `UniXNU/kits/ArmSmmu4K/` 全部 **8 个 `.c`** 被编进 `libDaguA650Gmu.a` 并 force-load 进内核，但全仓 `package/` **零调用**（纯死代码） | W0-3 | **已销项（`ca7559e` 0 残留）** |
| D8-3 | `package/Board/dagu/DaguBoardInit.cpp` + `DaguInitTable` L0 | `dagu_mon_init()` 已归口 L0_CORE（`dagu_board_init_run_early()` 同时推进 L0+L1），Video 与 USB 均改调统一入口 | W4-2 | **已销项（`1e3b177`）** |
| D8-4 | `Display/DaguDisplayGlue.cpp` → `board/dagu/DaguBoardInit.{h,cpp}` | `DaguDisplayGlue.cpp` 全部 12 路非显示 `weak_import` 已清零，改调 `dagu_board_init_run_peripherals()` 与 `dagu_board_init_run_late_gpu()`（严守 A2/A3/A5） | W4-2 | **已销项（`1e3b177`）** |
| D8-5 | `UsbDagu/DaguUsbCdc.cpp` → `common/DebugUtil/DaguCmdRegistry` + `board/dagu/DaguBoardCmds` | `DaguUsbCdc.cpp` 外部命令 `weak_import` 与 RTC 解析全部清零（-228/+30 行），统一经 `dagu_cmd_dispatch()` 分发 11 族外部命令 | W4-3 | **已销项（`1e3b177`）** |
| D8-6 | `scripts/dagu/dagu-gop-display.py` | **隐蔽锁 A7**：已同步纳入 `DaguBoardInit.{h,cpp}`/`DaguInitTable.h`/`QcomAppsSmmu.h`，`build-report.json` 37/37 源哈希全匹配、0 mismatch | W0-4 / W1-4 / W4-3 | **已销项（`1e3b177`）** |

### D9 — Audio 内通用 IPC 与 FATFS 平迁

| # | 落点 | 实锤问题 | 归属 | 状态 |
|---|---|---|---|---|
| D9-1 | `package/_Qcom/ipc/{QcomSmem,QcomSmp2p,QcomGlink,QcomQmp}.{h,c}` | 全部平迁入 `libDaguQcom.a`（339 checks PASS，零 `apr`/`audio` 命中）；`QcomGlinkApr`/`qcom_glink_open_apr` 已收回 `Media/Audio/ipc/DaguQ6Apr.{h,c}` | W2-2 | **已销项（`25a03dc`）** |
| D9-2 | `package/Common/fs/{DaguFatFs.{h,c},DaguFirmware.h}` | 平迁入 `libDaguCommon.a` 并补 header-only `DaguFirmware.h`（FAT+内存双适配器，199 checks PASS）；`Media/Audio/storage/` 已删除 | W2-2 | **已销项（`25a03dc`）** |

---

## §3 不可触碰红线（R1–R6 / A1–A7）、不做边界与官方仓吸收清单

### 3.1 硬件/内核硬红线（R1–R6）

| ID | 红线 | 证据与守法 |
|---|---|---|
| **R1** | **Active TCS 仅 2 槽**，所有调用者必须经 `DaguRpmh` 同一把锁 + 锁内 `used[2]` 位图仲裁 | `DaguRpmh.h:111`；`static_assert(kActiveTcsCount == 2)`；BT 并入后删其私有映射 |
| **R2** | **MDSS 连续扫屏与背光保活**：绝不对 UEFI 已建 MDSS SMR/CB 做清零或盲写，绝不关断 display 相关时钟与 WEST GPIO139 HWEN | `QcomAppsSmmu::Adopt()` 冻结 bootloader translating 路由为 `IMMUTABLE`；`DualKtz8866.cpp:45,297` |
| **R3** | **GCC `0x52008` 唯一写者**：全仓仅 `qcom/clk/` 一处写它，且所有分支投票均为单调置位（不误清邻居位） | W1-3 后门禁校验除 `qcom/clk/` 与 `DaguBusMap.h` 外零命中 `0x52008` |
| **R4** | **早期 TAS 原子字节自旋锁早于 `IOWorkLoop`**：`DaguMmioLock` / `DaguRpmh` / `DaguSpmiV5` / `QcomClk` / `QcomAppsSmmu` 必须 `.bss` 零初始化即用，禁止依赖 `IOLockAlloc` | `DaguRpmh.cpp:19-20, 153-165`（无 boot 顺序依赖） |
| **R5** | **EPSS `usable` 过滤不可放宽**：仅允许 `core_count == maxCores` 的频点行（屏蔽 DCVSH 热降行） | `DaguEpssCore.h:493-500` 对标 `qcom-cpufreq-hw.c:486-502` |
| **R6** | **SPMI 双重写入闸门不可拆**：`ownerEe == EE0 && bus->ee == EE0`（`DaguSpmiV5.h:574-577`）+ 充电策略层 `FV/ITerm/Ship` 禁写与 ICL/FCC 上限保护双保险保留 | 对标 `spmi-pmic-arb.c:1008-1012` |

### 3.2 启动时序与构建红线（A1–A7）

| ID | 时序/构建约束 | 实证依据与守法 |
|---|---|---|
| **A1** | **Video 必须早于 `mediaplaybackd`/`videocodecd` 发布** | v142 实证晚发布致相册软解；`DaguInitTable` L3（`bsd_init` 期、早于 `launchd`） |
| **A2** | **GPU 必须晚于全部 `preModLoad`** | v103/v104 `sKextLock ↔ sStalledClassesLock` AB-BA 死锁教训；`dagu_gpu_late_start` 严守 L6 末尾 |
| **A3** | **SensorHid 必须避开运行时 `preModLoad`** | v11 死锁教训；`DaguPowerSource` 留早期 1 slot，`DaguSensorHid` 走 late 串行 |
| **A4** | **存储 `native_source_storage_start` 早于 GPU/依赖落盘模块** | `bsd_init.c:798`（L2 早于 L6） |
| **A5** | **L1 SoC 底座（RPMh/SPMI/Clk/Tlmm/AppsSmmu::Adopt/Scm）早于所有外设与存储** | 避免冷启动未解析 cmd-db 或未冻结 MDSS SMR |
| **A6** | **`CONFIG_XNU_EXTRA_LD_ARCHIVES` 官方不验文件存在性** | `UniXNU/scripts/unixnu/kernel.py:191-193` 只检单数 `_ARCHIVE`；由 W0-1 `check-modules.py` 补足门禁 |
| **A7** | **Display `build-report.json` 哈希追踪锁** | `dagu-gop-display.py:946-954` 追踪了 `types.h`/`DebugUtil.h`/`DebugTags.def`/`Sm8250Qcom.h`/`GeniI2c.c`/`Touch`；改动或迁出时同步更新脚本并重建显示归档 |

### 3.3 明确“不做”边界（防止过度抽象）

- **不抽** QMP PHY / SoundWire / PCIe RC / DWC3 公共层（实测代码复用 = 0，Linux 内核自身也无共享寄存器表：USB 走 HS/femto PHY、UFS 未碰 PHY、PCIe 是 DT 99 步序列）；
- **不照搬** Linux `device_model` / `kobject` / `regmap` / `EPROBE_DEFER` / 完整 `clk_core` 引用计数树 / 15 种 GDSC flags / `i2c_msg[]` / `spi_master` / 统一 `DaguBus` 基类；
- **不替换**已在稳定工作的 11 个官方 `UniXNU/` 组件，不改 `UniXNU/` 任何文件，不替换自研 `Adreno650` 或 `Touch/GeniSpi` 类型体系。

### 3.4 官方 `UniXNU/` 与官方旗舰 `sheng` 定向吸收清单（I-1…I-5）

| ID | 来源 | 吸收内容 | 落点 |
|---|---|---|---|
| **I-1** | `UniXNU/kits/ArmSmmu4K/` | 显式租赁 + 失败毒化（`poisoned_`）+ 带读预算物理页表图审计（`ArmSmmu4KAudit`）；同时从 `dagu-gpu-a650-gmu.py` 删除 8 个死 `.c` | W0-3（删死码）+ W3-1（吸不变式） |
| **I-2** | `UniXNU/drivers/QcomGeniSpi/Test/geni-spi.c` | 294 行寄存器级 SE 仿真 host 测试模型（underrun/stuck/canary） | W1-4（补 `Touch` & `qcom/geni` 单测） |
| **I-3** | `refs/other/SM8550_UniXNU-sheng-UniXNU/package/SmmuBypass.h` | 82 行纯回调多流共享 `banks-1` bypass 规划/校验原型（`SCTLR.M` 守卫 + 先 S2CR 后 SMR + 每步读回） | W3-2（`QcomAppsSmmu::AttachBypass`） |
| **I-4** | `refs/other/SM8550_UniXNU-sheng-UniXNU/package/BoardClock.h:79-92` | `bc_read_stable()` 连读两次一致防共享 SPMI observer 穿插 | W1-2（`DaguSpmiV5` / `DaguRtcCore`） |
| **I-5** | `UniXNU/components.toml` & `sheng/scripts/check-*-host.py` | 声明式归档/依赖校验 + 统一 host 门禁聚合汇总 | W0-1（`check-modules.py` / `check-device.sh`） |

*(注：`sheng` 的 `ThermalLevel.h` 与 `ShengSleep.h` 留作本次重构收官后的新功能参考，不混入本轮解耦重构。)*

---

## §4 Wave 0 → Wave 4 主任务台账（15 项任务 + 2 次刷机节点）

> **每波本地出口三件套（强制）**：① `bash scripts/check-device.sh` 全绿；② `defconfig-dagu.sh` + `build-all.sh kernel` 真实编出 `kernel.macho` 零错误 + `check-modules.py --tree` 全绿；③ 本波独立本地 `git commit`（不 push）+ 同步更新本文档状态。  
> **真机刷机节点（选项 A，共 2 次）**：**刷机 1** = Wave 0 + Wave 1 + Wave 2 全完成；**刷机 2** = Wave 3 + Wave 4 全完成。

| ID | 波次 | 任务与核心写边界 | 验收判据（Host + 内核链 + 实机） | 状态 |
|---|---|---|---|---|
| **W0-1** | Wave 0 | 门禁基础设施：`package/Common/gate/macho_gate.py`、`scripts/dagu/check-modules.py`、`scripts/check-device.sh` | `macho_gate.py --self-test` 34/34 PASS；`check-modules.py` 14 归档 3565 强符号 0 重复；`check-device.sh` **14/14 PASS** | **已完成（`ca7559e`）** |
| **W0-2** | Wave 0 | `package/Common/mmio/`：`DaguMmio.{h,cpp}` + `tests/{mmio_test.cpp, run-host-tests.sh}`（TAS 锁、MapOnce 幂等、默认 `kIOMapInhibitCache`、Rd/Wr/RMW/Poll） | 221 checks PASS、C11 过、0 静态构造器、真内核头 0 warning 0 error | **已完成（`ca7559e`）** |
| **W0-3** | Wave 0 | 解放 `libDaguCommon.a` 为 `dagu_defconfig` 首行一等公民；从 `dagu-gpu-a650-gmu.py` 删除 `libDaguCommon.a` 展开与 8 个死 `ArmSmmu4K*.c` | `libDaguA650Gmu.a` 成员 **55 → 36**，0 `ArmSmmu4K*.o`，重复符号 = **0** | **已完成（`ca7559e`）** |
| **W0-4** | Wave 0 | 把 `DaguMmio.cpp` 接入 `scripts/dagu/dagu-common.py`（含 0 静态构造器门禁）；跑 `defconfig-dagu.sh` + `build-all.sh kernel` + `check-device.sh`；Wave 0 本地 commit | `kernel.macho`（132M，`sha256=12885863…`）EXIT=0、`_daguMmioMapOnce`/`_daguMmioUnmap` 入核、`ArmSmmu4K` = **0**、14/14 host PASS | **已完成（`ca7559e`）** |
| **W1-1** | Wave 1 | 迁 `DaguRpmh` 到 `package/_Qcom/rpmh/` 并补锁内 `used[2]` 位图 + `kBluetooth`；**收编 `Bluetooth` 删私有 TCS 1 写者**；删 Audio/BT 重复 cmd-db；与 Batch B 合入 `libDaguQcom.a` | `qcom/rpmh`(397)+BT(1978)+Audio(3305)+Video(510) 全绿；运行期 `0x18220000` 零外泄 | **已完成（`35bd0e8`）** |
| **W1-2** | Wave 1 | 迁 `DaguSpmiV5` 到 `qcom/spmi/`，补 `lock/unlock` 回调、全局共享单例、`ReadBytes` 与 `ReadStable`（吸收 `sheng` `bc_read_stable`）；收编 `Buttons`/`Sensors/DaguPmicPower`/`UsbDagu`/`Power/{charging,rtc}` | `qcom/spmi`(275)+charging(4669)+rtc(90)+sensors(93)+usb(2230) 全绿；`0x0C440000` 零外泄；R6 双闸门通过 | **已完成（`35bd0e8`）** |
| **W1-3** | Wave 1 | 落 `qcom/clk/`（`QcomClk` + `KonaClkTable`，唯一锁内写 `0x52008` + CBCR/GDSC 轮询）与 `qcom/pinctrl/`（`QcomTlmm`，锁内 RMW）；迁移 6 处 `0x52008` 写者与 TLMM 调用点；**修 `Touch/DaguTouchBoard.h:51` `PULL_UP 2u→3u`** | `qcom/clk`(224)+`qcom/pinctrl`(96)+Wifi/Touch/Sensors/Audio/BT 全绿；R3 `0x52008` 唯一写者验收 | **已完成（`35bd0e8`）** |
| **W1-4** | Wave 1 | 落 `qcom/geni/`（`QcomGeniSe` 核心 + `QcomGeniI2c` + `QcomGeniI2cBus` + `QcomGeniSpi`）；迁走 `Backlight/GeniI2c.{c,h}` 与 `Touch/GeniSpi.{c,h}`；消灭 `../../../Backlight/` 与 `FOREIGN_PROVIDER`；BT UART 复用 `QcomGeniSe`；补 `Touch` 寄存器级 host 单测（借鉴 `Test/geni-spi.c`）；同步 A7 `dagu-gop-display.py`；Wave 1 真核编链 + commit | 20/20 host PASS（`qcom/geni` 931 + `Touch` 186）；`libDaguQcom.a` 8 `.o` 独立链接；`kernel.macho` `971d953d…` 编链全绿 | **已完成（`35bd0e8`）** |
| **W2-1** | Wave 2 | 落 `qcom/scm/`（`QcomScm` 全局锁 + 线程态 30ms EBUSY 退避消 600ms 关中断 + `QcomMdt` 32/64 + 参数化 `QcomPas` 4 策略）；统一接管 ADSP (PAS 1) / IRIS2 (PAS 9，改一次 WC 映射 + memcpy) / GPU ZAP (PAS 13) | `qcom/scm`(299)+GPU+Video(1415)+Audio(3305) 全绿；全仓除 PSCI 外 `smc #0` 仅命中 `qcom/scm/QcomScm.cpp:66` | **已完成（`25a03dc`）** |
| **W2-2** | Wave 2 | 平迁 `QcomSmem`/`QcomSmp2p`/`QcomGlink`(剥离 `apr_audio_svc` 回 `DaguQ6Apr`)/`QcomQmp` 到 `qcom/ipc/`；平迁 `DaguFatFs` 到 `common/fs/` + 极薄 `DaguFirmware`；Wave 2 真核编链 + commit；**★ 产出刷机节点 1（Wave 0+1+2 合并验证镜像）** | `check-device.sh` 23/23 PASS + `kernel.macho`(`2b53dc03…`) + `gen/img/boot-refactor-w012-fix2-20261215-1935.img`(`9b11b793…01b381`)；**真机验收 1 全绿**（四扬声器 `0xf` + BT + Wi-Fi + Video + GPU + SPMI `perr=0`） | **已真机验收 1（`25a03dc` + `59513ab` + `c1c26e0`）** |
| **W3-1** | Wave 3 | 落 `qcom/smmu/IoSmmuPgtable.{h,cpp}`（纯 4K LPAE 格式库 + `poisoned_` + `AuditPageTable` + 3 个 GPU 扩展 hook）；迁移 `Adreno650` 使用该格式层（保留独立 GPU SMMU `0x03da0000` 多 VM/ASID/2MiB 特性零退化） | `pgtable_test` 937 checks + `Adreno650` 70/70 + GMU PASS + 0 ctor | **已完成（`e56416a`）** |
| **W3-2** | Wave 3 | 落 `qcom/smmu/QcomAppsSmmu.{h,cpp}` 单例（`Adopt()` 冻结 UEFI MDSS + `(a^b)&~(ma|mb)` 冲突检测 + `AttachBypass` 吸收 `SmmuBypass.h` + `CreateTranslateDomain` 含 `CB_ACTLR` + 局部 TLBI 禁帧级全局失效）；按序迁移 **USB+Audio → UFS → WiFi → Video → DPU（补 `ACTLR=0x103`、删 `l1[0]=self`、改 36-bit `TTBCR2`）**；同步删尽 `package/_Qcom/`；Wave 3 真核编链 + commit | `check-device.sh` **28/28 PASS**；`0x15000000` 仅命中 `qcom/smmu/`(+board map)；`libDaguQcom.a` 17 `.o` 0 ctor；`kernel.macho` `de61f9a9…` 0w/0e | **已完成（`e56416a`）** |
| **W4-1** | Wave 4 | 建 `package/Board/dagu/` 五张板级硬件真源表（`DaguPinMap.h` / `DaguBusMap.h` / `DaguSmmuMap.h` / `DaguPasMap.h` / `DaguPowerMap.h`），收敛各驱动散落板级硬编码常量 | `board_map_test` **1,347 checks PASS**（40 引脚/8 SE/20 Apps+4 GPU 流/3 PAS/9 SPMI/16 RPMh 两两无冲突 + 真内核头 0w/0e） | **已完成（`1e3b177`）** |
| **W4-2** | Wave 4 | 落 `package/Common/init/DaguInitTable.{h,cpp}`（显式 L0–L6 启动表，L0 独立调 `dagu_mon_init()`，L1 `QcomAppsSmmu::Adopt()`，严守 A1/A2/A3/A4/A5/R4）；拆出 `Display/DaguDisplayGlue.cpp` 中 12 路非显示启动钩子到 `DaguBoardInit.{h,cpp}` | `DaguInitTable` 202 + `board_init_test` 241 checks PASS；`DaguDisplayGlue.cpp` 0 外部外设 `weak_import`；A7 37/37 匹配 | **已完成（`1e3b177`）** |
| **W4-3** | Wave 4 | 落 `DaguCmdRegistry` + `DaguBoardCmds` 解耦 `UsbDagu` 命令分发；补 `Buttons` host 单测；同步 `AGENTS.md` / `repo-placement.md` / `_work/index.md` / 本文档；Wave 4 本地 commit；**★ 刷机节点 2 真机终验** + `usb0` SMMU 边界修复 | 终验 2（`boot-refactor-w34-20261215-2148.img`）全子系统真机全绿；顺手修净 `usb0` `StreamConflict (7)`（`55900d7`，`apps_smmu_test` 590 checks，`check-device.sh` **28/28 PASS**，`boot-refactor-w34-usbfix-20261215-2345.img` `48c50f18…`） | **已真机全绿收官（`1e3b177` + `55900d7`）** |

---

## §5 待真机顺手核验的 4 项未确认清单（U1–U4）

| ID | 待核验项 | 核验窗口与方法 | 结论 |
|---|---|---|---|
| **U1** | **Touch SPI（Wrap0 SE4 `0x00990000`）真实分频**：回读 `SE_GENI_SER_M_CLK_CFG(0x48)` + `SE_GENI_CLK_SEL(0x7C)`，确认源频是否为 19.2 MHz（实际 3.84 MHz）；另核 RST 改 `PULL_UP=3u` 波形/功能正常 | 刷机节点 1 顺手读回日志 | 未核 |
| **U2** | **BT UART 实机 SE 归属（SE5 `0x994000` vs SE6 `0x998000`）**：dagu DT 开了 SE5 而代码打 SE6，核一次 `bt.probe` SE6 `FW_REVISION` 回读 | `fix2` 实机 `bt.status`：`se6=0x998000 fw=0x00000203 protocol=2 version=3` + QCA6390 全通 | **已证实 SE6 (`0x998000`)** |
| **U3** | **`adsp.mdt` 是否内联 hash 段及各 phdr `RELOCATABLE` 位** | 刷机节点 1 `QcomMdt` 打印段表核实 | 未核 |
| **U4** | **UFS 真实 SID（`0x0E0` vs 注释 `0x060`）与 DPU 补写 `CB_ACTLR=0x103` 前后状态** | 刷机节点 2 实机 KLOG 证实：UFS `0x00E0@slot3 owner=Ufs`（`store rd=21128 wr=14722 err=0/0/0`）；DPU `slot=4 bank=4 smr=84020820 s2cr=00000004 sctlr=00000061 actlr=00000103 fsr=00000400 adopted=1`，不断扫屏零 fault | **已全项实证** |

---

## §6 变更记录表

| 日期 | 版本 | 变更说明 |
|---|---|---|
| 2026-12-15 | v1.0 | 初始由子代理起草后，**由 Lead 亲自全面重写定稿**：修正 10+ 处事实偏差（D1-4 DPU 偏差方向、Apps SMMU 6 写者排除 GPU、D3-1 真实 6 写者、D4-1 真实 3 处 SCM、D6-2 RST 引脚、D8-3 `dagu_mon_init` 方向、Touch `HX83121A`/SE4、R5 EPSS `core_count==maxCores`、Linux 真实 `kona` 路径），补录用户拍板 **选项 A（2 次刷机节奏）**，并同步标记 `W0-3`（`libDaguA650Gmu.a` 55→36）已落地待 W0-4 联验。 |
| 2026-12-15 | v1.1 | **Wave 0 全绿收官**（`UniXNU-dagu@ca7559e`）：`W0-1` 门禁三件套（34/34 + 14/14 host PASS）、`W0-2` `DaguMmio`（221 checks + 0 ctor + 真内核头 0 err）、`W0-3` 解放 `libDaguCommon.a` + 清 8 个死 `ArmSmmu4K*.c`（`libDaguA650Gmu.a` 55→36）、`W0-4` 真核 `kernel.macho`（`sha256=12885863…`，0 `ArmSmmu4K` 符号）。同步启动 Wave 1 Batch A 四路子代理。 |
| 2026-12-15 | v1.2 | **Wave 1 全绿收官**（`UniXNU-dagu@35bd0e8`）：新建一等公民静态库 `libDaguQcom.a`（8 `.o`：`rpmh/spmi/clk/pinctrl/geni`），`libDaguCommon.a` 保持纯 Layer 0（11 `.o`，0 符号重叠）；全仓收编 10+ 外设消费方，删除 `Backlight/GeniI2c`、`Touch/GeniSpi`、`FOREIGN_PROVIDER`，修正 `Touch` `PULL_UP 2u→3u`（D6-2），补齐 `qcom/*` + `Touch` 6 套 host 单测；`check-device.sh` **20/20 PASS**，`check-modules` 3618 强符号 0 重复，真实 `kernel.macho`（`138,055,680 B`，`sha256=971d953d…`）全量导出新层符号且 0 `ArmSmmu4K`。同步启动 Wave 2（`qcom/scm` + `qcom/ipc` + `common/fs`）。 |
| 2026-12-15 | v1.3 | **Wave 2 全绿收官（`UniXNU-dagu@25a03dc`）+ ★ 刷机节点 1 镜像产出**：新建 `package/_Qcom/scm/`（全局锁 + 开中断 `30 ms` EBUSY 退避消 600 ms 关中断、`QcomMdt` ELF32+ELF64、4 策略 `QcomPas` 单次 WC 映射 + AUTH 前解映射，299 checks）、`package/_Qcom/ipc/`（平迁 Smem/Smp2p/剥离 APR 后的 Glink/Qmp，339 checks）、`package/Common/fs/`（平迁 `DaguFatFs` + `DaguFirmware.h`，199 checks）；`libDaguCommon.a` 扩至 12 `.o`、`libDaguQcom.a` 扩至 15 `.o`（0 构造器、0 重叠）；GPU ZAP (PAS 13) / Video IRIS2 (PAS 9) / Audio ADSP (PAS 1，补 `dagu_audio_adsp_shutdown`) 全部收编，`libDaguAudio.a` 精简 18→12 `.o`；`check-device.sh` **23/23 PASS**，真实 `kernel.macho`（`138,063,872 B`，`sha256=57c932fe…`）通过；**刷机节点 1 镜像**归档至 `gen/img/boot-refactor-w012-20261215-1734.img`（`169,926,656 B`，`sha256=7cfba4f29e9e6c7fc9bee7f5031a7c3297a624583b4b2d37126b95e3763f7ead`，保留完整 v166 addon/trustcache，`verify-boot-artifacts: OK`）。 |
| 2026-12-15 | v1.3.1 | **刷机节点 1 首刷死机热修复（`UniXNU-dagu@59513ab`）**：首刷 `boot-refactor-w012-20261215-1734.img` 在 `Iris2Pas::LoadAndBoot` → `qcomPasLoad` 触发 `Kernel data abort`（`__bzero` `dc zva`，`ESR=0x96000047`），根因为 `IrisMapCarveout` 与 `ZapMapCarveout` 误将 `IOMemoryMap*` 堆对象直接返回而非 `map->getVirtualAddress()`。已将 `IOMemoryMap*` 移入调用方 context、返回真实 VA，并在 `QcomPas.cpp` 加内核态 4 KiB 页对齐防线，顺手删去 `DaguAdspLoad.cpp` 对 PA 执行 `dc civac` 的无效回退；重编 `kernel.macho`（`sha256=00dcc2f0…`）并归档修正镜像 `gen/img/boot-refactor-w012-fix1-20261215-1910.img`（`sha256=2e5b99a31747a3609e7663d3393df4dfb293c95bc0f5596f350d68f67c017c28`）。 |
| 2026-12-15 | v1.3.2 | **刷机节点 1 `fix1` 真机实测 + `fix2` 热修复（`UniXNU-dagu@c1c26e0`）**：`fix1` 成功进桌面并经 USB CDC 实证 **SPMI `perr=0`**（64,993 polls 零错）、Sensors/Charging/RTC/GPU/Display/Backlight/Video IRIS2/Wi-Fi/ADSP PAS 1 + GLINK + WCD938x + 麦克风采集全部全绿；实测抓到 `QcomTlmm.cpp` `kPageSlots=16u` 在第 16 脚（Audio BR 复位）填满导致 Audio 后 3 颗 CS35L41（`amp mask=0x1`）与 Bluetooth（`outcome=no-window`）同时饥饿。已扩容至 `kPageSlots=192u`（覆盖 SM8250 全 180 GPIO）并补 40-pad 回归单测（256 checks PASS）；归档 `gen/img/boot-refactor-w012-fix2-20261215-1935.img`（`sha256=9b11b79315c32888012f72829359d21719b982dcc2c9d8d07a6e92728701b381`，`kernel.macho=2b53dc03…`）。 |
| 2026-12-15 | v1.3.3 | **★ 刷机节点 1（Wave 0+1+2）真机全项验收通过**：`fix2` 实机实证四扬声器 `amp mask=0xf` + 播放/录音全通、蓝牙 `outcome=ok / rails 5/5 / bt.sk ok=1`、Wi-Fi 76/143 Mbps、SPMI `perr=0`（159,646 polls）、GPU/Display/Video IRIS2/Charging/RTC 全绿；同时实证 U2（BT SE6 `0x998000` `fw=0x203`）与 U4 前半（`usb.smmu` UFS SID=`0x00E0`, `slots=87 banks=74 bypass_bank=73`）。正式启动清理 `package/_Qcom/` + Wave 3（W3-1 `IoSmmuPgtable` & W3-2 `QcomAppsSmmu`）+ Wave 4。 |
| 2026-12-15 | v1.4 | **Wave 3 全绿收官（`UniXNU-dagu@e56416a`）**：彻底删除 `package/_Qcom/` 过渡目录（SPMI 独有用例并入 `qcom/spmi` 达 594 checks）；新建 `package/_Qcom/smmu/{IoSmmuPgtable,QcomAppsSmmu}.{h,cpp}`（1,446 checks PASS，0 构造器）并入 `libDaguQcom.a`（17 `.o`）；全仓 6 处 Apps SMMU 写者全部收编（USB `0x0000` / Audio `0x1801` 精确掩码 0 / UFS `0x00E0` / DPU `0x0820` 补 `ACTLR=0x103` + 删 `l1[0]=self` 环 + 36-bit `TTBCR2=0x38011` / Wi-Fi `0x1C01` / Video `0x2100` 消除每帧全局 `GR0_TLBIALLNSNH`），`Adreno650` 迁入 `IoSmmuPgtable`（70/70 PASS）；全仓 `0x15000000` 唯一归属 `qcom/smmu/`；`check-device.sh` **28/28 PASS**，`check-modules` 3,683 强符号 0 重复，真实 `kernel.macho`（`138,113,024 B`，`sha256=de61f9a9…`）0w/0e 通过。同步推进 Wave 4 Part B（`DaguBoardInit` + `DaguBoardCmds`）。 |
| 2026-12-15 | v1.5 | **Wave 4 全绿收官（`UniXNU-dagu@1e3b177`）+ ★ 刷机节点 2 终验镜像产出**：落地 `package/Board/dagu/` 五张板级真源表（1,347 checks）、`package/Common/init/DaguInitTable.{h,cpp}`（202 checks）+ `DaguBoardInit.{h,cpp}`（241 checks，清空 `DaguDisplayGlue.cpp` 12 路非显示 `weak_import`，L0 `dagu_mon_init` + L1 `QcomAppsSmmu::Adopt` + L4 11 外设 + L6 `dagu_gpu_late_start`，A7 37/37 match）、`package/Common/DebugUtil/DaguCmdRegistry.{h,cpp}`（168 checks）+ `DaguBoardCmds.{h,cpp}`（清空 `DaguUsbCdc.cpp` 11 族外部命令 `weak_import`，`UsbDagu` 2,556 checks）、`package/Buttons/tests/`（768 checks），并同步 `AGENTS.md` / `repo-placement.md` / `_work/index.md`。全仓 `check-device.sh` **28/28 PASS**、`check-modules` **3,684 强符号 0 重复**、`libDaguCommon.a` 14 `.o` + `libDaguQcom.a` 17 `.o` 均 0 构造器、真实 `kernel.macho`（`138,113,024 B`，`sha256=be473de3…`）0w/0e；**刷机节点 2 镜像**归档至 `gen/img/boot-refactor-w34-20261215-2148.img`（`169,926,656 B`，`sha256=dffc90ed93c49882d25c1bf01d10ad6883a79292597ac794f666723329815db9`，完整保留 v166 addon/trustcache，`verify-boot-artifacts: OK`）。 |
| 2026-12-15 | v1.6 | **★ 刷机节点 2 真机全绿验收 + `usb0` UEFI bypass 边界修复（`UniXNU-dagu@55900d7`）**：`boot-refactor-w34-20261215-2148.img` 开机 15+ 分钟直连 USB CDC 与全量 856 KB KLOG 核验全通过——实证 U4 DPU `actlr=00000103` + 新页表零 fault、`usb.smmu` `gfsr=0`、Video IRIS2 局部 TLBI `err=0/timeouts=0`、Wi-Fi `bstg=10 berr=0`、GPU `CP_SMMU_TABLE_UPDATE PASSED`、`Audio` 四扬声器+麦、BT/Sensors/Charging/RTC/EPSS、USB MUX `tx_dropped=0` 与 11 族命令全通。顺手修复 KLOG 中 1 条非致命 `usb0 AttachBypass failed: StreamConflict (7)`（UEFI 将 `usb0 0x0000` 置于 `slot=5 -> cb=5` `SCTLR=0x000000e0 M=0 / CBAR=0x0001f000 TYPE=S1_TRANS_S2_BYPASS / refs=2`）：在 `QcomAppsSmmu` 新增 `QcomSmmuStreamCovers()` + 显式可选开关 `QcomSmmuBypassReq::keepIfFirmwareBypass`（仅在 Bootloader SMR+CB、完全覆盖、S1 关闭且 S2 bypass、VMID=0 时零写入保留，使 `smmuBypassHandle.active=1` 且 `usb.teardown`/`reinit` 闭环），`DaguUsbCdc` 启用该标志；`apps_smmu_test` 增补 81 项契约与负向单测达 590 checks、`check-device.sh` **28/28 PASS**、A7 37/37 match、真实 `kernel.macho`（`1fcb68ba…`）0w/0e；修复版归档 `gen/img/boot-refactor-w34-usbfix-20261215-2345.img`（`169,926,656 B`，SHA-256 `48c50f18a47811e927533bf4b6bd9b683ee03590aa4f1de1c579e5d48fb81026`，`verify-boot-artifacts: OK`）。 |
| 2026-12-16 | v1.7 | **后续架构收口（`c28dcc7` → `712bdce` → `72b02b3`）与真机终验**：① `package/Common/monitor/` 升级为无锁值槽 `HWMonitor` v3（`package/Common/hwmonitor/`），拆分 `package/Performance/epss/`、`package/Power/battery/`、`package/Sensors/{qcom,dagu,simulated,hub}/`；② 落地 `package/_SysHook/`（Phase 1–2，声明式挂载编排与沙箱白名单收敛）；③ 全部一级目录规范化大写/`_大写` 并按「1 目录 = 1 `.a`」落地 GNU Make（`scripts/dagu/{dagu.mk,module.mk,dagu-cc.py,dagu-make.py}` + 19 个 `package/*/build.mk`，删 17 个旧 `dagu-*.py`，`package/NativeUfs` 产出 `libNativeUfs.a`）；`check-device.sh` **31/31 PASS**、`3,812` 强符号 0 重复、`boot-mk-build-20261216-1721.img`（`a916a69f…`）真机全子系统零异常验收通过。 |
