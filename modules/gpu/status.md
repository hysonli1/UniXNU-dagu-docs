# gpu 状态（A650 / GMU / Metal）

更新：2026-12-03

> **架构与判据的单一事实来源已迁到 [`package/Gpu/ARCHITECTURE.md`](../../../package/Gpu/ARCHITECTURE.md)。**
> 本文件只记"当前状态 + 下一步 + 本模块的坑"，架构描述不在两处重复维护。

## 当前状态（2026-12-03）

| 项 | 状态 |
|---|---|
| 窗口/电源/SMMU/GMU 冷启动/GX/CP/fence | ✅ 真机通过 |
| IOKit 发布 + user client（**ABI v2 / 20 方法**）+ 隧道 + mailbox | ✅ 真机通过 |
| `AGXAccelerator : IOAcceleratorES` 真继承，被 Metal 发现 | ✅ `matching IOAcceleratorES -> 1` |
| addon 投递 + 两处挂载 + owner 信任包 | ✅ `extensions/daemons stage=5 status=0 files=10` |
| 官方插件连接并取信息（`Query/GetDeviceInfo/SetPriority/GetTimestamp×2`） | ✅ 全部 `Success`、时钟递增 |
| **`vkCreateDevice`** | ❌ **从未被调用**（无第二次 open、无 `CreateQueue`、无 `BoAlloc`） |
| **当前阻塞** | metal2vulkan **runtime floor** 要求 `storageBuffer8BitAccess`；A650（a6xx_gen3）恒 false ⇒ 桥接层在 `Device::new` 之前拒绝 |

**下一步（待用户决策）**：架构文档 §9.4 的方案 A（设备仓给 floor 加最小补丁）/ B（降 pin）/ C（上游 PR）。
选 A 或 C 后才能继续；**内核侧此时没有可做的阻塞项**，可选的是 §11.1 的 GPU↔UFS P0 解耦。

---

## 历史（2026-12-01，以下内容保留作过程记录）

## 新增（2026-12-01）：P3 输入已用 host 测试验证

`A650GmuBuildStartup()`（kit）已用**真机 cmd-db 值**在 host 上跑通：

```
A650GmuBuildStartup -> 0
gpu_count=8 gmu_count=2 bandwidth_count=1 ddr_count=3 cnoc_count=1
gpu[1] 305MHz votes=0x400202 ... gpu[7] 670MHz votes=0x1400608
gmu[1] 200MHz votes=0x400202
ddr: mc0=0x50000 sh0=0x50004 acv=0x5007c
cnoc: cn0=0x50074
PASS
```

结论：HFI 启动表可以在 Mac 上完整生成，P3 不再缺输入；剩余是 GMU 真固件 cold start 本身。

## M1 第一步（host 部分，2026-12-01）

已实现并通过 host 测试：

- `diag/DaguTrace`：阶段上报、诊断/断点自旋（spin 由注入 hook 提供，产品用 NullTrace）；
- `board/a650/A650BootArgs`：`dagu-a650`/`stub`/`bp`/`cmddb-dump`/`gpu-diag` 解析与钳位；
- `board/a650/A650Io`：8 窗口映射 + 边界检查的 `GpuIo` 实现（映射函数由平台注入）。

```
gpu M0 host tests: ok      # 含 M1: trace/bootargs/io 用例
A650GmuBuildStartup -> 0 ... PASS
```

## 规范件落地（2026-12-01）

- `package/types.h`：公共基础类型（UINT8..UINT64、UINTN/BYTES/ADDRESS、BIT/MASK、对齐/单位）；
- `package/common/DebugUtil/DebugUtil.{h,cpp}`：由独立脚本 `scripts/build-dagu-common.py`
  编成 `build/dagu-common/{DebugUtil.o,libDaguCommon.a}`；当前只由 A650 组件消费：A650 脚本用 `ar x` 展开 `libDaguCommon.a` 的全部成员，
  并入 `libDaguA650Gmu.a` → `libShengUfs.a`；内核符号已确认
  （`DebugUtil::Enable/SetLevel/GetLevel/SetAll/spin/level/name/spins`）；
- `package/Gpu` 的 18 个头/源文件已改用规范类型；host 测试通过；
- 内核 glue（`DaguGpuStubs.cpp`）因 IOKit/XNU 自带 `UInt32` 等命名冲突，暂保留 `uint*_t`；
- 用法见 `package/common/README.md`。

## 类型规范收尾（2026-12-01）

`package/Gpu` 逐个文件完成 `types.h` 命名替换：

- 计数/索引/返回值：`UINT32/INT32`；
- 长度/偏移：`BYTES`；
- 字符串/日志缓冲：`CHAR8`；
- 枚举底层：`UINT32/INT32`；
- `void → VOID`、`bool → BOOL`、`size_t → BYTES`、`char → CHAR8`；
- 地址：`ADDRESS` 用于平台基址/物理地址，`UINTPTR` 仅做指针↔整数转换；
- **例外**：`A650Power` 的四个 `A650GpuIo` 回调保持 `int/unsigned/size_t/void`
  原样（kit 函数指针签名，见 `package/A650/A650GmuPower.h:190-196`），已加注释；
- host 测试每步通过（最终 `gpu M0 host tests: ok` + HFN startup PASS）。

## types.h 加固（2026-12-01）

- `BIT64/MASK64` 新增；`MASK` 改为逻辑右移构造，宽度 32 时不再有 `<<32` UB；
- `BOOL` 增加 C 分支（`_Bool`）和 `SYS_NO_BOOL` 逃生开关；
- 基础类型段恢复 `SYS_HAVE_EFI_BASE_TYPES` 守卫；时间类型加 `SYS_NO_TIME_TYPES`；
- 删除未使用且易冲突的 `SIZE_4KB/SIZE_16KB/SIZE_64KB/SIZE_1MB`（`AUTO` 原本已不在）；
- C/C++ 各编译一个 `MASK/BIT64` 自检通过；host tests、kernel 构建均通过。

## M1 内核适配（2026-12-01）

- `GpuBoard/GpuDevice` 去掉 STL（`unique_ptr` → 裸指针所有权），`DaguTrace` 去掉 `<cstdio>`，
  内核和 host 走同一份核心代码；
- 新增 `package/Gpu/board/a650/A650KernelIo.{h,cpp}`：用 `IOMemoryDescriptor` 映射 8 个窗口；
- 新增 `package/Gpu/kernel/DaguGpuEntry.cpp`：`extern "C" INT32 dagu_gpu_m1_run(void)`，
  只做 `Load + MapWindows`，不读寄存器、不上电；
- `GpuDevice::Probe()`：M1 的只读路径；
- 新脚本 `scripts/build-dagu-gpu-kernel.py` → `libDaguGpuKernel.a`，A650 载体 `ar x` 合并；
- `board.toml` archives 顺序：common → gpu-kernel → a650；
- `DaguGpuStubs::dagu_gpu_probe_run()` 在 `dagu-gpu-m1=1` 时调用入口；
- 内核构建通过（`_dagu_gpu_m1_run`、`A650KernelIo`、`GpuDevice::Probe` 均在 kernel.macho）；
- GPU 日志统一走 `LOG_*`（`DebugUtil`）：`DaguGpuEntry`/`A650KernelIo`/`GpuDevice::Probe`/
  `A650PlatformData` 均带文件、行号、函数名；`dagu-gpu-diag=1` 时 `SetLevel(TAG_GPU, MASK_ALL)`；
- host 测试把 `DebugUtil.cpp` 以 `DEBUGUTIL_HOSTED` 一起编译；
- 日志文件名只用 basename（`dagu_debug_file_base()`），不依赖 `__FILE_NAME__`；
- 真机 1515 镜像：M1 执行到 `Probe`，日志格式正确（basename + 行号 + 函数），
  但 `Load` 返回 `FirmwareFailed`（Result=7）——M1 不应被固件缺失挡住；
  已把 `LoadA650PlatformData()` 改为 M1 返回 `Ok`（固件校验留给 M4 GMU stage）；
- **M1 真机通过（1525 镜像）**：8 个窗口全部映射成功，`result=0 mapped=yes`；
- 日志暴露一个小 bug：`A650PlatformData` 只填了 level 表，没填 `gfx/mx/cx` OPP 表和
  count，日志里 `gfx=0 mx=0 cx=0`；已按 kit 同源表补齐（8 个 GPU OPP、2 个 GMU OPP），
  host 测试同步更新；
- 最新镜像：`gen/img/boot-gpum1-smp0-20261201-1535.img`
  （args `smp=0 dagu-gpu-m1=1 dagu-gpu-diag=1`，仅 OPP 日志变化，可不再跑）。

## M2 实现（2026-12-01）

- `GpuDevice::ProbePower()`：Load → MakeIo → Map → MakePower → `CxOn()` → `ClocksOn()`，
  只到 CX 上电 + GPUCC 时钟，不碰 SMMU/GMU/CP；
- `dagu_gpu_m2_run()` 入口：`dagu-gpu-m2=1` 时执行，日志输出 kit 结果
  （`powered_cx/powered_clocks`、`cx_gdscr`、`cc_ahb`、`cc_smmu`、`scr0`、`id0`、
  clock `step/vote/cmd/cfg` 等）；
- host 测试通过；内核构建通过；
- 真机 1545 镜像：`CxOn` 返回 `PowerFailed`（3），kit 结果全 0——根因是
  `A650GpuBringup()` 的 `have_windows` 参数是**位图**（`1<<A650GpuWin*`），
  我们误传了窗口数量 8（=bit3 SMMU，GCC 未置位），kit 直接 early-return，没写任何寄存器；
- 已改为 `(1u << Window::Count) - 1`（0xFF，8 个窗口全映射）；
- **M2 真机通过（1550 镜像）**：`CxOn=0`、`ClocksOn=0`，设备正常启动；
  - `cx=1 clk=1 gdscr=0xf8222000 cc_ahb=0x1 cc_smmu=0x1`
  - `scr0=0x260406 id0=0x4c017e06`（SMMU 读回正常，说明时钟开后 GR0 访问安全）
  - `clk step=5 failed=0 vote=0x121ed7f cmd=0x0 cfg=0x602 cx_gmu=0x4ff1 ahb=0x1`
  - 与旧 kit 日志的 `gpl0=0x0121ed7f` 一致；
- M2 成功后顺手补信息：在时钟开的状态下读 SMMU GR1（CBAR/CBA2R/CBFRSYNRA[0..7]）
  与 CB5（SCTLR/TTBR0/TTBCR/MAIR/FSR/FAR）、GPU RBBM、GX GDSCR，用来确认 TZ 的
  SID3→CB5 是否 secure、以及 CB 是否已配置；
- 真机 1600 镜像在打印完“CBAR[0..7]”后**卡死在 CB5 读**：
  - 查 Linux `arm-smmu.c`：`GR1 = base+0x1000`、`cb_base = base+0x8000`，
    之前把 GR1 当 0x8000 读，实际读的是 CB0 的 SCTLR/ACTLR 等，**标签是错的**；
  - `ID1.NUMCB=5` → Linux `num_context_banks=5`，CB0..CB4 有效；
    CB5（0xD000）要么未实现、要么是 TZ secure bank，NS 读直接挂总线；
  - 这本身就是“CB5 不可从 NS 触碰”的强证据；
- 已修正读回（1610 镜像，成功不挂）：
  - `ID0=0x4c017e06`、`ID1=0x20000005`、`ID2=0x5511` → 只有 **6 个 SMR、5 个 CB**；
  - 因此之前读的 `SMR[7]/S2CR[7]`、`CB5` 都是**越界读**（垃圾值），
    “SID3→CB5 是 TZ secure 流”的结论**撤回**：没有证据支持；
  - GR1 `CBAR[0..7]` 全 0、CBA2R 0/1，CB0..4 的 SCTLR/TTBR/MAIR 呈随机值，
    不像有效寄存器内容——可能 CB 区在 NS 下不可见（secure alias），或
    GCC `gpu_memnoc/snoc_dvm` 时钟未开（kit mode 3 只开 cfg_ahb）；
  - 下一步 M3 先补 GCC 两个 GPU 时钟分支，再复读 CB；若仍是垃圾，就按 kgsl
    标准流程直接写自己的 context bank（不依赖读回基线）。

## 旧 GPU 路径停用（2026-12-01）

- `package/A650`：
  - **仍在用**：`A650Gmu.c` / `A650GmuPower.c` / `A650GmuRegions.c`（kit 本体）。
    新框架 `A650Power` 调 `A650GpuBringup`/`A650GmuClocksEnable`；M4 还要调
    `A650GmuColdStart`/`A650GmuLoadAndStartHfi`；
  - **已停用（不参与构建，文件保留作参考）**：`DaguA650Platform.cpp`（旧 level 1-3 流程）、
    `DaguA650GmuEntry.c`；
- `package/Adreno650`：8 个 stub 文件本来就是死代码（build 脚本注释写明），
  已从构建中移除，文件保留作 M6/旧服务参考；
- `board.toml` 删除旧参数 `dagu-adreno=18`、`dagu-a650=3`、`dagu-a650-stub=2`、
  `dagu-a650-bp=99`；`DaguGpuStubs` 不再调用 `dagu_a650_gmu_run()`；
- 构建验证：`kernel_args` 31→25；`kernel.macho` 中旧符号
  `dagu_a650_gmu_run`/`DaguA650Platform`/`Adreno650` 全部消失，新入口
  `dagu_gpu_m1_run`/`dagu_gpu_m2_run` 仍在；
- **真机正常启动验证通过**（`boot-nooldgpu-smp1-20261201-1630.img`）：
  日志中 `dagu-a650`/`DAGU-ADRENO` 出现 0 次，无 GPU 探针日志；
  显示仍正常（P5 4 帧、SWAP validate 4），系统正常起服务。

## M3 前置（2026-12-01）

- `A650Power::ClocksOn()` 末尾补开 GCC 两个 GPU 分支：
  `A650_GCC_GPU_MEMNOC_GFX(0x00c)`、`A650_GCC_GPU_SNOC_DVM_GFX(0x018)`；
  写 CBCR enable 后轮询 `CLK_OFF` 清零，失败返回 `ClockFailed`；
- M2 入口日志新增 `gcc memnoc/snoc` 读回，CB0..4 读回保留；
- 真机 1645 镜像：memnoc/snoc 都成功打开（`cbcr=0x4221/0x1`，CLK_OFF 已清），
  但 CB0..4 仍读回随机值；且 GR0 的 SCR0/S2CR 在不同 boot 间也有轻微变化 → 怀疑
  **MMIO 映射属性不是 uncached**，读到了缓存/垃圾；
- 已把 `A650KernelIo` 改为 `md->map(kIOMapInhibitCache)`，并在入口增加
  “CB0 SCTLR 连续读两次”用于判断读是否稳定；
- 真机 1655 镜像（uncached 映射）：`CB0 SCTLR` 连续两次读**完全一致**
  （`0xb7d6516`），说明读路径稳定、映射没问题；但 CB0..4 仍是垃圾形态
  （TTBR0 不对齐、MAIR 随机），且不同 boot 间有轻微变化；
- 结论倾向：**GPU SMMU 的 GR1/CB 区在 NS 下不是正常可读状态**
  （TZ/secure 配置或 secure alias），M3 不能依赖 CB 读回基线；
- Android 基线采集（2026-12-01，已 root）：
  - `arm-smmu 3da0000.kgsl-smmu: stream matching with 6 register groups`
    → 确认 GPU SMMU 只有 **6 个 SMR group**（与 ID0 一致）；
  - `IDR0.CTTW overridden by FW configuration` → SMMU 配置被 TZ 固件改过；
  - kgsl 用 `subsys-pil-tz` 加载 `a650_zap`（PIL 认证后才 out of reset），
    再加载 gmu/sqe 固件；这是 M5 的 TZ/PIL 路径证据；
  - Android 内核**没有 debugfs**（`/proc/filesystems` 无 debugfs，mount 报 No such device），
    也没有 `/dev/mem`，pstore 为空 → 标准接口拿不到 SMMU 原始寄存器；
- XNU 侧写测试（1715 镜像）：`SMR[5] old=0 wrote=0x840007ff read=0x0 restored=0x0`
  → 写入没生效；
- 发现 IO 访问器 bug：`A650Io::Read/Write` 用 `__builtin_memcpy` 对 `volatile UINT8 *`
  操作，编译器可能拆成字节访问；SMMU 等设备寄存器要求 **32 位访问**；
- 已改为 `*(volatile UINT32 *)` 直接读写 + 4 字节对齐检查；
- 32 位访问修复后（1730 镜像）写测试仍失败：`read=0x0`，SMR 全 0；
- 对照旧 `DaguA650Platform`：它用的是 **`IODeviceMemory::withRange()` +
  `map(kIOMapAnywhere | kIOMapInhibitCache)`**，而且旧 kit 的 `ArmSmmu4KProgram`
  在同一台设备上曾成功写过 SMMU（日志 `smmu program status=0 enabled=1
  readback_valid=1 writes=13`）——因此差异在 **映射方式**，不在权限；
- 已把 `A650KernelIo` 改为 `IODeviceMemory` 映射（保留 32 位 volatile 访问）；
- 待验证：`gen/img/boot-m3pre5-smp0-20261201-1815.img`
  （若写测试通过 → M3 直接按旧 kit/Linux 流程实现）。

## 静态逆向（vendor vmlinux，2026-12-01）

用 `vmlinux.elf` 符号反汇编 `arm_smmu_device_dt_probe` 等，结合设备 DTS：

- 真正的 GPU SMMU 是 **`kgsl-smmu@3da0000` 节点**：`compatible="qcom,qsmmu-v500"`，
  `reg=<0x3da0000 0x10000 0x3dc2000 0x20>`（base + tcu-base），
  **`qcom,skip-init`**、`qcom,use-3-lvl-tables`、`qcom,no-dynamic-asid`；
  `qcom,kgsl-iommu@3da0000`（qcom,kgsl-smmu-v2）是 kgsl 的消费端节点；
- `skip-init` → Linux **不重置 SMR/S2CR 和 CB**，SMMU 由 TZ/固件预初始化；
  `qsmmuv500_arch_init` 只写 **sACR 清 CACHE_LOCK**（NS 写权限由 secure sACR 决定）；
- Linux **从不读 CB 寄存器**：`arm_smmu_handoff_cbs` 只读 SMR/S2CR；
  `arm_smmu_init_context_bank` 直接**写** CBAR/SCTLR/TTBR/TCR/MAIR。
  所以我们在 XNU 读到的 CB 垃圾值没有参考意义，M3 应该“直接写”，不要依赖读回；
- 精确硬件参数（DTS）：
  - CB base = `0x3da8000`，CBn = `0x3da8000 + n*0x1000`；
  - TCU `0x3dc2000`；TBU0 `0x3dc5000`（SID 0x0-0x3ff）、TBU1 `0x3dc9000`（0x400-0x7ff）；
  - `qcom,actlr`：SID `0x00/0x02/0x04/0x05/0x07`，mask `0x401/0x400`，
    ACTLR=`0x32b`；`#iommu-cells=<2>` → (sid, mask)；
- M3 简化方案：对 NS 流（0/2/4/5）写 **SMR + S2CR TYPE_BYPASS**（不建页表），
  IOVA=PA，和旧 kit“no SMMU context yet”路径一致；需要时再加 stage-2 页表。

## 架构流程初步跑通（2026-12-01）

- `package/Gpu/ARCHITECTURE.md` 已重写：分层框图、接口插入点、Stage 实现状态、运行入口；
- `_work/modules/gpu/info-needed.md`：硬件 18 项 + 软件 13 项，逐项标状态/来源/验证；
- `GpuContext::WalkStages(data, dry_run)`：顺序访问全部 11 个 Stage 并打日志，不 unwind；
- `GpuDevice::ArchRun()`：Load + MapWindows + dry walk（**不写任何 GPU/SMMU 寄存器**）；
- 内核入口 `dagu-gpu-arch=1` → `dagu_gpu_arch_run()`；
- host 测试新增 `StageWalk`：dry 走 11 stage 全 `Skipped`，真实走全 stage 且缺层返回 `Unsupported`，通过；
- 内核构建通过；只读验证镜像
  `gen/img/boot-archdry2-smp0-20261201-1845.img`（args `smp=0 dagu-gpu-arch=1 dagu-gpu-diag=1`）。

## P0 架构修复完成（2026-12-01）

- 阶段表 + reached 门控撤销；IO LastError/Barrier/IODelay；窗口扩展 TCU/TBU/PDC-seq；
- 去除 Rsc/Publish 假成功；平台校验拆 Probe/Init；入口移除硬件读写/强转；
- host 测试与内核构建通过；**未上机**（按用户要求静态/构建级验证）。
- 详细见 `living-plan.md` §6。

## P1 Probe 接口（2026-12-01）

- `GpuDevice::ProbeDevices()`：Load + MapWindows + `Gmu::Probe` + `GpuSmmu::Probe` +
  `GpuIrq::Configure(request_only=true)`；不使能、不写 SMR/S2CR；
- 新增 `GpuIrq` 接口；A650Board/A650Smmu/A650GmuAdapter 均为占位（Unsupported/null）；
- host mock 断言调用顺序与“未上电”，kernel build 通过；未上机。

## P2 Init 接口（2026-12-01）

- 新增 `Gmu::LoadFirmwarePrealloc`、`Gmu::HfiInit`、`GpuMemory::GmuDomainAlloc`、
  `GpuIrq::FaultDetectInit`；
- `GpuDevice::Init()`：先 ProbeDevices，再按 firmware→domain→hfi→fault 顺序调用，不上电；
- host 断言 Init 前拒绝、调用顺序、未上电；kernel build 通过；未上机。

## P3 Start A 接口（2026-12-01）

- `GpuPower` 拆分 `CxGdscOn`/`GmuClocksOn`；
- `Gmu` 新增 RscPdcInit/DownloadTcm/BootCm3/WaitFwInit/SptpracEnable/HfiCtrlInit/HfiProtocolStart/OobSet；
- `GpuDevice::StartGmu()` 严格执行 Linux start-A 顺序，FW_INIT 超时即停；
- host 顺序/超时断言通过，kernel build 通过；未上机。

## M3 A650Smmu 实现（2026-12-01）

- `Probe`：只校验窗口，不读写硬件；
- `Start`：读 ID0/1/2，清 sACR.CACHE_LOCK(bit26)，写 sCR0（fault IRQ、VMIDPNE、PTM、清 CLIENTPD/FB/BSU、SHCFG=NSH）；
- 按 `qcom,skip-init` **不写 SMR/S2CR/CB**；host 断言 SMR 哨兵值未变；
- `InitContext/Map` 仍 Unsupported；
- host 测试与 kernel build 通过；未上机。

## M4 A650GmuAdapter 接 kit（2026-12-01）

- `Probe`：校验四窗口 + 固件；`StartColdBoot`/`LoadAndStartHfi`/`PowerGx` 直接调用 kit；
- kit 是单片 cold start，拆分方法保持 Unsupported，不伪造阶段成功；
- 加入 `GpuMemory::Clean` 接口；A650Memory 未实现，真实冷启动会停在 clean（诚实失败）；
- host mock 断言 + kernel build 通过；未上机。

## A650Memory 实现（2026-12-01）

- 四区域按 kit 约束分配：icache 0x10000@0x4000、dummy 0x1000@0x60000000、log/hfi 0x4000；
- 内核用 `IOMallocContiguous`（deprecated，局部抑制）与 `IOMemoryDescriptor` flush；host 用 calloc；
- `pa` 仍为 0，等 SMMU 域映射；
- host 测试与 kernel build 通过；未上机。

## 真机 SMR 验证（2026-12-01）

- 镜像 `boot-smr-smp0-20261201-2238.img`，`dagu-gpu-smr=1`；
- 日志：`sACR=0x1c`（CACHE_LOCK 已清）、`SMR[5] wrote=0x840007ff read=0x0`；
- regs2：`S2CR[0]` 写 0x300 读回 0x300（可写），`SMR[0]/SMR[5]` 读回 0（不可写），`sCR0 bit4/5` 未保留；
- 结论：清 CACHE_LOCK 不足；C1/C2 撤回，仍未解决；
- 设备已回到 recovery，日志已解码保存。

## 结论

- GMU kit（`package/A650`）已具备完整冷启动代码与 host 测试，**真机只跑到 phase 69 超时**，且当前启动参数用的是 **stub 固件**（`dagu-a650-stub=2`），本来就到不了 `FW_INIT_RESULT=0x100`；
- 还没有任何一次真机启动使用 **真实 `a650_gmu.bin`**（`stub=0`）并走完冷启动；
- 9 阶段服务骨架（`Adreno650GpuService`）目前全部 `shell: not run`，stage 4 `gmu-cold-start` 尚未接到 kit。

## 当前真机证据（最近一次 `boot-canoaccel3-smp0-2245`）

```
dagu-a650: phase=1..6, 61..67, 69
dagu-a650: micro check stub=2 bypass=0 dummy[0]=0x0 dummy[1]=0x0 bc=0x000000a1
dagu-a650: LoadAndStartHfi -> Timeout
dagu-a650:   phase=69 write_attempts=77 read_attempts=8974 poll_reads=2972
dagu-a650:   fw_ver=0x818c78cc fw_init=0x00000000 hfi=0x00000000
dagu-a650:   blocks=2 memory_changed=1 reset_verified=1
dagu-a650:   rsc_stop_status=0 rscc_ack=0x00000002
dagu-a650:   firmware_ready=0 hfi_ready=0 ao_fault=0x0 cm3_fault=0x0
dagu-a650: load_and_start_hfi returned 6
```

- `returned 6` = `A650GmuTimeout`；
- `stub=2` 是 0x60 字节手写 micro 固件（测 GMU 取指/SMMU 写路径），**不是** vendor `a650_gmu.bin`；
- phase 69 是 `A650GmuLoadAndStartHfi` 等待 `CM3_FW_INIT_RESULT` 的位置，stub 固件不会写它，所以超时是**预期行为**，不能据此判断真实固件也失败。

## 已就绪的前置条件（真机读回）

| 项 | 状态 | 证据 |
|---|---|---|
| GPU 窗口映射 | ✅ | `M2 bases core=0x3d6a000 rscc=0x3de0000 pdc=0xb290000 gpu=0x3d00000 smmu=0x3da0000` |
| GPUCC 时钟窗口 | ✅ | `M3 gcc=1 cfg_ahb=0x1 memnoc=0x80004221 dvm=0x80000001` |
| CX GDSC 上电 | ✅（写） | `M4 write cx_gdscr 0x00222001 -> 0x00222000`，`CX on after 10us cx_gdscr=0xf8222000` |
| SMMU vote | ✅（写） | `M5 write smmu_vote 0 -> 1` |
| GMU 寄存器可达 | ✅ | `M7 canary GMU_CM3_SYSRESET=0xad05f433` |
| 四块内存区 | ✅ | `M6b1 icache pa=0xd2a89000 bytes=0xffc000 / dummy 0x1000 / log 0x4000 / hfi 0x4000`，自检通过 |
| SMMU 上下文 | ✅ | `M6a smmu_scr0=0x00260406`，TBU/ECATS 探测完成 |
| GMU 时钟 | ✅ | `D1 gmu_clk enable=1 clk_off=0`，但 `gmu_clk_src sel=0 root_en=0`（源码选择仍是 PLL 前的根时钟） |
| AHB fence | ✅ | `-> allow mode`，读回 0 |

## 未完成

1. **真实固件启动**：`stub=0` + `A650GmuLoadAndStartHfi` 真机未验证；
2. **HFI 协议启动**：`A650GmuColdStart` 需要 `AdrenoHfiStartupConfig`（AOP command DB 的 OPP 表），当前未接线；
3. **GX 上电**：`A650GmuPowerGx` 未调用；
4. **服务发布**：`Adreno650GpuService` 9 阶段仍是 shell，未接 kit，`started=0`；
5. **AGX/Metal**：完全未开始（WindowServer 阻塞在此，见 `modules/display/status.md`）。

## 下一步

见 `plan.md`：先做 P0/P1（stub=0 真固件冷启动 + 断点定位），再决定是否接 AOP 表与 GX。
