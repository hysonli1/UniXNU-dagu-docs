# GPU 架构（重写版）

更新：2026-11-30 23:59
目录：`package/Gpu/` 已按模块拆分（`include/ core/ board/a650/ power/ smmu/ memory/ gmu/ service/ diag/ tests/`），类关系见 `package/Gpu/ARCHITECTURE.md`。

状态：**M0 已完成，M1 骨架已开始**（`package/Gpu/` 接口、`GpuContext` 阶段机、真实 `A650Power` 适配器、平台数据加载骨架，host 测试通过；未接入内核构建）。旧实现（`DaguA650Platform.cpp`、`DaguGpuStubs.cpp`、`package/Adreno650/*` 空壳）在 M4 达到功能对等后删除。

## 参考实现映射

底层 kit（`refs/dagu/UniXNU-sm8250-common/kits/Sm8250Platform`）：

| 参考文件 | 新框架落点 | 状态 |
|---|---|---|
| `A650GmuPower.{c,h}`（CX/GCC/GPUCC/AOP cmd-db） | `A650Power.h/.cpp` | **已接入**（CxOn/ClocksOn 调 kit，host 测试验证失败路径） |
| `A650Gmu.{c,h}`（RSC、固件、HFI、cold start、GX） | `A650GmuAdapter.h/.cpp` | 接口已定，M4 实现 |
| `A650GmuRegions.{c,h}`（固件区域表） | `A650Memory.h/.cpp` | 接口已定，M3 实现 |
| `A650Gmu*Tests.c` | `tests/` + 复用 kit 的 host 测试 | 已用 |

官方 `UniXNU/drivers/Adreno740` 提供结构参照（不复制代码）：

| 官方类 | 新框架落点 |
|---|---|
| `NativeAdrenoBoard` | `GpuPlatformData` + `A650PlatformData`（M1） |
| `NativeAdrenoGmuPlatform` / `NativeAdrenoPwrup` | `GpuPower` + `A650Power` |
| `NativeAdrenoGmuContext` | `Gmu` + `A650GmuAdapter` |
| `NativeAdrenoGmuMemory` | `GpuMemory` + `A650Memory` |
| `NativeAdrenoSmmuMemory` | `GpuSmmu` + `A650Smmu` |
| `NativeAdrenoGmuService` / `NativeAdrenoService` | `Adreno650GpuService`（service/，M4 接入） |


## 0. 为什么重写

旧实现的问题不是“某个函数写错”，而是**没有唯一所有者**：

- GPU 入口借 `NativeUfs` 的 weak import 触发（`DaguGpuStubs.cpp`），生命周期与 UFS 耦合；
- 两个 service 类并存（`DaguAdrenoService` 在 3018 行单体里，`Adreno650GpuService` 在 `package/Adreno650`），谁拥有设备不明确；
- 窗口映射、电源、SMMU、内存、诊断全部塞在一个文件，全局单例 `PeerRead32/Write32`，无法测试、无法被 AGX 复用；
- 两套阶段词汇（kit phase vs 9 个 service stage），stage 4 仍是 shell；
- 诊断开关（stub/fault/bypass/bp）直接编进产品路径，`bp` 会 spin 挂机。

## 1. 设计原则

1. **唯一所有者**：`Adreno650GpuService` 是 GPU 的唯一 IOService；所有硬件动作由它持有的 `GpuContext` 完成。
2. **显式上下文**：禁止全局单例；所有 layer 接收 `GpuContext&`（或接口指针）。
3. **kit 不动**：`package/A650`（GMU 算法 + host 测试）原样复用，只通过适配器调用。
4. **可测试**：硬件访问全部走 `GpuIo` 接口；host 测试用 mock/record-replay，不依赖真机。
5. **诊断隔离**：`GpuTrace` 只在 `DAGU_GPU_DIAG` 编译开关或显式 boot arg 下降级/启用；产品路径不 spin。
6. **生命周期完整**：start/stop、GX/GMU 下电、poison 后复位重试，从第一天就定义接口。
7. **阶段唯一**：一套 `GpuStage` 枚举（map/power → smmu → memory → gmu → hfi → gx → publish → cp/ring/irq/submit），kit phase 只作为该阶段的内部实现细节。

## 2. 分层

```
Adreno650GpuService (IOService: probe/start/stop/newUserClient)
  └─ GpuContext (owned, no globals)
       ├─ GpuPlatformData   基址、OPP/BCM 表、固件 blob、boot args
       ├─ GpuIo             寄存器读写/屏障/延时（可 mock）
       ├─ GpuTrace          阶段、断点、stub/fault 注入（diag only）
       ├─ GpuPower          GPUCC 时钟、CX/GX GDSC、RSC/RSCC、AOP votes
       ├─ GpuSmmu           context bank、SMR/S2CR、IOVA map/unmap、TBU
       ├─ GpuMemory         icache/dummy/log/hfi + IOVA allocator
       ├─ Gmu               A650 kit 适配：firmware、HFI、cold start、GX
       └─ (later) Cp/Ring/Irq/Submit/Agx
```

依赖方向：`Service → Context → 各 layer → GpuIo`。layer 之间只通过 `GpuContext` 暴露的接口互相引用，不直接 `#include` 彼此实现。

## 3. 关键接口（M0 落地）

```c++
struct GpuPlatformData {           // 只读：来自 DTS / cmd-db / boot args
    uintptr_t core, rscc, pdc, gpu, smmu, gpucc, gcc;
    size_t    core_bytes, rscc_bytes, ...;
    struct { uint32_t freq_khz, rpmh_level; } opp[MAX_OPP];  // gfx/mx/cx
    uint32_t bcm[4];               // mc0/sh0/acv/cn0
    const uint8_t *gmu_fw; size_t gmu_fw_bytes;
    const uint8_t *sqe_fw; size_t sqe_fw_bytes;
};

class GpuIo {                      // 可 mock / record-replay
public:
    virtual uint32_t read(Window, uint32_t byte_off) = 0;
    virtual void     write(Window, uint32_t byte_off, uint32_t) = 0;
    virtual void     barrier() = 0;
    virtual void     delay_us(unsigned) = 0;
};

class GpuPower {
public:
    virtual bool cx_on();                    // CX GDSC
    virtual bool gpucc_clocks();             // AHB/RBC/GPLL0...
    virtual bool rsc_init();                 // RSC/RSCC wake
    virtual bool gx_on(unsigned perf_index); // GX_BW_PERF_VOTE + SPTPRAC 检查
    virtual void gx_off();
};

class GpuSmmu {
public:
    virtual bool init_context();             // SCR0/SMR/S2CR
    virtual bool map(uint64_t iova, uint64_t pa, size_t len);
    virtual bool unmap(uint64_t iova, size_t len);
};

class Gmu {
public:
    virtual bool load_and_start_hfi();       // kit: A650GmuLoadAndStartHfi
    virtual bool cold_start();               // kit: A650GmuColdStart（需要 OPP）
    virtual bool power_gx(unsigned perf);    // kit: A650GmuPowerGx
};
```

`GpuContext` 持有上述唯一实例，并提供 `diag()`/`trace()`；`Adreno650GpuService::start` 按 `GpuStage` 顺序调用，任一步失败即 `stop` 回滚。

## 4. 启动流程（目标）

```
platform init (显式调用，不再借 UFS weak hook)
  → dagu_gpu_bootstrap()              // 只创建 service 或注册
  → Adreno650GpuService::start(provider)
      1 GpuPlatformData::load()       // boot args + DTS/cmd-db
      2 GpuIo::map(windows)           // 失败即退出
      3 GpuPower::cx_on()
      4 GpuPower::gpucc_clocks()
      5 GpuPower::rsc_init()
      6 GpuSmmu::init_context()
      7 GpuMemory::allocate()         // icache/dummy/log/hfi
      8 Gmu::load_and_start_hfi()     // kit phase 1..7
      9 Gmu::cold_start()             // HFI 表 + 协议
     10 Gmu::power_gx(perf)           // GX 上电
     11 publish()
```

`stop()` 逆序：GX off → GMU reset → SMMU unmap → memory free → clocks/CX off → unmap windows。

## 5. 迁移里程碑

| 阶段 | 内容 | 对等验收 | 旧代码处置 |
|---|---|---|---|
| **M0** | 新目录 `package/Gpu/`、接口与上下文、host mock、`GpuStage`/`GpuTrace` | `tests/` 在 host 上通过；头文件可独立编译 | 旧路径继续可启动，不接入构建 |
| **M1** | 窗口映射 + 寄存器只读 + 阶段日志 | 日志与现有 `M2/M3/D1` 读数一致 | 并行运行，`dagu-gpu-legacy=1` 可切回 |
| **M2** | 电源/时钟（CX on、GPUCC、RSC） | 读回 `cx_gdscr/gmu_clk` 与旧日志一致 | 同上 |
| **M3** | SMMU + 四块区域 | 地址/大小/SMMU 寄存器与旧日志一致 | 同上 |
| **M4** | GMU 真固件冷启动 + HFI + ColdStart + GX + publish | `fw_init=0x100`、`hfi_ready=1`、`started=1`、`gx_on=1` | **删除**旧 `DaguA650Platform.cpp`、`DaguGpuStubs.cpp`、`package/Adreno650` 空壳 |
| **M5** | CP/SQE、ring、IRQ、submit | CP 初始化成功、可提交 fence | 新代码独占 |
| **M6** | AGX/Metal 后端 | Metal device 可创建 | 独立项目 |

## 6. 与 GMU 计划的关系

- 本架构的 M4 = `modules/gpu/plan.md` 的 P0–P4；
- P0/P1（真固件基线/断点取证）**可以先用旧路径做**，不阻塞架构迁移；M4 用新架构复跑同一组寄存器断言；
- 旧路径只保留到 M4 对等，之后一个提交删除，避免两套代码长期并存。

## 7. 设计理论（为什么这样分层）

这是 **端口—适配器（ports & adapters）+ 组合根** 的结构：

- `include/` 是端口：只用纯 C++ 抽象描述“需要什么能力”（读寄存器、开电源、建 SMMU、跑 GMU）；
- `board/a650/` 等是适配器：把端口绑定到具体 SoC 的 DTS/时钟/固件；
- `GpuDevice` 是组合根：唯一负责 new/delete 与生命周期；
- `GpuContext` 是编排器：只负责“按阶段调用 + 失败回滚”，不拥有对象、不碰硬件细节；
- `package/A650` kit 是纯算法库：只接收 `A650GmuIo/Services` 回调，不假设寄存器如何映射，因此可以在 host 上跑测试；
- `GpuTrace` 把诊断从业务里剥离，产品构建用 `NullTrace`。

依赖方向永远是“外层 → 内层接口”，所以换 SoC 只加一个 `board/<soc>/`，换 trace 只换实现，测 GMU 不需要真机。

## 8. 基本工作流程图

### 8.1 启动（内核态）

```
platform init
  └─ Adreno650GpuService::start(provider)        [M4]
       └─ GpuDevice::Start()
            ├─ board.Load(&data)                   DTS/args/firmware，不碰硬件
            ├─ board.MakeIo/Power/Smmu/Memory/Gmu   依赖注入
            └─ GpuContext::BringUp(data)
                 ├─ MapWindows         → GpuIo::Map
                 ├─ PowerCx            → GpuPower::CxOn        (kit A650GpuBringup mode 3)
                 ├─ Clocks             → GpuPower::ClocksOn    (kit A650GmuClocksEnable mode 6)
                 ├─ Rsc                → GpuPower::RscInit     (kit 内部)
                 ├─ SmmuContext        → GpuSmmu::InitContext
                 ├─ Memory             → GpuMemory::Allocate
                 ├─ GmuLoadHfi         → Gmu::LoadAndStartHfi  (A650GmuLoadAndStartHfi)
                 ├─ GmuColdStart       → Gmu::ColdStart        (A650GmuColdStart + OPP)
                 ├─ GxPower            → Gmu::PowerGx          (A650GmuPowerGx)
                 └─ Publish            → service 注册/属性
```

### 8.2 运行时（GPU 提交，M5/M6）

```
用户态 Metal / IOKit 客户端
   │  IOUserClient external methods（共享内存、命令缓冲、fence）
   ▼
Adreno650GpuService::newUserClient
   └─ AGX/Submit 层（M5）
        ├─ Ring / fence / IRQ
        ├─ CP（SQE 微码、CP_THREAD_CONTROL/ME_INIT）
        └─ Gmu（HFI 投票、频率/带宽）
   ▼
GPU 硬件（GMU/CP/SMMU） → IOMFB scanout → 屏幕
```

### 8.3 失败/回滚

```
任一 Stage 返回非 Ok
  → GpuContext::ShutDown（逆序）
  → gmu.Reset → power.GxOff → smmu.Reset → memory.Free → power.CxOff → io.Unmap
  → 服务不 publish（避免用户态打开一个不能提交的设备）
```

## 9. kits 与 HAL 的关系

`UniXNU/kits` **不是** HAL，也不是内核↔用户态桥：

- 它们是**内核源码级复用库**（纯 C/C++，编进内核或组件），只做算法/寄存器表/协议（例如 A650 GMU、HFI、区域表）；
- 它们不跨地址空间、不定义 ioctl/ABI，也不直接面对用户态；
- 真正的“桥”是 **IOKit**：`IOService` + `IOUserClient` + external methods + 共享内存/通知；Metal 用户态通过 IOKit 访问 AGX/GPU 服务；
- 类比：kits ≈ Linux 内核里可复用的驱动公共代码；IOKit userclient ≈ 内核↔用户态 ABI（更像 HAL 的边界，但机制不同）。

## 10. 风险

| 风险 | 规避 |
|---|---|
| 重写期间无法启动 | 新模块 M0–M3 不接入产品构建；旧路径保留，boot arg 切换 |
| 接口设计过度抽象 | 接口只覆盖当前 layer 的最小操作，M5/M6 再扩 |
| kit 适配层引入回归 | kit 不改；host 测试用真实 kit + mock IO 覆盖 phase 序列 |
| boot 入口归属 | 若没有可匹配的 provider，先在平台初始化里显式调用；后续 DT 节点就绪再改为 IOService 匹配 |
| 删除旧代码过早 | 以 M4 的日志断言为门禁，未过不动旧代码 |
