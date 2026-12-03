# GPU 架构审计 —— 共享上下文（所有模块 agent 必读）

> 本文是本次审计的**唯一事实来源**。每个模块 agent 先读本文件，再读自己被分派的文件。
> 任何与本文件冲突的事实，以**你亲自读到的源码为准**，并在报告中指出冲突点。

## 1. 审计目的（用户原话口径）

1. 允许直接移植参考项目（tb371fc）的做法；**先修正/完善大体代码架构，再填充代码**——"要先知道大体怎么走，才能走得对、少出错；架构是地基"。
2. 每个 GPU 模块单独派一个 agent 分析该模块的问题；所有讨论出结果后**整合在一起综合分析**，用来**准确确立行动项**——"可以慢慢分析，不追求速度，但要求分析准确、不误导，一步一个脚印"。
3. 四项方向：①驱动代码的对抗式讨论（逻辑缺陷/冗余/架构依赖与流程缺陷/不符合 msm 开源流程/不符合硬件设计）；②`NativeAdrenoGpu` 与 Metal GPU 的协助衔接是否 OK；③GPU 与系统结构衔接还缺哪些关键节点；④（探针已删除，不再需要）。

## 2. 路径

| 对象 | 路径 |
|---|---|
| 设备仓（我们，可改） | `/Users/lihaisong/Desktop/work/unixnu/unixnu-dagu/UniXNU-dagu` |
| 我方 GPU 代码 | `<设备仓>/package/Gpu/`（审计对象） |
| 框架仓（**零修改**） | `<设备仓>/UniXNU` |
| 参考实现（同 SoC SM8250/A650，MIT） | `/Users/lihaisong/Desktop/work/unixnu/refs/other/SM8250_UniXNU-tb371fc` |
| 参考 GPU 驱动 | `<参考>/drivers/Adreno650/`（15 模块）+ `<参考>/package/Tb371fcGpu/GpuProbe.cpp`（bring-up） |
| 开源 msm kernel（流程基准） | `/Users/lihaisong/Desktop/work/unixnu/refs/dagu/Xiaomi_Kernel_OpenSource/drivers/gpu/msm/` |
| Turnip Darwin 后端（消费方契约） | `<设备仓>/UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc` 等 |
| 官方插件/桥接（消费方契约） | `<设备仓>/UniXNU/drivers/AdrenoMetal/` |
| metal2vulkan runtime（已自建变体） | `<设备仓>/UniXNU/.cache/gpu-reference/metal2vulkan`（+ 我方补丁 `patches/dagu-metal2vulkan-floor-a6xx.patch`） |

## 3. 我方 GPU 模块清单（8222 行）

| 模块 | 文件（package/Gpu/ 下） | 行数 |
|---|---|---|
| 核心编排 | core/GpuDevice.cpp | 282 |
| 板级 | board/a650/{A650Board,A650BootArgs,A650Io,A650PlatformData,A650KernelIo}.cpp | 58–99 |
| 电源 | power/A650Power.cpp | 109 |
| SMMU | smmu/A650Smmu.cpp + A650SmmuPageTable.cpp | 478 + 233 |
| GMU | gmu/A650GmuAdapter.cpp + A650GmuColdStart.cpp | 282 + 760 |
| 内存 | memory/A650Memory.cpp | 136 |
| CP | cp/A650Cp.cpp | 666 |
| 中断 | irq/A650Irq.cpp | 127 |
| 服务 | service/A650Accelerator.cpp + AGXAccelerator.cpp + A650BoArena.cpp + A650Abi.h | 1196 + 241 + 303 + 291 |
| 内核入口 | kernel/{DaguGpuEntry,DaguGpuStubs,DaguPlatformLateInit,DaguGpuBringUpService}.cpp | 186+194+~50+108 |
| 诊断 | diag/DaguTrace.cpp | 59 |

## 4. 参考实现模块清单（7360 行）

| 模块 | 文件 | 行数 |
|---|---|---|
| 板级 bring-up（单文件） | package/Tb371fcGpu/GpuProbe.cpp | 1442 |
| 发布/沙箱/mailbox | drivers/Adreno650/NativeAdrenoPublish.cpp | 761 |
| 用户客户端 | NativeAdrenoUserClient.cpp | 675 |
| **VM** | NativeAdrenoVm.cpp | 602 |
| 提交 | NativeAdrenoSubmit.cpp | 422 |
| Ring | NativeAdrenoRing.cpp | 381 |
| **内存（页段池+import）** | NativeAdrenoMemory.cpp | 320 |
| 中断 | NativeAdrenoIrq.cpp | 138 |
| Timer | NativeAdrenoTimer.cpp | 55 |
| 其他 | NativeAdrenoCpu / GmuContext / GmuMemory / SmmuContext / SmmuMemory / CpInit / GpuContext | 62–168 |
| HFI 固件 kit | `<参考>/drivers/AdrenoFirmware/` | — |

## 5. 已确证的事实（审计的“已知条件”，勿再怀疑）

- **解耦已完成**：GPU↔UFS 四层全断（符号/链接/执行时机/触发源）；触发源在内核 `bsd_init.c`（设备层补丁 `patches/xnu/dagu-gpu-bringup-register.patch`）→ `DaguGpuBringUpService::start()`（IOResources）→ `dagu_gpu_bring_up()`。
- **真机已验证**：GMU 冷启动（fw_init=0x100）→ GX → CP 消费 ring → `CP_MEM_WRITE` 自检 0x5AFE1234 → fence → IOKit 发布 → 20 方法 ABI v2 → 隧道(`'NTNL'`)/mailbox(`0xC0DE`) → 插件连接成功。
- **floor 已绕过**（我方补丁把 `storageBuffer8BitAccess` 从 REQUIRED 移到 OPTIONAL）：`vkCreateDevice` 已发生；10 个进程建出设备；`BoAlloc 85 / BoMap 80 / BoCpuMap 66` 成功；6 MiB 大 BO 映射成功（页表 L3 槽位已扩到 96）。
- **当前两个阻塞**：①BO 无归属、客户端从不调 `BoFree`，全局单 arena `kMaxBo=128` 会耗尽（出现过 `BoAlloc -> NoMemory`）；②**从未 `Submit`**（方法集始终只有 Query/BoAlloc/BoMap/BoCpuMap/GetDeviceInfo/SetPriority）。
- **已知实现缺口**：`BoImport`(16)/`SubmitManifest`(19)/`GetSurfaceGen`(20) 未实现且未宣告；`Status()` 恒 0；`SetPriority` 只记账；中断是**轮询**（无 GIC SPI 接线）；`Submit` **同步**等 fence（Turnip 是异步语义）；单客户端准入（第二个插件 client 返回 `kIOReturnBusy`）；SMMU 只有一种叶子属性（`writeback` 被丢弃）；`Alloc` 强制 `IOMallocContiguous` 物理连续（Turnip 发 `contiguous=0`）。
- 探针 `package/GpuProbe/` **已删除**。

## 6. 基准对照（结构性差异，审计起点）

| # | 参考实现 | 我们 |
|---|---|---|
| 1 | VM 独立模块，每上下文地址空间 | 全局单 arena + 单地址空间 |
| 2 | Ring/Submit 独立、严格 msm 语义（多 IB、上限、WC 审计） | init/ring/submit 混在 A650Cp，Submit 同步 |
| 3 | Memory 页段池（best-fit+合并）+ `importTask` | 每 BO 物理连续分配；无 import |
| 4 | 真中断（armcpu_spi_attach）+ Timer | 轮询 |
| 5 | Publish 有 mailbox 轮询线程；连接类故意叫 `AGXDeviceUserClient`（沙箱档案只认此名）；主动调 `mac_iokit_check_open` | 被动 mailbox 页；XNU 补丁按进程白名单放行 |
| 6 | bring-up 含 hwInit/时钟门控/UCHE/ZAP(SCM)/自检套件 | hwInit 只到 CP 启动；ZAP 跳过 |

## 7. 证据规则（硬性）

1. 每条结论必须有 **`file:line`**，且必须是你**亲自读到的**（用 read/grep 工具核实后引用）；读不到就写"未确认"。
2. 区分 **code_fact**（读到的事实）与 **inference**（推断，必须标注）。
3. 禁止"可能是/应该是"这类无证据表述。
4. **只读**：不改任何仓库源码、不跑构建（不执行 build-all.sh / cargo / ninja）。
5. 报告统一写 `<设备仓>/_work/reports/gpu-audit/<模块名>.md`（该目录可写）。
6. 比较时三分类：**他们有我们没有 / 我们做了但方式不同 / 我们做错了**。
7. 涉及 msm 流程的，对照 `<msm>/drivers/gpu/msm/` 的行号给出。
