# core-bringup 模块对抗式审计报告

> 审计人：agent-7（core-bringup）
> 日期：2026-12-03
> 依据：只读源码亲自核实（cat -n / grep），每条结论附 `file:line`；`code_fact` = 读到的事实，`inference` = 推断。
> 三分类：**他们有我们没有 / 我们做了但方式不同 / 我们做错了**。

---

## 0. 与共享上下文的冲突点（summary 用）

| # | 上下文文件说法 | 我读到的源码事实 | 判定 |
|---|---|---|---|
| C1 | gpu-audit-context.md §3 将 `package/Gpu/include/GpuContext.h` 列为我方文件 | 该文件在源码树中**不存在**（find 全仓无命中）；仅存 `out/.../build/dagu-gpu-kernel/GpuContext.o`（30392 字节，2026-12-02 21:00）与 0 字节的 `GpuContext-compile.log` 构建残留。`include/GpuDevice.h:4` 明言「阶段机已删除，见 _work/modules/gpu/arch-audit-2026-12-03.md」；`include/GpuTrace.h:2-3` 同。 | 上下文文件过时；"阶段机 GpuContext" 已不存在，双份序列对比只能以设计表（ARCHITECTURE.md §3.1）与删除记录（arch-audit-2026-12-03.md）为据 |
| C2 | §6 基准 #6：「hwInit 只到 CP 启动；ZAP 跳过」 | hwInit 实际是 `cp/A650Cp.cpp:218-235` 的 10 个寄存器写（GBIF halt×2 / CP_MEM_POOL / ROQ×2 / CP_AHB_CNTL / APRIV / INT_MASK），比"只到 CP 启动"更窄：**缺 hwcg / UCHE / UBWC / CP_PROTECT 全套**（见 §2 表）。ZAP 跳过属实（`board/a650/A650Board.cpp:56` MakeZap()=nullptr） | 概括基本成立，但"我们缺什么寄存器序列"上下文未列全，本报告补齐 |
| C3 | §5「中断是轮询（无 GIC SPI 接线）」 | 一致：`board/a650/A650Board.cpp:48`「本端口没有 GIC」；`irq/A650Irq.h:4-9` 自述 SPI 300/level-high 未接、先实现轮询半层 | 无冲突 |
| C4 | §5 触发链「bsd_init → DaguGpuBringUpService::start() → dagu_gpu_bring_up()」 | 一致：`patches/xnu/dagu-gpu-bringup-register.patch:12-14`（bsd_init 在 vfsinit 后弱符号调用 dagu_platform_late_init）→ `kernel/DaguGpuBringUpService.cpp:53`（start 内调 dagu_gpu_bring_up）→ `kernel/DaguPlatformLateInit.cpp:37-45` | 无冲突 |
| C5 | §5「GPU↔UFS 四层全断」 | 一致：`package/NativeUfs-dagu/NativeUfs.cpp:3132-3137` 注释「这里**不再**有任何 GPU / 平台初始化调用」，grep 全文件无 dagu_gpu_* 符号 | 无冲突 |
| C6 | §3 模块清单 kernel/ 四文件行数 186+194+~50+108 | DaguPlatformLateInit.cpp 实际 52 行 | 无实质冲突 |

---

## 1. 阶段机（GpuContext）与 GpuDevice::StartGmu() 双份序列差异（逐条）

**前提（code_fact）**：阶段机源码已删除。设计序列 = `ARCHITECTURE.md:70-85` 13 阶段表；真机序列 = `core/GpuDevice.cpp:139-266`（StartGmu + StartEngine）手写序列（`GpuDevice.cpp:154-155` 注释自认「不是阶段机」）。删除前的阶段机特征记录在 `_work/modules/gpu/arch-audit-2026-12-03.md:19-22`。

| # | 设计阶段机（ARCHITECTURE.md §3.1 / arch-audit） | 实际 StartGmu/StartEngine | 差异结论 |
|---|---|---|---|
| D1 | 唯一主链路，按 `reached_` 位图逆序回滚（ARCHITECTURE.md:273；arch-audit:19「真机从未调用，只有 host 测试用」） | 手写序列；`include/GpuDevice.h:5-6`「失败直接返回，不做逆序回滚表」 | **主链路分裂**：设计与实现两套，已二选一（删阶段机），但回滚能力一起被删 |
| D2 | 删前阶段机必然失败：`RscInit→Unsupported`、`StagePublish→Unsupported`、从不 `AttachMemory`、`GmuLoadHfi`+`GmuColdStart` 会**冷启动两次**（arch-audit:19-22） | `power/A650Power.cpp:94-98` RscInit 仍恒 Unsupported（RSC 并入 GMU 冷启动）；`GpuDevice.cpp:89` 有 AttachMemory；冷启动只一次（`GpuDevice.cpp:182`） | 阶段机的四宗罪在 StartGmu 链路中均不成立——说明真机链路是重写而非改造 |
| D3 | Stage 3 PowerCx / 4 Clocks 由阶段机在 Start 执行 | 存在**两条**上电路径：M2 探针 `ProbePower()` 走 `CxOn/ClocksOn`（`GpuDevice.cpp:105-137`，`A650Power.cpp:44-56` 是 kit `A650GpuBringup` mode 3）；主链路走 `CxGdscOn/GmuClocksOn`（`GpuDevice.cpp:156-161`，`include/GpuPower.h:14-15` 默认转发 CxOn/ClocksOn） | 双上电入口并存（ProbePower 与 StartGmu 各自一套），架构残留 |
| D4 | Stage 7 SmmuMap 单次 | `smmu_->Start()` 被调**两次**：`GpuDevice.cpp:163`（StartGmu）与 `GpuDevice.cpp:204`（StartEngine）。`smmu/A650Smmu.cpp:100-102` 每次无条件写 GFSR/TLBIALLH/TLBIALLNSNH，`:113` 重写 sCR0 | 第二次全局复位发生在 GMU 已运行、GX 已上电之后（见 §7 硬件契约） |
| D5 | Stage 11 IrqEnable「GPU/GMU 两路中断」，位于 GxPower 之后、CpStart 之前 | 单 `GpuIrq` 轮询版；`Configure(request_only=true)` 在 ProbeDevices（`GpuDevice.cpp:62`），`Enable()` 在 StartEngine（`GpuDevice.cpp:210`）——相对顺序与设计一致（先于 CP），但语义是轮询不是中断 | 方式不同（轮询），顺序一致 |
| D6 | 阶段表无 ZAP；`GpuDevice.h:29` 注释称 StartEngine 有「ZAP → OOB clear → GX」 | StartEngine 有 zap 分支（`GpuDevice.cpp:242-253`）但 `MakeZap()` 恒 nullptr（`A650Board.cpp:56`）→ 死分支；OOB clear 与 GX 均不在 StartEngine（GX 在 `GpuDevice.cpp:185` OobSet(true)，全代码无 OobSet(false)/OOB clear 调用点） | 头注释与实现矛盾（arch-audit P1#2 已记未修）；zap 分支死代码 |
| D7 | Stage 10 GxPower「OOB + vote」由 GpuPower::GxOn 承担 | `A650Power::GxOn` 恒 Unsupported（`A650Power.cpp:100-103`）；GX 上电 + HFI msg30 性能票内联在 `Gmu::OobSet(true)`（`gmu/A650GmuColdStart.cpp:675-757`） | 语义双份已收敛到 OobSet（arch-audit P1#3「OobSet 恒 Unsupported」已过时，当前是真实现） |
| D8 | Stage 5 Firmware / 6 Memory / 9 HfiStart 分阶段 | Init() 仅 `LoadFirmwarePrealloc`（判空，`gmu/A650GmuAdapter.cpp:95-99`）+ `GmuDomainAlloc` + `AttachMemory` + `HfiInit`（`GpuDevice.cpp:73-103`）；固件过滤在 `BuildFilteredFirmware`（`A650GmuAdapter.cpp:101-140`）；HFI ctrl 在 StartColdBoot 内（`A650GmuColdStart.cpp:554-560`） | 阶段划分折叠进 GMU 适配器，「kit 暴露一个整体冷启动」（`GpuDevice.cpp:181` 注释） |
| D9 | 1 个入口 + stage 参数；断点按阶段枚举 | 5 个 boot arg 分发（`kernel/DaguGpuStubs.cpp:153-177`）；断点按节点名（`kernel/DaguGpuEntry.cpp:38`「阶段枚举已删除」），但 `GpuDevice.cpp:155` 注释仍称「编号 100 起，与阶段机断点编号一致」——对齐对象已不存在；arch-audit P1#3 记 34 个不存在编号 | 入口过多（ARCHITECTURE.md:103 自认）；断点注释残留 |

---

## 2. bring-up 覆盖度（对照 GpuProbe.cpp 骨架）

骨架：mapWindow → gmuColdStart → rpmhVoteDdr → gxOn → sptprac → gpuContext → hwInit → setHwcg → ucheRow → cpStart → zapLoad → gpuInterrupt → publish → selfTest

| 步骤 | 参考位置（GpuProbe.cpp） | 我方实现 | 分类 |
|---|---|---|---|
| mapWindow | `:123-130`（IODeviceMemory + kIOMapInhibitCache） | `board/a650/A650KernelIo.cpp:21-41`（同款 IODeviceMemory + kIOMapAnywhere\|kIOMapInhibitCache） | 方式相同 |
| gmuColdStart | `:272-362`（GMU SMMU context bank1/ASID1 → payload WC 视图 → PDC 映射 → A650GmuColdStart；后读 5 个状态字） | `gmu/A650GmuColdStart.cpp` 全文 + `GpuDevice.cpp:182` StartColdBoot（整体调用） | 有（kit 内联方式） |
| rpmhVoteDdr | `:387-439`（apps RSC DRV2 active TCS0 投 MC0/SH0/ACV 三票，默认开） | **缺**。全树无 0x18220000 / ml_io_map / RSC_DRV 访问；GMU 侧 HFI BW 表有（`A650GmuAdapter.cpp:191` BuildStartup 用 bcm 地址） | 他们有我们没有 |
| gxOn | `:441-463`（A650GmuPowerGx：perf 票 + OOB，perf 由 tb371fc-gpu-perf 可选 1..7，默认 7） | `GpuDevice.cpp:185` OobSet(true) → `A650GmuColdStart.cpp:675-757`（HFI msg30 {1,perf,0} + HOST2GMU_INTR_SET bit30/bit31 握手 + SPTPRAC 复核） | 方式不同（在 GMU 适配器内联；perf 不可 boot-arg 控制，见 §7） |
| sptprac | `:617-625`（setHwcg 内的 GPU_GMU_GX_SPTPRAC_CLOCK_CONTROL bit0 关/开） | `A650GmuAdapter::SptpracEnable` 空实现返回 Ok（`A650GmuColdStart.cpp:541-550`，理由 idle_level=ACTIVE ⇒ msm 也不调） | 方式不同（跳过，有 msm 判据背书：adreno_a6xx_gmu.c:1152-1153） |
| gpuContext（GPU 侧 SMMU ctx：bank0/ASID2、四流、ACTLR CPRE 清 + TLBIALL/TLBSYNC 等待） | `:531-568` | 我方 SMMU 编程见 smmu 模块（core 侧只有 `GpuDevice.cpp:163-178` Start/Map×4/InitContext）；GMU 与 GPU 是否分 bank/ASID 由 smmu 模块判定 | 部分覆盖（cross-module） |
| hwInit | `:630-685`：GBIF halt×2(:631-632)、TSB 信任区清零(:633-634)、12 个 ADDR_MODE 64bit(:635-636)、setHwcg(:637)、GBIF_QSB_SIDE0-3=0x71620(:641)、QOS_CNTL=3(:642)、PERFCTR busy(:643)、UCHE WRITE_RANGE/TRAP/WRITE_THRU(:644-646)、UCHE_FILTER/CACHE_WAYS(:652)、ROQ(:653)、MEM_POOL=128(:654)、PC_DBG_ECO(:655)、CP_AHB_CNTL(:656)、RBBM_PERFCTR_CNTL(:657-658)、UBWC NC_MODE(:661-662)、UCHE_MODE_CNTL(:662)、HANG_INT_CNTL(:663)、UCHE_CLIENT_PF(:664)、TPL1 双三次权重(:665-666)、GMU CX busy mask+power counter(:668-672)、CP_PROTECT_CNTL+39 项(:673-676)、APRIV(:681-683)、RBBM_INT_0_MASK(:684) | `cp/A650Cp.cpp:218-235`：仅 GBIF halt×2(:222-223)、MEM_POOL(:224)、ROQ×2(:226-227)、CP_AHB_CNTL(:228)、APRIV(:229)、INT_MASK(:230) | 部分：**缺 TSB 清零、ADDR_MODE、QSB/QOS、PERFCTR、UCHE 全部基址、PC_DBG_ECO、UBWC、HANG_INT、TPL1 权重、GMU 计数器、CP_PROTECT**（缺项清单见 §6.9-6.10） |
| setHwcg | `:612-626`（49 项 kHwcg 表 + SPTPRAC clock + RBBM_CLOCK_CNTL=0x8aa8aa82） | **缺**。全树 grep HWCG/CLOCK_CNTL/RBBM_CLOCK 无命中 | 他们有我们没有（等效参考 hwcg=0 语义：时钟不门控，功耗偏离） |
| ucheRow | `:690-700`（UCHE 寄存器读回诊断） | 缺 | 他们有我们没有（诊断级） |
| cpStart | `:773-847`（SQE 去首字 + 读回校验 → hwInit → SQE_INSTR_BASE → ring attach → CP_SQE_CNTL=1 → CP_ME_INIT → fence → CP_MEM_WRITE 自检 0xA6500C0D） | `A650Cp::Init/RingStart/SelfTest`（`A650Cp.cpp:461+`；`GpuDevice.cpp:217-230`；自检值 0x5AFE1234） | 有 |
| zapLoad | `:904-994`（SMC/PIL PAS13：init_image→mem_setup→段拷贝→auth_and_reset；随后 CP_SET_SECURE_MODE(0) `:995-1004`） | `A650Board.cpp:56` MakeZap()=nullptr → `GpuDevice.cpp:243-253` 分支永不执行（死代码），非安全模式直接继续 | 我们没有（明示跳过，ARCHITECTURE.md:107-108 记录不可行原因） |
| gpuInterrupt | `:1021-1039`（armcpu_spi_attach SPI 300 + 重复中断 10 万次后自动屏蔽 `:1009-1018`） | 无 GIC；`A650Board.cpp:48` 轮询；`GpuDevice.cpp:233-240` Poll 一次 | 方式不同（轮询） |
| publish | `:1064-1078` | `service/A650Accelerator.cpp:931-990` PublishAccelerator（GpuDevice.cpp:256 调用） | 有（方式不同：双服务 NativeAdrenoGpu+AGXAccelerator） |
| selfTest | `:1181-1194`（默认关，boot-arg 开） | `GpuDevice.cpp:224` cp_->SelfTest()（默认开）+ `GpuDevice.cpp:260` SelfTestSubmitPath()（`A650Accelerator.cpp:805`） | 有（默认开，比参考更强） |

**参考有、我方完全没有的横切保障**：
- 写保护矩阵 `writable()/wr()`（`GpuProbe.cpp:137-152`）：每阶段只有白名单寄存器可写，其余一律拒绝。我方 `GpuIo::Write` 无任何阶段门禁。
- 独立内核线程 + 启动 5 s 延迟（`GpuProbe.cpp:1395-1396`；注释 `:34-36`「序列在晚探针后 5 s 才开始，这样读挂总线时显示和日志线程已经在跑」）。我方 bring-up 同步跑在 IOKit start() 线程（`DaguGpuBringUpService.cpp:53`）。
- fence 睡眠等待 `naIdle()`（`GpuProbe.cpp:495-509`：挂中断后 waiter 睡到下次中断/100us）。我方纯轮询。

---

## 3. boot arg 分发（DaguGpuStubs）死入口清单

| 入口 | 位置 | 调用方 | 状态判定 |
|---|---|---|---|
| `dagu_gpu_probe_run` | `DaguGpuStubs.cpp:153-177` | `DaguPlatformLateInit.cpp:41` | 活（唯一实质分发器：m1/m2/smr/smmuctx/start 五路 boot arg 门） |
| `dagu_gpu_power_probe_run` | `DaguGpuStubs.cpp:179-182`（空体） | `DaguPlatformLateInit.cpp:42` | **死**（空 no-op，被 start 链路覆盖） |
| `dagu_gpu_smmu_probe_run` | `DaguGpuStubs.cpp:184-187`（空体） | `DaguPlatformLateInit.cpp:43` | **死**（空 no-op） |
| `dagu_gmu_probe_run` | `DaguGpuStubs.cpp:189-194` | `DaguPlatformLateInit.cpp:44` | 半死（只剩 dagu_cmddb_dump/dagu_smmu_dump 两个 boot-arg 门控诊断；旧 kit 入口 `dagu_a650_gmu_run` 已停用——`:191` 注释） |
| `dagu_gpu_m1_run / m2_run / smr_run / smmuctx_run` | `DaguGpuEntry.cpp:60-185` | 仅 `DaguGpuStubs.cpp:157-171`（boot arg） | 被 `dagu-gpu-start` 覆盖（ARCHITECTURE.md:119 自认「已被 dagu-gpu-start 覆盖」）；保留为诊断入口 |
| `ParseA650BootArgs`（整个 A650BootArgs.cpp） | `board/a650/A650BootArgs.cpp:6-18` | 生产代码**零调用方**（唯一调用 `tests/gpu_host_tests.cpp:264`） | **死**：`dagu-a650` / `dagu-a650-stub` / `dagu-a650-bp` 三个 boot arg 在生产构建无人解析 |

**注释与代码矛盾（code_fact）**：
- `DaguGpuStubs.cpp:2-16` 头注释声称「drivers/ShengUfs 是 submodule……NativeUfs.cpp 把四个入口声明为 weak imports」——当前 `package/NativeUfs-dagu/NativeUfs.cpp` 已无任何 dagu_gpu_* 符号（grep 证实，只有 `:3132-3137` 的"不再调用"注释）；「kept only for the link dependency」的前提（UFS 弱导入）已不存在，两个空壳是自引用死代码。
- 同注释称「Only dagu_gmu_probe_run does anything: it forwards to the vendored SM8250 platform kit's entry, which is gated by dagu-a650」——实际 dagu_gmu_probe_run 不转发任何 kit 入口、无 dagu-a650 门；真正做事的是 dagu_gpu_probe_run。头注释三处与代码相反。
- `DaguGpuStubs.cpp:165` `enabled = 0;` 连续两行重复赋值。
- `dagu-gpu-diag` 双份解析：`DaguGpuEntry.cpp:37` 与 `A650BootArgs.cpp:15`（后者死代码）。

---

## 4. 生命周期（stop / 重启 / 关电 / 泄漏清单）

**不支持 stop/重启/关电（code_fact）**：
- `GpuDevice::Stop()`（`GpuDevice.cpp:268-280`）只删对象。`A650Power::GxOff/CxOff` 空实现（`A650Power.cpp:105-107`，CxOff 仅清 bool 不清 GDSC），Stop() 不调 `smmu_->Stop`、不关 CX GDSC/GX、不 unpublish。
- `GpuService` 契约（`include/GpuService.h:18-19`）的 `Stop()/Published()` 形同虚设：`published_` 全库唯一赋值点是 Stop() 里置 false（`GpuDevice.cpp:270`），**从未置 true**；发布成功状态由 service 模块自有静态量跟踪（`A650Accelerator.cpp:793,1190` gHostPublished），与 GpuDevice 生命周期脱钩。`Published()` 恒 false。
- Stop() 与已发布服务悬垂：StartEngine 把 `this` 发布给 IOKit 客户端（`DaguGpuEntry.cpp:82-88` 记载 `gDevice = &device` 及曾经的真机悬垂 panic）；Stop()/析构不解除服务对 GpuDevice 的裸指针。真机路径靠**故意泄漏**规避（见下）。

**对象泄漏清单**：
| 对象 | 位置 | 定性 |
|---|---|---|
| `new DaguTrace / new A650Board / new GpuDevice` | `DaguGpuEntry.cpp:92-94` | **故意泄漏**（`DaguGpuEntry.cpp:87-88` 注释「故意不释放：与进程同生命周期」；此前栈对象版本曾致 `gDevice` 悬垂、GetTimestamp 读 `cp_` 垃圾值 panic） |
| `gDevice`（服务侧裸指针） | `DaguGpuEntry.cpp:82-85` 记载 | 故意（但任何未来 Stop 都会翻车，见上） |
| `A650Board::gIrq` 静态 | `A650Board.cpp:18`（`MakeIrq(io)` 赋值 `:49`） | **潜伏悬垂**：GpuDevice::Stop() 删除 `irq_`（`GpuDevice.cpp:272`）后 gIrq 仍指向已释放对象；取用器 `MakeIrq()`（`A650Board.cpp:45`）无生产调用方（grep 仅 host mock `tests/GpuMock.h:197`） |
| M2/smr/smmuctx 诊断路径上电后不关电 | `GpuDevice.cpp:130-136` 等；`CxOff` 无任何调用点 | 每次诊断入口都把 CX GDSC/时钟留在开状态（一次启动叠加多入口会重复上电） |
| `DaguGpuBringUpService::stop()` | `DaguGpuBringUpService.cpp:57-61` | 只打日志 + IOService::stop，不关 GPU、不回滚 |
| `new` 失败部分泄漏 | `DaguGpuEntry.cpp:92-95` | inference：XNU 内核 `new` 失败返回 null 不抛异常，若 trace 的 new 失败而 board/device 的 new 成功，两者泄漏 |

---

## 5. 解耦后触发链隐患（bsd_init → DaguGpuBringUpService::start → dagu_gpu_bring_up）

链（全部亲自核实）：`patches/xnu/dagu-gpu-bringup-register.patch:12-14`（bsd_init，vfsinit 后，弱符号）→ `dagu_platform_late_init`（`DaguGpuBringUpService.cpp:65-102`，登记到 IOCatalogue，provider=IOResources，score 1000）→ IOKit 匹配 → `DaguGpuBringUpService::start`（`:48-55`）→ `dagu_gpu_bring_up`（`DaguPlatformLateInit.cpp:37-45`）→ `dagu_gpu_probe_run`（boot arg 门）→ `dagu_gpu_start_run`（`DaguGpuEntry.cpp:89-114`：ProbeDevices → Init → StartGmu → StartEngine）。

| # | 隐患 | 证据 | 定性 |
|---|---|---|---|
| H1 | **失败不可见**：dagu_gpu_bring_up 返回 void，start() 恒返回 true | `DaguPlatformLateInit.cpp:37-45`；`DaguGpuBringUpService.cpp:53-54` | 任何 bring-up 失败在 IOKit 层表现为"服务已启动"；无失败码、无属性可查 |
| H2 | **失败不回滚**：StartGmu 在 `CxGdscOn/GmuClocksOn`（`GpuDevice.cpp:156-161`）之后的任何失败点（regions 校验 `:169`、smmu/cold boot/OOB `:163-186`）直接 return，电源保持开；StartEngine 同理 | `GpuDevice.cpp:156-256`；`A650Power::CxOff/GxOff` 空实现 `A650Power.cpp:105-107` | 与 `GpuDevice.h:5-6`「不做逆序回滚表」一致（文档化决策），但与参考的阶段机回滚设计（ARCHITECTURE.md:273）相反 |
| H3 | **同步阻塞 IOKit 线程**：完整 bring-up（GMU 冷启动轮询预算、OOB 最长 1 s×10000 polls，`A650GmuColdStart.cpp:735-747`）在 start() 里同步跑 | `DaguGpuBringUpService.cpp:53` | 参考刻意用独立内核线程 + 5 s 延迟（`GpuProbe.cpp:1395-1396, 34-36`）防止寄存器读挂总线拖死显示/日志线程——我方无该保护 |
| H4 | **单发登记、无重试**：`gIOCatalogue` 为 null 时直接 return 且 `registered` 保持 false（可重入），但 bsd_init 只调一次 | `DaguGpuBringUpService.cpp:67-75`；patch `:13-14` | inference：若登记时点 catalogue 未就绪，GPU 静默不起、无后续重试钩子 |
| H5 | **二次匹配无防护**：若同一 personality 被二次匹配/服务重启，`dagu_gpu_start_run` 会二次上电、二次发布；`A650Board::gIrq` 静态被第二个 board 覆盖 | `A650Board.cpp:18,49`；`DaguGpuEntry.cpp:92-94` | inference（当前单实例）；PublishAccelerator 有幂等（`A650Accelerator.cpp:935`），但 ProbeDevices/Init/StartGmu/StartEngine 无幂等 |
| H6 | 未初始化顺序：`dagu_gpu_start_run` 内 `new` 三个对象后仅判空（`:95`），若 new 返回 null，后续 new 已执行 | `DaguGpuEntry.cpp:92-95` | inference（XNU new 语义）；部分泄漏 |

---

## 6. 与 msm 开源流程的偏差（逐条 file:line）

| # | msm（Xiaomi_Kernel_OpenSource/drivers/gpu/msm/） | 我方 | 判定 |
|---|---|---|---|
| 6.1 | `gmu_start`：gdsc → clks → irq_enable → **bus 最小 BW 票** → fw_start → hfi_start → **default DCVS** → bus 票清零（kgsl_gmu.c:1609-1634） | StartGmu：CxGdscOn → GmuClocksOn → SMMU → StartColdBoot(含 HFI ctrl) → OobSet（`GpuDevice.cpp:156-185`）。无 CPU 侧 bus 票阶段；IRQ request 提前到 ProbeDevices（`GpuDevice.cpp:62`）；DCVS 票在 OobSet 内 perf 回退 7（`A650GmuColdStart.cpp:697`） | 顺序基本一致；缺 bus 票阶段、IRQ 时机提前 |
| 6.2 | fw_start COLD_BOOT：GENERAL_7 TCM retention → _load_gmu_rpmh_ucode → load_gmu_fw → CM3_FW_INIT_RESULT 清 → BOOT_CONFIG → HFI_QTBL → AHB_FENCE_RANGE → CM3_CFG=0x4052 → HFI_SFR_ADDR(chipid) → power_config → start → [quirk] gfx_rail_on → sptprac(if idle<SPTP_PC) → hfi_start（adreno_a6xx_gmu.c:1062-1158） | `A650GmuColdStart.cpp` 分阶段实现同序（阶段 1-7，`:225-560`），core 侧单点调用 StartColdBoot（`GpuDevice.cpp:182`） | 细节由 gmu 模块审计；core 侧无偏差 |
| 6.3 | `a6xx_rpmh_power_on_gpu` 仅在 SLEEP_SEQ_DONE 置位时发唤醒，否则直接 return 0（adreno_a6xx_gmu.c:432-440） | `A650GmuColdStart.cpp:287-294` 注释宣称「冷启动不做 RSC 唤醒请求」并警告唤醒会把 RSC 留在错误状态，但 `:309-319` 代码紧接着执行 REQ=BIT(1) 完整唤醒握手 | **注释与代码矛盾**（arch-audit P0#5 记录的同名修复未落进这段注释）——真机已工作，判定为注释错、代码对（参考项目同样执行完整握手，`:300`） |
| 6.4 | oob_set：set=BIT(30-req*2)、check=BIT(31-req)、轮询 GMU2HOST_INTR_INFO、清 GMU2HOST_INTR_CLR（adreno_a6xx_gmu.c:598-636）；gfx_rail_on 先写 BOOT_SLUMBER_OPTION/GX_VOTE_IDX/MX_VOTE_IDX 再 oob（:875-889） | OobSet 用 HFI msg30 GX_BW_PERF_VOTE 替代寄存器投票（`A650GmuColdStart.cpp:686,697-707`），随后 HOST2GMU_INTR_SET bit30/bit31 握手（`:729-750`） | 方式不同、语义等价（HFI 路径 vs quirk 寄存器路径） |
| 6.5 | GBIF_HALT 在 GMU 启动前清一次（adreno_a6xx_gmu.c:380-381），hw_init 再清 | 冷启动不清（`A650GmuColdStart.cpp:497-503` 注释：GX 未上电时不可写），改在 `A650Cp::HwInit` 清（`A650Cp.cpp:222-223`） | 时机不同（msm 两次/我方一次），有注释背书 |
| 6.6 | zap 在 CP_SQE_CNTL=1 + CP init **之后**加载（adreno_a6xx.c:895-901），随后 set_unsecured_mode（:905-906） | CP 先于 ZAP（`GpuDevice.cpp:217-253`）顺序一致；但 ZAP 本身跳过（`A650Board.cpp:56`），unsecured 靠非安全启动（ARCHITECTURE.md:59 RBBM_SECVID_TRUST_CONTROL=0），msm 是 CP_SET_SECURE_MODE(0) | 我们没有（明示跳过） |
| 6.7 | sptprac：idle_level < GPU_HW_SPTP_PC 才 enable（adreno_a6xx_gmu.c:1152-1153） | 同判据，返回 Ok 不写寄存器（`A650GmuColdStart.cpp:541-550`） | 一致 |
| 6.8 | hwcg：a6xx_hwcg_set 49 项（adreno_a6xx.c:285-327，调用点 :428） | 缺失 | 他们有我们没有（等效 hwcg=0 语义） |
| 6.9 | CP_PROTECT：a6xx_protect_init（adreno_a6xx.c:181-185，调用点 :611；39 项见参考 GpuProbe.cpp:572-585） | 全树无 CP_PROTECT 写（grep 0x850/protect 仅 irq 状态解码 `A650Irq.cpp:51`） | 他们有我们没有：CP 保护范围未启用 |
| 6.10 | UCHE/UBWC/VBIF：a6xx_start（adreno_a6xx.c:430-499：VBIF 表、PERFCTR busy、UCHE 三个基址、UCHE_FILTER/CACHE_WAYS、PC_DBG_ECO、UBWC 配置局部量 uavflagprd_inv/amsbc/rgb565_predicator :418-420） | 仅 ROQ/MEM_POOL/AHB_CNTL（`A650Cp.cpp:224-228`） | 他们有我们没有：GMEM/UBWC/UCHE 窗口未编程，Turnip 渲染路径缺前置（参考实现注释 `GpuProbe.cpp:608-611` 记过 hwcg 缺失时 shader 全零的教训） |
| 6.11 | IRQ 使能：a6xx_gmu_irq_enable（adreno_a6xx_gmu.c:664，挂 :1769） | 无 GIC，轮询（`A650Board.cpp:48`） | 方式不同 |

---

## 7. 硬件契约风险

| # | 风险 | 证据 | 定性 |
|---|---|---|---|
| R1 | **GMU 运行中第二次 SMMU 全局复位**：StartEngine 重调 `smmu_->Start()`（`GpuDevice.cpp:204`，StartGmu 已调过 `:163`），而 `A650Smmu::Start` 无条件写 GFSR/TLBIALLH/NSNH（`A650Smmu.cpp:100-102`）与 sCR0（`:113`）——此时 GMU 已运行、GX 已上电、页表/CB0 已使能 | 当前真机可工作（code_fact：重复执行同值写）；inference：这是序列冗余隐患，TLBIALL 冲刷运行中翻译表后 StartEngine 未重新 Map/InitContext | P2 |
| R2 | 强制物理连续 / 单 arena / 轮询中断 / writeback 丢弃 | 上下文 §5 已确证（service/smmu 模块） | 已知 |
| R3 | **GX 恒顶档**：`perf_index` 生产代码零赋值（唯一赋值在 host mock `tests/GpuMock.h:149`），`GpuPlatformData d{}` 默认 0 → OobSet 回退 7（`A650GmuColdStart.cpp:697`）→ GX 恒 670 MHz，无 boot-arg 控制（参考 `GpuProbe.cpp:442-444` tb371fc-gpu-perf 可选） | code_fact | P3 |
| R4 | 无写保护矩阵：参考 wr() 白名单拒绝阶段外写（`GpuProbe.cpp:137-152`）；我方 GpuIo::Write 无门禁，误写即直通硬件 | code_fact | P3（架构保障缺失） |
| R5 | 诊断路径上电不关电（M2/smr/smmuctx），多次进入会重复上电 | `GpuDevice.cpp:130-136`；CxOff 无调用点 | P3 |

---

## 8. 逻辑缺陷清单（对抗式结论）

| # | 缺陷 | 证据 | confidence |
|---|---|---|---|
| B1 | **4 处不可达代码**：`trace_.Report(...)` 全部位于 `return` 之后 | `GpuDevice.cpp:70, 102, 189, 265`（且 Report 在 diag off 时本身空操作，`diag/DaguTrace.cpp:32`） | code_fact |
| B2 | 冗余判空：`if (!gmu_)` 出现两次（`GpuDevice.cpp:151` 与 `:180`）；`if (!smmu_)` 在电源已开后检查（`:162`），失败不回滚（H2） | code_fact |
| B3 | **StartEngine 吞错误**：PublishAccelerator 失败仅打日志（`GpuDevice.cpp:254-258`「失败不致命」），SelfTestSubmitPath 结果被丢弃（`:260-261`），函数恒返回 Ok（`:264`）→ `dagu_gpu_start_run` 返回值对上层无诊断价值 | code_fact |
| B4 | `Probe()` 与 `ProbeDevices()` 重复实现 Load/MakeIo/Map（`GpuDevice.cpp:12-30` vs `:32-71`）；`board_.Load` 在 m1 路径与 start 路径各调一次 | code_fact |
| B5 | `GpuDevice.h:27` 注释「不碰 SMMU/CP」与 StartGmu 实现矛盾（`:163-178` 写 SMMU）；`GpuDevice.h:29`「ZAP → OOB clear → GX」与 StartEngine 实现矛盾（无 OOB clear/GX） | code_fact |
| B6 | `DaguGpuStubs.cpp:2-16` 头注释三处与代码相反（见 §3） | code_fact |
| B7 | StartGmu regions 校验（`GpuDevice.cpp:169`）失败时电源已开（CxGdscOn/GmuClocksOn 已执行 `:156-161`）→ 电源泄漏 | code_fact |
| B8 | Stop() 删除顺序本身安全（cp 持 io/smmu 引用先删、gmu 持 memory 引用先删，`GpuDevice.cpp:272-279`），但不解除 IOKit 发布、不下电 | code_fact |
| B9 | `A650KernelIo::descs_[index] = nullptr`（`A650KernelIo.cpp:38`）：descs_ 数组永不被填充，Unmap 里对它的遍历是死代码 | code_fact |

---

## 9. 证据表（关键 file:line 汇总）

| 结论 | 文件:行 | 类型 |
|---|---|---|
| 阶段机已删除 | `package/Gpu/include/GpuDevice.h:4`；`include/GpuTrace.h:2-3` | code_fact |
| 设计 13 阶段表 | `package/Gpu/ARCHITECTURE.md:70-85` | code_fact |
| 阶段机删除前四宗罪 | `_work/modules/gpu/arch-audit-2026-12-03.md:19-22` | code_fact |
| StartGmu 手写序列 + 双 SMMU Start | `core/GpuDevice.cpp:154-204` | code_fact |
| trace_.Report 不可达 ×4 | `core/GpuDevice.cpp:70,102,189,265` | code_fact |
| Stop() 只删对象 | `core/GpuDevice.cpp:268-280` | code_fact |
| GxOff/CxOff 空实现 | `power/A650Power.cpp:100-107` | code_fact |
| published_ 从未置 true | `core/GpuDevice.cpp:270`（唯一赋值点）；`service/A650Accelerator.cpp:793,1190` | code_fact |
| 故意泄漏 + 悬垂 panic 前科 | `kernel/DaguGpuEntry.cpp:82-95` | code_fact |
| boot arg 分发 + 空壳入口 | `kernel/DaguGpuStubs.cpp:153-194` | code_fact |
| 空壳入口仍被调用 | `kernel/DaguPlatformLateInit.cpp:41-44` | code_fact |
| void 失败链 + start 恒 true | `kernel/DaguPlatformLateInit.cpp:37-45`；`kernel/DaguGpuBringUpService.cpp:48-55` | code_fact |
| 登记无重试 | `kernel/DaguGpuBringUpService.cpp:67-75`；`patches/xnu/dagu-gpu-bringup-register.patch:12-14` | code_fact + inference |
| MakeZap 恒 null / 死分支 | `board/a650/A650Board.cpp:56`；`core/GpuDevice.cpp:242-253` | code_fact |
| 无 GIC 轮询 | `board/a650/A650Board.cpp:48`；`irq/A650Irq.h:4-9` | code_fact |
| A650BootArgs 无生产调用方 | `board/a650/A650BootArgs.cpp:6-18`；唯一调用 `tests/gpu_host_tests.cpp:264` | code_fact |
| perf_index 生产零赋值 | grep 全树；唯一赋值 `tests/GpuMock.h:149`；回退 7 `gmu/A650GmuColdStart.cpp:697` | code_fact |
| hwInit 最小集 | `cp/A650Cp.cpp:218-235` | code_fact |
| 缺 hwcg/UCHE/UBWC/CP_PROTECT | grep 全树无命中（对照参考 `refs/.../GpuProbe.cpp:572-685`） | code_fact |
| RSC 注释与代码矛盾 | `gmu/A650GmuColdStart.cpp:287-319` | code_fact |
| OobSet=HFI msg30+OOB | `gmu/A650GmuColdStart.cpp:675-757` | code_fact |
| 参考 wr 白名单 | `refs/other/SM8250_UniXNU-tb371fc/package/Tb371fcGpu/GpuProbe.cpp:137-152` | code_fact |
| 参考 5s 延迟独立线程 | `GpuProbe.cpp:1395-1396, 34-36` | code_fact |
| msm gmu_start 顺序 | `refs/dagu/Xiaomi_Kernel_OpenSource/drivers/gpu/msm/kgsl_gmu.c:1609-1634` | code_fact |
| msm fw_start 顺序 | `.../adreno_a6xx_gmu.c:1062-1158` | code_fact |
| msm oob_set / gfx_rail_on | `.../adreno_a6xx_gmu.c:598-636, 875-889` | code_fact |
| msm zap 时机（CP 后） | `.../adreno_a6xx.c:895-906` | code_fact |
| msm hwcg / protect | `.../adreno_a6xx.c:285-327, 428, 181-185, 611` | code_fact |
| msm UCHE/VBIF/UBWC 配置 | `.../adreno_a6xx.c:430-499, 418-420` | code_fact |
| msm rpmh 唤醒跳过条件 | `.../adreno_a6xx_gmu.c:432-440` | code_fact |
| 参考 rpmhVoteDdr / gxOn / zapLoad / gpuInterrupt | `GpuProbe.cpp:387-439, 441-463, 904-994, 1021-1039` | code_fact |

---

## 10. top_issues（按严重度）

见审计回复对象的 `top_issues` 字段（≤8 条，P0→P3）。

## 11. missing_nodes（方向③：本模块缺失的系统节点）

见审计回复对象的 `missing_nodes` 字段。
