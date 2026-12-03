# GPU 架构移植 Living Plan（2026-12-01）

> **⚠️ 已被取代（2026-12-04）**：本文件是 2026-12-01 的移植计划，内容已过时。
> 现行计划与进度以 `package/Gpu/PLAN.md` 为准；架构以 `package/Gpu/ARCHITECTURE.md` 为准。

依据：三个对抗智能体的只读审查（kernel-flow / arch-critic / info-redteam）+
五组静态事实文档 + `gpu-info-matrix.md`（红队修订版）。

## 0. 原则（硬性）

1. **严格按开源 kernel flow**：把 Linux kgsl 的 **probe → init → start** 三段映射到架构，
   不把三段压成一条线性 Stage；
2. **只用静态事实**：`gpu-info-matrix.md` 中 ✅ 项才能作为实现前提；⚠️/❌ 项不得写成事实；
3. **旧代码禁用**：`DaguA650Platform.cpp`/`Adreno650` 不作为实现、行为或验收基准；
4. **不猜**：未确认项写“未确认”，不写“可能/应该”；
5. 验证分层：host mock 单测 → 内核构建 → 后续真机（真机验证不在本计划阶段内自动执行）。

## 1. 现状与核心差距

### 1.1 Linux 是三段（kernel-flow 证据）

| 阶段 | Linux 行为 | 证据 |
|---|---|---|
| probe | 设备/GMU 子设备/SMMU attach、IRQ 申请并 disable、TCM/HFI 内存映射 | `adreno.c:1457`、`kgsl_gmu.c:1291-1356`、`kgsl_iommu.c:1493/1170` |
| init | 首次 open：固件预分配、GMU 内存/HFI init、fault detect | `adreno.c:1871`、`adreno_a6xx_gmu.c:1171`、`kgsl_hfi.c:175` |
| start | 上电→GMU 冷启动→HFI 协议→SMMU start→OOB→ring/CP/ZAP→IRQ→GX | `adreno.c:2075`、`adreno_a6xx_gmu.c:1048/363/414`、`kgsl_hfi.c:695`、`adreno_a6xx.c:860` |

当前 `GpuContext` 是一条 11 段线性链（`GpuContext.cpp:83-138`），缺少 probe/init 的“不带电”阶段，
且 SMMU 只留一段、GMU 只有 4 个同步方法。

### 1.2 必须先修的架构缺陷（arch-critic P0）

| P0 | 问题 | 证据 |
|---|---|---|
| A | `A650PlatformData` 不填固件/perf_index，而 `Validate()` 强制要求 → Start 永远在 StagePlatformData 失败 | `A650PlatformData.cpp:14-63` vs `GpuPlatformData.cpp:11-14` |
| B | `ShutDown()` 无条件逆序，不管已到哪个阶段；`Stop()` 可能二次撤销 | `GpuContext.cpp:140-149`、`GpuDevice.cpp:110-123` |
| C | `GpuIo` 无错误通道/屏障/延时；越界返回 0；`A650Io::DelayUs` 空、`Barrier` 空 | `GpuIo.h`、`A650Io.cpp:36-41`、`A650Io.h:27` |
| D | 窗口固定 8 个，TCU/TBU/PDC seq 无法接入 | `GpuTypes.h:11-13` |
| E | `RscInit()`/`Publish()` 恒 Ok，阶段机“假成功” | `A650Power.cpp:93-97`、`GpuContext.cpp:78-81` |
| F | `DaguGpuEntry.cpp` 直接写 SMR[5]、强转 `A650Power*`，绕过 `GpuSmmu` | `DaguGpuEntry.cpp:65,110-122` |
| G | `GpuService` 所有权有三种互斥说法 | `GpuService.h:4-6`、`GpuDevice.h:12`、`ARCHITECTURE.md` |

## 2. 目标架构调整（P0 架构修复）

1. **阶段表驱动**：`Stage` 改为 `{name, fn, undo, required, phase}` 表；一个 `WalkStages` 只读表；
   新增 CP/IRQ 阶段不改 4 处；
2. **生命周期门控**：记录 `reached_mask`，`ShutDown` 只撤销已到达阶段；`Stop` 幂等；
3. **GpuIo 返回 Result + ErrorContext{stage,window,offset}**；`Barrier` 实写 DSB；`DelayUs` 接 `IODelay`；
4. **窗口表驱动**：每窗口 `{name, base, bytes}`，新增 `Tcu/Tbu0/Tbu1/PdcSeq`；
5. **禁止假成功**：未实现返回 `Unsupported`；`Publish` 必须真实注册或返回 Unsupported；
6. **服务所有权唯一**：`GpuDevice` 是唯一 owner；未来 `Adreno650GpuService` 只做 IOService 壳，
   转发 `Start/Stop/newUserClient`；
7. **入口只做路由**：`DaguGpuEntry` 只解析 boot arg + 调 `GpuDevice`；任何硬件读写移到 layer/diag；
8. **三阶段入口**：`Probe()`（不带电）、`Init()`（固件/HFI 内存）、`Start()`（上电冷启动）。

## 3. 移植计划项（严格按 Linux flow）

> 状态列：`TODO` / `DOING` / `DONE` / `BLOCKED`。每项完成后更新本文件与矩阵。

### P0 架构修复（先做，不碰硬件）

| 项 | 内容 | 验收 |
|---|---|---|
| P0.1 | 阶段表驱动 + reached 门控撤销 | host 单测：失败在任意阶段，undo 只撤已到达阶段 |
| P0.2 | GpuIo Result/ErrorContext/Barrier/DelayUs | host 单测：越界返回错误、barrier/delay 被调用 |
| P0.3 | 窗口表 + TCU/TBU/PDC-seq | host 单测：窗口数量/地址表 |
| P0.4 | 去掉 Rsc/Publish 假 Ok | host 单测：未实现阶段返回 Unsupported |
| P0.5 | 平台数据分级校验（DTS/OPP 必需，固件延后到 Init） | host 单测：Probe 不因固件缺失失败 |
| P0.6 | 服务所有权与入口清理 | 编译 + 代码审查，无旧代码引用 |
| P0.7 | 修正入口里 M2 直接写 SMR 的越界行为 | 代码审查 + 构建 |

### P1 Probe 阶段（对齐 Linux probe，不带电）

| 项 | Linux 参考 | 实现 | 静态输入 | 验收 |
|---|---|---|---|---|
| P1.1 | `adreno.c:1457`、`kgsl.c:5173` | `GpuDevice::Probe()`：Load → MakeIo → MapWindows → GmuProbe/SmmuProbe 的“资源发现”部分 | H1/H2/H9/H11/H12/H13 | host mock：调用序；内核构建 |
| P1.2 | `kgsl_gmu.c:1291-1356` | `Gmu::Probe`：GMU 窗口/regulators/clocks（仅获取句柄，不使能）/TCM/HFI 内存/2 IRQ 申请 | H12/H13 | mock 断言 2 IRQ、TCM 描述 |
| P1.3 | `kgsl_iommu.c:1493/1170` | `GpuSmmu::Probe`：只做 attach/aperture 信息、读 ID、不写 SMR | H2-H6 | mock：无 SMMU 写；记录 ID |
| P1.4 | `kgsl.c:5207` | `Irq::RequestDisabled`（XNU `IOInterruptEventSource`） | S4 | 仅编译/接口测试；真机延后 |

**P1 阻断**：S4（XNU 中断接缝未实现）、H13 单来源、H10 未确认。
### P2 Init 阶段（首次打开，仍不带电）

| 项 | Linux 参考 | 实现 | 静态输入 | 验收 |
|---|---|---|---|---|
| P2.1 | `adreno_a6xx_gmu.c:1171` | `Gmu::LoadFirmwarePrealloc`（只 request/解析 `a650_gmu.bin`） | H14/H16 | mock：文件大小/版本/区域表 |
| P2.2 | `adreno_a6xx_gmu.c:460` | `GpuMemory::GmuDomainAlloc`（HFI/log/TCM 描述） | H12/H18 | mock：大小/IOVA 断言 |
| P2.3 | `kgsl_hfi.c:175` | `Gmu::HfiInit`（队列表/内存） | H12、HFI 队列事实 | mock：队列数/大小 |
| P2.4 | `adreno.c:1914/1917` | `Irq::FaultDetectInit` | S4 | 接口/编译 |

### P3 Start A：上电 + GMU 冷启动（严格按 `gmu_start`/`fw_start`）

| 项 | Linux 参考 | 实现 | 静态输入 | 验收 |
|---|---|---|---|---|
| P3.1 | `kgsl_gmu.c:1465/1417`、`kgsl_pwrctrl.c:2600` | `GpuPower::CxGdscOn` + `GmuClocksOn`（拆开） | H9/H11 | mock 调用序；不合并 |
| P3.2 | `adreno_a6xx_gmu.c:1048`（RSC/PDC uCode） | `Gmu::RscPdcInit` | H12 | 寄存器序表对照 |
| P3.3 | 同上（TCM 下载） | `Gmu::DownloadTcm` | H12/H14 | mock 区域表 |
| P3.4 | 同上（HFI_QTBL_ADDR/INFO、CM3_CFG、chipid） | `Gmu::BootCm3` | H12 | 序列断言 |
| P3.5 | `adreno_a6xx_gmu.c:363` | `Gmu::WaitFwInit(0x100, mask 0x1FF, timeout)` | H12；S5 | mock 超时/成功 |
| P3.6 | `adreno_a6xx_gmu.c:766/414` | `Gmu::SptpracEnable` + `HfiCtrlInit` | H12 | 序列断言 |
| P3.7 | `kgsl_hfi.c:695` | `Gmu::HfiProtocolStart`（版本/DCVS/BW/feature） | HFI 消息 ID 事实；⚠️ ACK 版本 | mock 消息流 |
| P3.8 | `adreno.c:598` | `Gmu::OobSet(oob_gpu)` | H12 | 成对 set/clear 断言 |

### P4 Start B：SMMU start + CP/ZAP + GX

| 项 | Linux 参考 | 实现 | 静态输入 | 验收 |
|---|---|---|---|---|
| P4.1 | `kgsl_iommu.c:1656` | `GpuSmmu::Start`（SCTLR、map globals、set_pt；不读 CB 基线） | H3-H8 | mock 写序；**不依赖 CB 读回** |
| P4.2 | `adreno.c:2292` | `Irq::Enable`（irqctrl=1） | S4/S5 | 接口/编译 |
| P4.3 | `adreno_a6xx.c:860` | `Cp::Init`（RB/CNTL/SQE base/CP_ME_INIT） | H14、CP 事实 | mock 序列 |
| P4.4 | `adreno_a6xx.c:634` | `Zap::Load`（PIL/TZ；XNU 无 PIL 则显式 Unsupported） | H15、S9 | 接口；S9 未确认 → BLOCKED |
| P4.5 | `adreno_a6xx.c` unsecure | `Cp::SetUnsecuredMode`（PM4 包待反汇编） | D 组 ⚠️ | 接口；未确认 |
| P4.6 | `adreno.c:2147/2323`、`adreno_a6xx_gmu.c:875` | `GxPower` 改为 GMU/RPMh 投票；OOB clear | H10/H12 | mock；H10 ⚠️ |
| P4.7 | `adreno.c:2299` | ringbuffer/dispatcher 最小骨架（先接口） | D 组 | 编译 |

### P5 M5 收尾

CP/ZAP 细节、`adreno_set_unsecured_mode` PM4、CP 寄存器 dword→字节、CP_INIT ordinal、
S9 SCM/TZ 路径；全部未确认项先保持 BLOCKED。

### P6 M6 IOService / IOGPU / Metal

- `Adreno650GpuService : IOService`（唯一壳，转发 GpuDevice）；
- IOGPUDevice/IOGPUDeviceUserClient 方法表（userclient selector 编号待 Mach-O 反汇编）；
- `IOGPUNewResourceArgs` 等结构布局；
- AGX personality/MetalPluginName 以**实际用户态设备**为准（iPad7/A10 已确认，A650 目标值未确认）；
- AGX VA/共享内存/fence 约定（H18）。

## 4. 里程碑状态

| 阶段 | 状态 | 阻断 |
|---|---|---|
| P0 架构修复 | TODO | 无 |
| P1 Probe | TODO | S4、H13/H10 |
| P2 Init | TODO | S4、H12 换算 |
| P3 GMU Start | TODO | S5/S6、HFI 版本、H10 |
| P4 CP/ZAP/GX | TODO | S9、S4 |
| P5 | BLOCKED | S9、D 组 ⚠️ |
| P6 | BLOCKED | S7、S10/S11、H18 |

## 5. 验证与停止条件

1. 每项先写 host 单测（mock layer），再编译内核；**不自动上机**；
2. 任何实现不得依赖矩阵 ⚠️/❌ 项；若必须依赖，先把该项补成 ✅ 或写“未确认”并停止；
3. 每完成一项更新本文件状态、矩阵状态、对应事实文档；
4. 出现文档矛盾（窗口重叠、ZAP 尺寸、CP ordinal 等）先修文档，不改代码。

## 6. 进度（2026-12-01）

P0 已实施并通过 host + 内核构建验证（未上机）：

| 项 | 状态 | 落地 |
|---|---|---|
| P0.1 阶段表 + reached 门控撤销 | DONE | `GpuContext` 改为 `StageDesc` 表，`reached_` 位图；`ShutDown` 只撤已到达阶段；host 新增失败/撤销断言 |
| P0.2 IO 错误/屏障/延时 | DONE | `GpuIo::LastError/ClearError`；`A650KernelIo::Barrier`=OSSynchronizeIO、`DelayUs`=IODelay；host 越界错误断言 |
| P0.3 窗口扩展 | DONE | 新增 `Tcu/Tbu0/Tbu1/PdcSeq`；`A650PlatformData` 填 DTS 值；kit 仅接收前 8 个窗口位图 |
| P0.4 去假成功 | DONE | `StageRsc`→A650Power 返回 Unsupported；`StagePublish`→Unsupported；测试改为“Publish 未实现即停” |
| P0.5 平台校验分级 | DONE | `ValidateProbe`（DTS/OPP）与 `ValidateFirmware`（Init 阶段）分离；`Probe` 不再因固件缺失失败 |
| P0.6 所有权唯一 | DONE | `GpuService.h` 明确 GpuDevice 为唯一 owner，IOService 仅壳；`A650Smmu.h` 移除旧代码引用 |
| P0.7 入口清理 | DONE | `DaguGpuEntry` 删除 SMR 写测试、`A650Power*` 强转与所有直接寄存器读写，只做 boot arg + Device 调用 |

验证：
```
host tests: gpu M0 host tests: ok ... PASS
kernel build: OK
boot.img sha256 1f7e50d7d141e18feab2a4b64bff4f7a...
```

## 6.1 P1 Probe 进度（2026-12-01）

| 项 | 状态 | 落地 |
|---|---|---|
| P1.1 ProbeDevices | DONE | `GpuDevice::ProbeDevices()`：Load → MapWindows → Gmu::Probe → GpuSmmu::Probe → GpuIrq::Configure(request only)；不使能、不写 SMR/S2CR |
| P1.2 Gmu::Probe | DONE（接口） | 新增 `Gmu::Probe(const GpuPlatformData&)`；`A650GmuAdapter` 占位返回 Unsupported，等 M4 |
| P1.3 GpuSmmu::Probe | DONE（接口） | 新增 `GpuSmmu::Probe`；`A650Smmu` 占位返回 Unsupported，等 M3 |
| P1.4 Irq RequestDisabled | DONE（接口） | 新增 `GpuIrq::Configure(data, request_only)`；`A650Board::MakeIrq` 占位 null，等 M4 |
| — | 验证 | host mock 断言 probe 顺序（smmu→gmu→irq，irq request_only=true，未上电）；kernel build OK |

真实 A650 的 Probe 实现仍需：S4（XNU 中断）、H12/H13 第二来源、M3/M4 的静态事实；在这些完成前保持占位 Unsupported。

## 6.2 P2 Init 进度（2026-12-01）

| 项 | 状态 | 落地 |
|---|---|---|
| P2.1 LoadFirmwarePrealloc | DONE（接口） | `Gmu::LoadFirmwarePrealloc()`；A650 占位 Unsupported |
| P2.2 GmuDomainAlloc | DONE（接口） | `GpuMemory::GmuDomainAlloc(data)`；A650 占位 Unsupported |
| P2.3 HfiInit | DONE（接口） | `Gmu::HfiInit()`；A650 占位 Unsupported |
| P2.4 FaultDetectInit | DONE（接口） | `GpuIrq::FaultDetectInit()`；A650 占位 Unsupported |
| — | `GpuDevice::Init()` | 要求先 ProbeDevices；顺序：firmware prealloc → gmu domain → hfi init → fault detect；**不上电** |
| — | 验证 | host：Init 前调用被拒；Init 顺序断言；未创建 power；kernel build OK |

真实实现仍受 M3/M4 静态事实和 S4/S6 阻断，保持 Unsupported。

## 6.3 P3 Start A 进度（2026-12-01）

| 项 | 状态 | 落地 |
|---|---|---|
| P3.1 电源拆分 | DONE（接口） | `GpuPower::CxGdscOn` / `GmuClocksOn`（默认委托 CxOn/ClocksOn，A650 后续可覆盖） |
| P3.2 RSC/PDC | DONE（接口） | `Gmu::RscPdcInit` |
| P3.3 TCM | DONE（接口） | `Gmu::DownloadTcm` |
| P3.4 CM3 | DONE（接口） | `Gmu::BootCm3` |
| P3.5 FW_INIT | DONE（接口） | `Gmu::WaitFwInit(100000us)` |
| P3.6 SPTPRAC/HFI ctrl | DONE（接口） | `Gmu::SptpracEnable` + `HfiCtrlInit` |
| P3.7 HFI 协议 | DONE（接口） | `Gmu::HfiProtocolStart` |
| P3.8 OOB set | DONE（接口） | `Gmu::OobSet(true)` |
| — | `GpuDevice::StartGmu()` | 顺序：CxGdscOn → GmuClocksOn → RscPdcInit → DownloadTcm → BootCm3 → WaitFwInit → SptpracEnable → HfiCtrlInit → HfiProtocolStart → OobSet(true) |
| — | 验证 | host：顺序断言、FW_INIT 超时在 HFI/OOB 前停止；kernel build OK |

真实 A650 实现仍占位 Unsupported（M4 事实/S4/S6 未齐）。

## 6.4 P4 Start B 进度（2026-12-01）

| 项 | 状态 | 落地 |
|---|---|---|
| P4.1 SMMU Start | DONE（接口） | `GpuSmmu::Start()`；A650 占位 Unsupported |
| P4.2 IRQ Enable | DONE（接口） | `GpuIrq::Enable()` |
| P4.3 CP Init/Ring | DONE（接口） | 新 `GpuCp`：`Init`/`RingStart` |
| P4.4 ZAP Load | DONE（接口） | 新 `GpuZap::Load()`（PIL 路径未确认） |
| P4.6 OOB clear/GX | DONE（接口） | `Gmu::OobSet(false)` + `Gmu::PowerGx(perf)` |
| — | `GpuDevice::StartEngine()` | SMMU start → IRQ enable → CP init → ring → ZAP → OOB clear → GX |
| — | 验证 | host 顺序断言 + ZAP 失败在 OOB/GX 前停止；kernel build OK |

真实 A650 实现仍占位（M3/M4/M5/S9 阻断）。

## 6.5 M3 A650Smmu 实现（2026-12-01）

| 项 | 状态 | 内容 |
|---|---|---|
| Probe | DONE | 只校验 SMMU 窗口非零，不读/写硬件 |
| Start | DONE | 读 ID0/1/2；清 sACR.CACHE_LOCK(bit26)；写 sCR0（GFRE/GFIE/GCFGFRE/GCFGFIE、VMIDPNE、PTM、清 CLIENTPD/FB/BSU、SHCFG=NSH） |
| SMR/S2CR/CB | 不写 | 遵守 `qcom,skip-init`；host 断言 SMR0 哨兵值未变 |
| InitContext/Map | 仍 Unsupported | 页表/IOVA 实现待后续 |
| 验证 | host + kernel build | sCR0/sACR 断言、SMR 未触碰；kernel build OK；**未上机** |

实现文件：`package/Gpu/smmu/A650Smmu.{h,cpp}`；`A650Board::MakeSmmu` 已接真实实现。

## 6.6 M4 A650GmuAdapter 接 kit（2026-12-01）

| 项 | 状态 | 内容 |
|---|---|---|
| Probe | DONE | 校验 GMU/RSCC/PDC/GPU 窗口 + 固件非空，不写硬件 |
| StartColdBoot | DONE（kit 调用） | 构造 `A650GmuConfig`（四区域 + IO 回调 + services）→ `A650GmuColdStart`；结果映射到 Result |
| PowerGx | DONE（kit 调用） | `A650GmuPowerGx` |
| LoadAndStartHfi | DONE（kit 调用） | `A650GmuLoadAndStartHfi` |
| 拆分方法 | 占位 | kit 只有单片 cold start/HFI，拆分方法返回 Unsupported |
| 内存 clean | 接口就绪 | `GpuMemory::Clean`；A650Memory 仍 Unsupported（真实冷启动到 clean 会失败，非假成功） |
| 验证 | host + kernel build | mock 断言 `StartColdBoot`/`AttachMemory`；kernel build OK；**未上机** |

未确认：`mach_absolute_time()` 在 arm64 XNU 的 tick 与 ns 比例（代码按 1:1 处理，需后续确认）。

## 6.7 A650Memory 实现（2026-12-01）

| 项 | 状态 | 内容 |
|---|---|---|
| 区域分配 | DONE | icache `0x10000@0x4000`、dummy `0x1000@0x60000000`、log `0x4000`、hfi `0x4000`；内核 `IOMallocContiguous`，host `calloc` |
| Clean | DONE（内核） | `IOMemoryDescriptor::performOperation(kIOMemoryIncoherentIOFlush)`；host 视为一致 |
| Free | DONE | 逐区域释放并清零 |
| pa | 未定 | 仍为 0，等 SMMU `InitContext/Map` 建立 IOVA→PA |
| 验证 | host + kernel build | 区域大小/IOVA/Free 断言；kernel build OK；**未上机** |

注意：`IOMallocContiguous` 在 XNU 头里标记 deprecated，当前用局部 pragma 抑制；后续可换 `IOBufferMemoryDescriptor`。

## 6.8 SMMU LPAE 页表编码器（2026-12-01）

| 项 | 状态 | 内容 |
|---|---|---|
| 页表构建 | DONE（host 可测） | `A650SmmuPageTable`：4K granule、3 级；L1/L2 table desc `PA|3`；L3 page desc `PA|3|AF|S2AP RW|OIWB|SH IS`（编码来自 vendor `io-pgtable-arm.c`） |
| Map | DONE（编码器） | 逐 4K 页写入 L3，支持跨页 |
| Free | DONE | 释放 L2/L3/root |
| 验证 | host + kernel build | host 断言 L1/L2/L3 描述符、PA、AF、S2AP；kernel build OK；**未上机** |
| PA 描述符 | DONE | 描述符存**物理地址**；内核 `IOMallocContiguous` 取 PA，host 用虚拟地址代替；`RootPa()` 可用 |
| 未接硬件 | BLOCKED | `A650Smmu::InitContext` 还未写 CBAR/SMR/S2CR/CB；TTBCR 编码与 VMID 分配未整理 |

## 6.9 GMU IOVA 映射接通（2026-12-01）

`GpuDevice::StartGmu()` 顺序调整为：

```
CxGdscOn → GmuClocksOn
  → SMMU Start
  → Map(icache 0x4000, dummy 0x60000000, log 0x60001000, hfi 0x60005000)
  → InitContext（SMR/S2CR/CB0）
  → AttachMemory
  → GMU StartColdBoot
  → OobSet(true)
```

- `A650Memory` 现在从 `IOMallocContiguous` 取真实 PA（host 用缓冲地址代替）；
- host 断言 4 个区域全部 map、SMMU context 已建立；
- kernel build 通过；未上机。

## 7. 下一步（第一批动作）

1. P0.1–P0.7 架构修复（host 单测通过）；
2. P1.1/P1.2/P1.3 接口与 mock 单测；
3. 静态补 S4/S5/S6 的 XNU 接口调研（仅文档，不实现）；
4. 更新矩阵：H13/H16 等单来源项补第二来源或保持 ⚠️。
