# GPU 架构审计报告：模块 smmu-vm（SMMU / 页表 / BO 内存 / VM 语义）

- 审计对象：`package/Gpu/smmu/A650Smmu.cpp`(478)、`A650SmmuPageTable.cpp`(233)、`A650Smmu.h`(62)、`A650SmmuPageTable.h`(90)、`package/Gpu/memory/A650Memory.cpp`(136)，及调用方 `service/A650BoArena.cpp`、`service/A650Accelerator.cpp`、`core/GpuDevice.cpp`、`cp/A650Cp.cpp`、`gmu/A650GmuColdStart.cpp`、`kernel/DaguGpuEntry.cpp`（仅引用其与 SMMU 的交互行）。
- 参考实现：`refs/other/SM8250_UniXNU-tb371fc/drivers/Adreno650/{NativeAdrenoSmmuContext,NativeAdrenoSmmuMemory,NativeAdrenoVm,NativeAdrenoVm.h}.cpp` + `drivers/ArmSmmu4K/ArmSmmu4KContext.c`。
- msm 流程基准：`refs/dagu/Xiaomi_Kernel_OpenSource/drivers/iommu/{arm-smmu.c,arm-smmu-regs.h}`、`drivers/gpu/msm/kgsl_iommu.c`。
- 全部结论亲自读到并标注 `file:line`；`code_fact` = 读到的事实，`inference` = 推断。
- 路径缩写：`S=` `package/Gpu/smmu/`，`A=` `package/Gpu/`，`M=` `drivers/iommu/`（msm 仓），`R=` 参考仓 `drivers/`。

---

## 1. 摘要（含与共享上下文的冲突核对）

本模块的 SMMU 寄存器编程（sCR0/SMR/S2CR/CBAR/TCR/MAIR/SCTLR）与 msm `arm_smmu_device_reset`、`arm_smmu_write_context_bank` 及参考 ArmSmmu4K kit 的逐位对齐程度高，且真机已证明 bring-up 流程可用（上下文 §5）。但**页表/映射层（A650SmmuPageTable + A650BoArena）是一个"带固定槽位的单页表构建器"，不是参考实现那种带生命周期与失败状态机的每上下文 VM**。本模块最严重的问题集中在四个面：

1. **零并发保护**（P0）：单客户端准入只挡住"第二个进程"，挡不住"同一客户端的第二个线程"；页表结构（`l2_count_/l3_count_/pool_used_`）在无锁状态下可被并发 Map/Unmap 撕裂，Submit 同步等 fence 期间另一线程 BoFree 可直接释放 GPU 正在读的物理内存。
2. **失败无回滚、卸载静默**（P0/P1）：Map 中途槽位耗尽留下半映射；Unmap 是 `VOID`，失败被吞掉，Free 在"PTE 可能仍在"的状态下释放物理内存。
3. **活页表被当调试黑板**（P1）：每次 Map 都在热路径往 root 表 `[0x1fe]` 写魔数。
4. **硬上限不可逆**（P1）：L2/L3 表永不回收，96 个 L3 槽是进程生命周期内的硬上限，耗尽后所有新映射永久失败。

**与共享上下文"已确证事实"的冲突核对：**
- 上下文 §5 说"SMMU 只有一种叶子属性（writeback 被丢弃）"——实读确认（`A650BoArena.cpp:148` 丢弃 writeback/shareability；`A650SmmuPageTable.h:24-26` 只有 AttrIndx=0 一种缓存类），但叶子编码实际有**两种**（priv 0xE03 / unpriv 0xE43，同为 NC）。属粒度差异，不构成冲突，报告按实读口径写。
- 上下文说"页表 L3 槽位已扩到 96"——确认（`A650SmmuPageTable.h:70`）。
- `ARCHITECTURE.md:105` 宣称"SMR/S2CR/CB0 读回一致、`CBn_FSR` 为 0、`Unmap` 后 TLBIALL"——实读确认代码存在，但补充两点新发现：①map/unmap 路径写 TLBSYNC 后**不轮询 TLBSTATUS**；②`Unmap` 返回 VOID，失败静默。
- 无与上下文冲突的硬事实；下述各项均为新证据或对已知缺口的机制级确认。

---

## 2. 模块现状（code_fact 骨架）

- 接口：`GpuSmmu`（`A/include/GpuSmmu.h:11-16`）定义 `Probe/Start/InitContext/Map/MapUnpriv/Describe/Unmap(VOID)/Reset`。
- 实例：`GpuDevice` 持有单例 `smmu_`（`A/core/GpuDevice.cpp:47`）；BO 侧是全局单例 `gArena`（`A/service/A650Accelerator.cpp:56`）。
- 生命周期：`Start()`（sACR 解锁 + GFSR/TLBI/sCR0）→ `Map×4`（GMU 四区）→ `InitContext()`（SMR/S2CR/CB0）→ GMU 冷启动（`A/core/GpuDevice.cpp:158-175`）；CP 启动后再 `MapUnpriv×4`（`A/cp/A650Cp.cpp:367-370`）。
- 页表：单根 + 固定 8 L2 / 96 L3 槽，来自一个物理连续、非缓存映射的 105 表池（`A650SmmuPageTable.h:66-73`；`S/A650SmmuPageTable.cpp:44-51`）。
- 全部 6 条流路由（SID 0/1/5 + TBU1 变体 0x400/0x401/0x405）指向 CB0、ASID=1（`S/A650Smmu.cpp:389-398, 427`）。

---

## 3. 重点问题逐一分析

### 3.1 页表模型：固定 96 槽 vs 参考的每上下文分配模型

**code_fact**
- 我方：一张全局页表，L2 槽 8、L3 槽 96，表池 105 页；`GetL2/GetL3` 线性扫描 key 数组；槽耗尽返回 nullptr → `Map` 返回 `MemoryFailed`（`S/A650SmmuPageTable.cpp:145-157, 183-189`）。
- 参考：`NativeAdrenoVm` 每上下文两张 region（lower/upper）、每映射一条 record（`{memory,handle,iova,spans,permissions,writeback,shareability,jobs}`，`R/Adreno650/NativeAdrenoVm.h:36-41`），对象上限 16384（`NativeAdrenoVm.h:30-31`），表内存来自 `NativeAdrenoMemory` 页段池并 `holdForDevice`（`R/Adreno650/NativeAdrenoSmmuMemory.cpp:20-40`）。
- msm kgsl：每 pagetable 一个 `struct kgsl_pagetable`，每进程独立（`M/gpu/msm/kgsl_iommu.c:1824-1846` 的 `kgsl_iommu_map` 以 pagetable 为第一参数）。

**inference（缺陷）**
- 96 槽 = 192 MiB 去重后的 2 MiB 窗口总量。Unmap 只清叶子、从不释放 L3（`S/A650SmmuPageTable.cpp:193-211`），`Free()` 只在析构时整体复位。因此槽位是**进程生命周期内单调消耗**：一个长命 render server 反复映射不同 iova 后，Map 永久失败（`GetL3` 的 `l3_count_ >= kL3Slots` 分支）。参考实现有对应的页表页回收（`ArmSmmu4KLiveUpdateContextBatch` 按 span 增删，`NativeAdrenoVm.cpp:342-345, 389`）。
- 槽位耗尽日志里仍写"这里固定 16 个槽位（=32 MiB）"（`S/A650SmmuPageTable.cpp:149-152`）——注释陈旧（实为 96）。

**三分类**：我们有但方式不同（固定槽位池 vs 动态页段池）；参考有我们没有（每上下文地址空间、handle→record 元数据、表页回收）。

### 3.2 缓存属性：叶子 AttrIndx/MAIR 与 writeback 丢弃

**code_fact**
- 叶子只有两种编码，均为 `AttrIndx=0` → `MAIR0=0xFF44` 的 Attr0 = Normal Non-Cacheable（`S/A650SmmuPageTable.h:24-26`；`S/A650Smmu.cpp:432`）。
- `A650BoArena::Map` 显式丢弃 `writeback`、`shareability`（`A/service/A650BoArena.cpp:148`），注释"叶子属性目前只有一种非特权叶子"。
- BO 的 CPU 视图同样非缓存（`kIOMapInhibitCache`，`A/service/A650BoArena.cpp:106`、`A/service/A650Accelerator.cpp:214`），CP 缓冲同样非缓存（`A/cp/A650Cp.cpp:146-154`）。
- 参考实现有 16 类属性（`aliasClass = writeback|shareability<<1|priv<<3`，`R/Adreno650/NativeAdrenoVm.cpp:29-31`），并有一个板级 quirk：`native_adreno_io_coherent` 为真时 writeback 映射免维护（`coherentMapping()`，`NativeAdrenoVm.cpp:9-27`）；表 walk 本身也有 `native_adreno_smmu_coherent_walk` 板级开关（`R/Adreno650/NativeAdrenoSmmuContext.cpp:4-7`）。
- msm kgsl：仅当分配带 `KGSL_MEMFLAGS_IOCOHERENT` 时才加 `IOMMU_CACHE`（`M/gpu/msm/kgsl_iommu.c:1813-1815`），默认非缓存。

**结论**
- **writeback=1 被丢弃不是正确性缺陷**（SM8250 kgsl SMMU 无 dma-coherent 契约，默认非缓存正是 msm 行为；全链路 CPU/GPU 均 NC，天然一致），**但它是能力缺口**：客户端显式请求的 cached-coherent 类无法表达，所有 BO 走 NC，损失带宽；且当将来 SMMU walk 或内存改为 WB 时，需要参考实现那套 per-class 叶子 + 提交路径维护（见 missing_nodes #10）。
- 另一个语义缺口：`shareability=2/3` 被校验但同样丢弃（`A650BoArena.cpp:137` 只做范围校验）——叶子 SH 恒为 outer（`A650SmmuPageTable.h:27-28` 注释）。

**三分类**：我们有但方式不同（单一 NC 类 vs 16 类矩阵 + quirk）；我们做错了（丢弃显式请求而不回退/不记账——客户端拿到成功返回但拿不到其请求的属性语义）。

### 3.3 Unmap + TLBIALL 正确性与并发

**code_fact**
- Unmap 顺序正确：清叶子（`S/A650SmmuPageTable.cpp:193-211`）→ `Flush()` → CB0 TLBIALL(0x8000+0x618) → TLBSYNC(0x8000+0x7f0)（`S/A650Smmu.cpp:171-184`）。
- **TLBSYNC 后不轮询 TLBSTATUS**（`S/A650Smmu.cpp:178-181`；对照 `InitContext` 里的轮询 `S/A650Smmu.cpp:457-466`）。msm 每次同步都轮询 `sTLBGSTATUS.GSACTIVE`（`M/iommu/arm-smmu.c:1570-1594`，上下文同步走 `arm_smmu_tlb_sync_context` 1608-1618）；参考 kit 的 `ArmSmmu4KSyncContextTlb` 带 `poll_budget`（`R/Adreno650/NativeAdrenoVm.cpp:442-450`）。
- `Start()` 的全局 TLBIALLH/NSNH 之后**没有全局 sTLBGSYNC**（`S/A650Smmu.cpp:98-111`）；msm 在写 sCR0 前先 `arm_smmu_tlb_sync_global`（`M/iommu/arm-smmu.c:4909-4910` 之后 `4939`）。
- **并发**：整个 `package/Gpu` 内没有任何锁（grep 无 `IOSimpleLock/IORecursiveLock/IOCommandGate/IOLock`）。`externalMethod→run→runInner` 直接分派（`A/service/A650Accelerator.cpp:339-345, 384-400`）。单客户端准入只有 `__sync_fetch_and_add(&gPluginClientsLive,1)!=0 → kIOReturnBusy`（`A/service/A650Accelerator.cpp:767-773`）——**单客户端 ≠ 单线程**。
- 参考实现的对应保护：`record->jobs` 计数，unmap 时 `if(record->jobs)return kIOReturnBusy`（`R/Adreno650/NativeAdrenoVm.cpp:363`），头文件明确"Serialize all methods, table updates and submission under the DRIVER gate"（`NativeAdrenoVm.h:16`）。

**结论（对抗式）**
- 单客户端准入**确实掩盖了竞态**，且掩盖得不完整。可达场景（inference，机制成立）：
  - 同一插件进程的两个线程并发 `BoMap`：`GetL3` 两次读到同一 `l3_count_`，`AllocTable(&l3_[N])` 两次执行，后写覆盖前写 → 丢一张表、池计数与 key 数组被撕裂 → GPU 走表读到半新半旧结构。
  - 线程 A `Submit`（同步等 fence，`A/service/A650Accelerator.cpp:538-546`）期间线程 B `BoFree`：`Free` 先 `Unmap` 再 `IOFreeContiguous`（`A/service/A650BoArena.cpp:194-203`），CP 仍在读该 IB → GPU 读已释放物理内存 → 数据破坏。
  - 参考实现同时具备：unmap 对在飞 job 返回 Busy、提交前 `invalidateTlb/publishMapped`（`NativeAdrenoVm.cpp:442-478`）、失败时 quarantine（`NativeAdrenoVm.cpp:100-115`）。我方三者皆无。
- TLBIALL 本身是全量失效（正确但粗粒度）；由于不等待 TLBSYNC，且不存在锁，**"映射变更已对硬件生效"这一断言在代码层面没有保证**——目前靠单线程事实 + 轮询时序侥幸成立。

**三分类**：我们做错了（无锁 + 无同步等待）；他们有我们没有（jobs 计数、DRIVER gate、分页 TLB 失效）。

### 3.4 SMR/S2CR/CB 编程与 msm 对照（逐条）

| 项 | 我方（file:line） | msm（file:line） | 判定 |
|---|---|---|---|
| sCR0：GFRE/GFIE/GCFGFRE/GCFGFIE、VMIDPNE\|PTM、~CLIENTPD、~FB、~BSU、SHCFG=NSH | `S/A650Smmu.cpp:23-33, 109-118` | `M/iommu/arm-smmu.c:4915-4936`，位定义 `arm-smmu-regs.h:28-40` | **一致**（位逐一对上） |
| skip-init 下跳过 SMR/S2CR/CB 重置、仍执行 GFSR/TLBI/sCR0 | `S/A650Smmu.h:9-11`、`S/A650Smmu.cpp:98-118` | `M/iommu/arm-smmu.c:4903-4908`（只跳过 SMR/S2CR/CB） | 一致 |
| GFSR W1C 清除 | `S/A650Smmu.cpp:100-101` | `M/iommu/arm-smmu.c:4894-4896` | 一致 |
| 全局 TLBI 后的全局同步 | **无**（`S/A650Smmu.cpp:103-104` 直接写 sCR0） | `M/iommu/arm-smmu.c:4939` `arm_smmu_tlb_sync_global` | **偏差** |
| SMR 格式：`id | mask<<16`，非 EXIDS 置 VALID(bit31) | `S/A650Smmu.cpp:393-394` | `M/iommu/arm-smmu.c:2861-2869`；`SMR_VALID(1<<31)/SMR_MASK_SHIFT=16/SMR_MASK_MASK=0x7FFF`（`arm-smmu-regs.h:109-113`） | 一致 |
| S2CR 格式：type<<16 | cbndx | SHCFG_NSH<<8，EXIDS 置 EXIDVALID | `S/A650Smmu.cpp:360-361` | `M/iommu/arm-smmu.c:2871-2883`；`S2CR_EXIDVALID(1<<10)`（`arm-smmu-regs.h:118`） | 一致 |
| **写序**：先 SMR 后 S2CR | `S/A650Smmu.cpp:393-396` | `arm_smmu_write_sme` 先 S2CR 后 SMR（`M/iommu/arm-smmu.c:2885-2890`） | **偏差**（当前因预清 FAULT + 无流量窗口而安全；运行时重定向时会暴露） |
| 未匹配槽：SMR=0、S2CR=FAULT | `S/A650Smmu.cpp:362-370` | `s2cr_init_val`：`disable_bypass ? FAULT : BYPASS`，默认 `disable_bypass=true`（`M/iommu/arm-smmu.c:137, 178-181`） | 一致 |
| NUMSMRG 解析 | `num_smr = id0 & 0xff`（`S/A650Smmu.cpp:358`） | `size = (id >> ID0_NUMSMRG_SHIFT) & ID0_NUMSMRG_MASK`，NUMSMRG 在 [7:0]（`M/iommu/arm-smmu.c:5411`，`arm-smmu-regs.h:74-75`），`num_mapping_groups = size`（`5435`） | 一致（是"个数"，我方注释正确） |
| EXIDS 检测位 | `id0 & (1<<8)`（`S/A650Smmu.cpp:357`） | `ID0_EXIDS (1<<8)`（`arm-smmu-regs.h:73`） | 一致 |
| CB 寄存器映像：CBAR=0x1F300、CBA2R=1、TCR2=0x38011、TCR=0x80802020、MAIR0=0xFF44、SCTLR=0x1167、TTBR0=ASID<<48|Root | `S/A650Smmu.cpp:405-450` | kit 权威值逐字段一致：`R/ArmSmmu4K/ArmSmmu4KContext.c:45-58`（含 SCTLR=0x1067|stall<<7|continue<<8，我方 continue=1 → 0x1167）；msm 侧 CBAR stage-1 加 `BPSHCFG_NSH|MEMATTR_WB`（`M/iommu/arm-smmu.c:2322-2334`，`CBAR_S1_MEMATTR_WB=0xf` `arm-smmu-regs.h:148`） | 数值一致；但**我方硬编码、不校验**（见 3.6） |
| CB 写序：TCR2→TCR→TTBR→MAIR→SCTLR(M 最后) | `S/A650Smmu.cpp:423-450` | `M/iommu/arm-smmu.c:2307-2396`（CBA2R→CBAR→TTBCR2→TTBCR→TTBR→MAIR→SCTLR） | 一致（msm 强调"TTBCR 必须先于 TTBR"，我方满足） |
| SCTLR.CFCFG（stall） | 0（no-stall）+ HUPCF=1（`S/A650Smmu.cpp:421, 450`） | msm 默认 `SCTLR_CFCFG` 置位（`arm-smmu.c:2364`），kgsl 域传 `DOMAIN_ATTR_FAULT_MODEL_NO_STALL` 才清除 | 与 kit 的 `stall_on_fault=0, continue_after_fault=1` 一致；与 msm 默认相反（kgsl 实际按域属性）——**需注明** |
| 未匹配流（USFCFG） | 不写 bit10（沿用旧值） | `disable_bypass` 时置 `sCR0_USFCFG`（`M/iommu/arm-smmu.c:4922-4925`） | **偏差**：我方未置 USFCFG，未匹配流行为实现定义（结合 SID 4 未路由，见 §3.7/#6） |
| CB_ACTLR.CPRE（MMU-500 errata #841119/#826419） | 不碰 | 非 skip-init 路径清除（`M/iommu/arm-smmu.c:4870-4887`） | skip-init 下 msm 也不做；但**我方 CB0 从旧状态接管，无法确认 CPRE 现状**（残余风险，inference） |

### 3.5 故障处理：解码后有路径吗？

**code_fact**
- 只有日志 + 局部 W1C：`A650GmuAdapter::DumpSmmuFault` 读 GFSR/FSR/FAR/FSYNR 并打印，**不 W1C 清 FSR**（`A/gmu/A650GmuColdStart.cpp:469-489`）；CP 超时诊断解码 FSR 位 + FSYNR0 后 W1C 清 FSR 并返回 `Timeout`（`A/cp/A650Cp.cpp:327-350, 439-455`）。
- `GetStatus` 只上报 CP 的 faults/suspends，与 SMMU 无关（`A/service/A650Accelerator.cpp:555-565`）。
- 无任何"故障 → 复位/quarantine/回滚"路径。sCR0 已使能 GFRE/GFIE/GCFGFRE/GCFGFIE（`S/A650Smmu.cpp:110-111`），但无 GIC 接线、无轮询消费点（除上述两个失败诊断路径）。
- 参考实现有系统化节点：`faultState()` 读 FSR/FAR(lo,hi)/FSYNR0（`R/Adreno650/NativeAdrenoVm.cpp:489-499`）、`observe()` 周期校验 context image（`NativeAdrenoVm.cpp:83-91`）、`fail()` 会 quarantine 全部映射并 `ArmSmmu4KFaultStreams` 把自有流切成 FAULT（`NativeAdrenoVm.cpp:100-115`）、`ArmSmmu4KValidateContextReadback` 逐字段比对（`R/ArmSmmu4K/ArmSmmu4KContext.c:58-90`）。

**结论**：**解码后没有处理路径，只有日志**（GMU 侧还不清粘滞 FSR，后续轮询会反复看到旧故障）。这在 Submit 上线后是不可接受的：一个 translation/permission fault 只留日志，客户端无从得知，GPU 继续以损坏状态运行。参考的 quarantine 状态机（poison 后所有方法拒绝服务）是整个失败模型的核心，我方缺整块。

**三分类**：他们有我们没有（faultState/quarantine/observe）；我们做了但方式不同（日志 + 局部 W1C vs 系统化读取）。

### 3.6 硬编码 CB 映像与"从 ID2 推导"的名存实亡

**code_fact**
- `VtcrFromId2` 读 IAS 用了 **id2 bits[3:0]**（`S/A650Smmu.cpp:64`）；SMMUv2 ID2 的 IAS 在 **[11:8]**（kit：`width_bits((c->id2>>8)&15)`，`R/ArmSmmu4K/ArmSmmu4KContext.c:36`）；头注释同样错（`S/A650Smmu.h:15` 写"ID2 bits0-3=IAS, 4-7=OAS"）。ID2[3:0] 是保留位（恒 0）→ `ias` 恒等于 32，ias 校验分支永远为真。
- `VtcrFromId2` 的返回值在 `InitContext` 里只当非零门用（`S/A650Smmu.cpp:342-344`），结果被丢弃——**真正的 CB 编程走硬编码**：TCR2=0x38011（内含 PS=36 位输出假设）、TCR=0x80802020、CBAR=0x1F300、SCTLR=0x1167（`S/A650Smmu.cpp:423-450`）。
- TTBR1 写入把 ASID 放在低字位 [31:16]（`S/A650Smmu.cpp:430-431`：`(kAsid << 16)` 写 cb+0x28），与注释"ASID 在 [63:48]"自相矛盾；正确位置是 TTBR1[63:48]（kit：`v.ttbr1 = asid<<48`，`ArmSmmu4KContext.c:57`）。靠 EPD1=1（TCR bit23）永不走 TTBR1 掩盖。
- 写完 CB 后没有任何回读校验（对照 kit 的 `ArmSmmu4KValidateContextReadback`，含 SMMU 只读位的宽容逻辑，`ArmSmmu4KContext.c:58-90`；我方 `InitContext` 结尾只打印不回判，`S/A650Smmu.cpp:468-475`）。

**结论**：如果这块 SoC 的 OAS 不是 36 位（或换了板），代码既不检测也不适配——`VtcrFromId2` 这个"硬件自描述"入口因位段读错而形同虚设，编程值靠硬编码。当前真机 OK（inference：OAS=36 的假设与实测工作一致）。

**三分类**：我们做错了（位段读错 + 硬编码不校验 + TTBR1 写错位置）。

### 3.7 多上下文（每进程页表）迁移可行性

要动的点（全部 code_fact 定位）：

1. **A650Smmu**：单 `pt_` 成员（`S/A650Smmu.h:53`）、ASID 硬编码 `kAsid=1`（`S/A650Smmu.cpp:427`）、6 条流固定指向 CB0（`S/A650Smmu.cpp:389-398`）。→ 需 per-client 页表对象、ASID 分配器、运行时 SMR/S2CR 重定向（此时 §3.4 的"先 SMR 后 S2CR"写序与"无 TBU 静默"会变成真实缺陷）。
2. **A650SmmuPageTable**：需多实例；且当前无重叠检测（Map 静默覆写 PTE，`S/A650SmmuPageTable.cpp:188`）、无表回收（§3.1）——每进程页表会放大这两个缺陷。
3. **A650BoArena**：全局单例（`A/service/A650Accelerator.cpp:56`）、单 VA 窗口（`A/service/A650BoArena.h:32-33`）、无 per-client BO 记账（`ARCHITECTURE.md:439` 自己列出待办"按 client 记账它分配的 BO，clientClose 时统一 Unmap + Free"）。
4. **A650Accelerator**：单客户端 gate（`A650Accelerator.cpp:767-773`）与 `clientClose` 不回收（`A650Accelerator.cpp:236-244` 只 terminate）。
5. 缺失的基础件（参考实现已有）：handle→mapping 索引（`R/Adreno650/NativeAdrenoVm.h:53-55`）、overlap/alias preflight（`NativeAdrenoVm.cpp:184-185, 313`）、unmap 按 record 校验（`NativeAdrenoVm.cpp:376-385`）、失败 quarantine（`NativeAdrenoVm.cpp:100-115`）。

结论（inference）：现有单例结构迁移到每进程页表的改动面 = SMMU 层（多 root/ASID/运行时路由）+ 页表层（多实例/回收/重叠检测）+ arena 层（per-client）+ 服务层（锁 + clientClose 回收 + 单客户端 gate 放宽）。按参考实现的最小语义，至少需要先补齐"映射元数据 + 锁 + 失败状态机"三件，否则多上下文只会把 §3.1/§3.3 的缺陷放大。

---

## 4. 三分类完整清单

### 4.1 他们有我们没有

| # | 能力 | 参考证据 | 我方现状证据 |
|---|---|---|---|
| 1 | 每上下文地址空间（handle→record、16384 对象上限、lower/upper 两 region） | `R/Adreno650/NativeAdrenoVm.h:30-41` | 单全局页表 `S/A650Smmu.h:53` |
| 2 | 映射重叠预检（IOVA 区间二分 `rangeAt`） | `R/Adreno650/NativeAdrenoVm.cpp:184-185` | 无；Map 静默覆写 `S/A650SmmuPageTable.cpp:188` |
| 3 | 物理别名/属性类冲突检查（16 类 aliasClass） | `R/Adreno650/NativeAdrenoVm.cpp:29-31` | 无（单属性类使别名天然一致，但无任何检查） |
| 4 | 失败 quarantine/poison 状态机（每步失败即 poison，后续全拒） | `R/Adreno650/NativeAdrenoSmmuContext.cpp:11,26,30,41`；`NativeAdrenoVm.cpp:100-115` | 无；Map 半失败返回后状态照常服务 |
| 5 | 页表审计 + 更新前后验证 | `R/Adreno650/NativeAdrenoSmmuMemory.cpp:35-36`；`ArmSmmu4KValidateContextReadback` | 只有 `Describe/DumpL3Range` 诊断（`S/A650Smmu.cpp:295-335`），无自动校验 |
| 6 | 分页级 TLB 失效（小映射按页、大映射按 ASID）+ TLBSTATUS 轮询预算 | `R/Adreno650/NativeAdrenoVm.cpp:401` | 每次全 CB0 TLBIALL，无状态轮询（map/unmap 路径） |
| 7 | 在飞 job 计数（unmap 对忙碌对象返回 Busy） | `R/Adreno650/NativeAdrenoVm.cpp:363` | 无；Submit/BoFree 可并发 |
| 8 | 提交路径维护：`invalidateTlb/publishMapped/acquireImported` | `R/Adreno650/NativeAdrenoVm.h:102-126`、`NativeAdrenoVm.cpp:442-489` | Submit 直通 CP（`A/service/A650Accelerator.cpp:538-546`），无任何 SMMU/缓存维护 |
| 9 | 内存 import（span 化映射 + holdForDevice） | `R/Adreno650/NativeAdrenoSmmuMemory.cpp:20-40` | `BoImport`(ABI 16) 未实现（`A/service/A650Abi.h:47` 有定义、`A650Accelerator.cpp` 无处理分支） |
| 10 | 表页逐页 clean-to-PoC 的 visibility 回调（非 coherent walk 时） | `R/Adreno650/NativeAdrenoSmmuMemory.cpp:4-11` | 无（用非缓存池别名替代，见下） |

### 4.2 我们做了但方式不同

| # | 主题 | 我方 | 参考/msm | 评估 |
|---|---|---|---|---|
| 1 | 页表内存一致性 | 单池一次 `kIOMapInhibitCache` 映射 + 分配后一次 `flush_dcache64`（`S/A650SmmuPageTable.cpp:44-51`），`Flush()` 空操作（`:80-86`） | 参考：逐页 `publishForDevice` clean（`NativeAdrenoSmmuMemory.cpp:4-11`）；msm：dma_map 每页 flush | 成立（非缓存写直达 + 清脏零行），但依赖"池全程仅经非缓存别名访问"的隐性约定，`S/A650Smmu.cpp:138-144` 注释仍说"叶子是 CPU 用可缓存 VA 写的"——与实现矛盾（注释漂移） |
| 2 | SMR 路由 | 6 条精确匹配展开（`S/A650Smmu.cpp:389-398`） | vendor DT 掩码 0x401/0x400（我方注释自述 `S/A650Smmu.cpp:349-351`）；msm 按 DT 掩码写（`M/iommu/arm-smmu.c:2861-2869`） | 行为等价但占满 6 槽；**注释依据错误**（说"SMMU-500 的 SMR.MASK 只有 5 位"——实际 `SMR_MASK_MASK=0x7FFF` 15 位，`M/iommu/arm-smmu-regs.h:111`，0x400<<16 落 bit26 仍在字段内会被解释） |
| 3 | TLB 维护 | 每次 map/unmap 全 CB TLBIALL（`S/A650Smmu.cpp:163, 178`） | 按页/ASID 分级（`NativeAdrenoVm.cpp:401`） | 功能正确、粗粒度；无等待（见 §3.3） |
| 4 | CB 编程 | 硬编码常量（§3.6） | kit 从 id0/id2 推导 + 回读校验 | 当前真机一致；自描述入口失效 |
| 5 | 故障可见性 | GMU/CP 失败路径日志 + CP 侧 W1C（GMU 侧不清） | `faultState()` + quarantine | 弱化 |
| 6 | 中断 | 轮询（`A/irq/A650Irq.cpp:66-83`） | `armcpu_spi_attach`（参考） | 已知缺口（上下文 §5 确认） |

### 4.3 我们做错了（真实缺陷，全部可复现/可论证）

按严重度并入 §5 top_issues，此处只列清单：
1. 并发无锁（页表结构撕裂 + Submit/BoFree 竞态）。
2. Map 中途失败无回滚（半映射残留 → 悬空 PTE）。
3. Unmap/Free 失败静默（VOID API + 释放顺序）。
4. 热路径写活页表魔数 `root[0x1fe]`。
5. 槽位永不回收（96 L3 硬上限 + 陈旧注释）。
6. gmu_user(SID 4) 未路由 + 6/6 槽满 + `route_count>num_smr` 无错误处理 + USFCFG 未置位。
7. 硬编码 CB 映像 + IAS 位段读错 + TTBR1 位段写错。
8. TLB 同步缺失（map/unmap 无 TLBSTATUS 轮询；Start 无全局 sTLBGSYNC）。
9. `GpuDevice::Stop` 不调 `smmu.Stop()`（SCTLR.M 使能中释放页表池与内存）。
10. GMU `DumpSmmuFault` 不 W1C 清 FSR（粘滞位反复报旧故障）。

---

## 5. top_issues（按严重度 P0→P3，共 8 条）

### P0-1 零并发保护：单客户端准入掩盖不了多线程竞态

- `code_fact`：全 `package/Gpu` 无锁（无 IOCommandGate/IOSimpleLock）；方法直接分派（`A/service/A650Accelerator.cpp:339-345, 384-400`）；唯一 gate 是单客户端计数（`A650Accelerator.cpp:767-773`）。页表构建器状态（`l2_count_/l3_count_/pool_used_`）与 arena `entries_` 全部裸奔（`S/A650SmmuPageTable.cpp:145-171, 183-189`；`A/service/A650BoArena.cpp:118-144`）。
- `inference`：同一插件进程两个线程并发 BoMap 可把同一 L3 槽分配两次（`l3_[N]` 指针被覆盖、池表泄漏、GPU 走表读半新半旧）；Submit 同步等 fence 期间另一线程 BoFree → CP 读已释放物理内存 → 数据破坏。参考实现的防护是"DRIVER gate 串行化 + jobs 计数 + unmap busy"三层（`R/Adreno650/NativeAdrenoVm.h:16`、`NativeAdrenoVm.cpp:363`），我方一层也没有。
- 修复方向：给 gArena + SMMU 页表操作加锁（或 IOCommandGate 串行化外部方法）；BoFree/Unmap 前检查在飞 submit。

### P0-2 Map 中途失败无回滚：半映射残留指向可能已被释放的内存

- `code_fact`：`Map` 逐页写叶子，中途 `GetL3` 返回 nullptr 即 `return MemoryFailed`，已写页不回滚（`S/A650SmmuPageTable.cpp:183-189`）；`MapWithBits` 原样透传失败、无回滚（`S/A650Smmu.cpp:131-133`）；`A650BoArena::Map` 失败后 `e.iova` 保持 0（`A/service/A650BoArena.cpp:151-166`），若客户端随后 `BoFree`，`Free` 见 `e.iova==0` 跳过 Unmap 直接释放物理内存（`A650BoArena.cpp:192-203`）——残留 PTE 仍指向已释放 PA。
- `inference`：此后任何 GPU/GMU 事务命中这些残页即读/写已释放内存（数据破坏或总线挂死）。参考实现把"映射事务"做成可回滚批处理（`ArmSmmu4KLiveUpdateContextBatch` 前 `preflight` 检查全部 span 容量，`R/Adreno650/NativeAdrenoVm.cpp:313, 342-345`）。
- 修复方向：Map 前先预算所需 L3 槽数（两阶段），或失败时反向清叶 + TLBI；Free 必须无条件调用 Unmap 并检查结果。

### P1-3 Unmap/Free 失败静默（VOID API），释放路径无法回滚

- `code_fact`：`GpuSmmu::Unmap` 是 `VOID`（`A/include/GpuSmmu.h:15`）；`A650Smmu::Unmap` 在 `!started_` 或 `pt_.Unmap`/`Flush` 失败时静默 return（`S/A650Smmu.cpp:171-184`）；`A650BoArena::Unmap/Free` 拿不到结果（`A/service/A650BoArena.cpp:172-203`）。
- `inference`：任何 unmap 失败都会走到"物理内存已释放、PTE 仍有效"的状态且上层无感知。参考实现 unmap 是带状态机的事务（`R/Adreno650/NativeAdrenoVm.cpp:355-407`，失败即 `fail()` → quarantine）。
- 修复方向：Unmap 改返回 `Result`；Free 失败时不释放物理内存并上报。

### P1-4 生产热路径向活页表写诊断魔数

- `code_fact`：`MapWithBits` 每次调用都执行 `r[0x1fe] = 0xA5A5A5A500000000ull | iova`（`S/A650Smmu.cpp:149`）；[1:0]=0 即 invalid 描述符。当前 BO 窗口 `[0x70000000,0x78000000)`（`A/service/A650BoArena.h:32-33`）落 L1 槽 0/1，与 0x1fe 不冲突——但若该槽（iova ≥ 0x7F80000000）曾挂表，此行会**静默毁掉整条 L2/L3 链并泄漏之**（side 数组仍计数）。
- `inference`：这是调试遗留物（写活表、每次 Map 都执行），违反"页表内容 = 硬件可见状态"的模块契约。
- 修复方向：删除该写；诊断信息走日志或独立影子结构。

### P1-5 L2/L3 槽位永不回收：96 槽是进程生命周期硬上限

- `code_fact`：`Unmap` 只清叶子，不释放 L3/L2、不回退 `pool_used_`（`S/A650SmmuPageTable.cpp:193-211`）；`Free()` 只在析构整体复位（`:213-231`）。槽耗尽后 `GetL3` 永久返回 nullptr（`S/A650SmmuPageTable.cpp:148-157`）。注释仍写"固定 16 个槽位"（`:150-152`）与实际 96 不符。
- `inference`：长命 render server 反复跨 2 MiB 窗口映射/解映射后，192 MiB 去重窗口耗尽，所有新 Map 失败（错误码 `MemoryFailed` 从 BoMap 折叠成 `kIOReturnBadArgument`，客户端表现为随机建管失败）。参考实现表页随 span 回收。
- 修复方向：空 L3/L2 回收（引用计数或扫描）；或改动态表池。

### P2-6 gmu_user（SID 4）未路由、6/6 槽满无余量、USFCFG 未置位

- `code_fact`：路由集 = `{0, 0x400, 1, 0x401, 5, 0x405}`（`S/A650Smmu.cpp:389`），占用全部 `num_smr=6` 槽（`:392`）；vendor DT 的 gmu_user 是 SID 4（我方注释自述 `S/A650Smmu.cpp:349-351`）；`if (i >= num_smr) break;`（`:393`）意味着 `route_count>num_smr` 时**静默丢路由、无错误返回**；sCR0.USFCFG(bit10) 不置位（`S/A650Smmu.cpp:109-118` 与 `M/iommu/arm-smmu-regs.h:33` 对照）。
- `inference`：若 GMU 固件以 SID 4 发起任何事务（vendor 用掩码 0x400 一个槽同时覆盖 {4,5,0x404,0x405}），该事务无 SMR 匹配，且 USFCFG=0 时行为实现定义（qcom 实现上为 FAULT）→ 与已知的"A HB 挂死"故障模式同源。真机 HFI 已工作表明当前固件路径未触发（inference），但这是带期限的巧合。同时 InitContext 注释声称"SMR.MASK 只有 5 位、0x400<<16 硬件不解释"与 `SMR_MASK_MASK=0x7FFF`（`M/iommu/arm-smmu-regs.h:111`）矛盾——掩码位 10 在 15 位字段内，硬件会解释；vendor 的 0x400/0x401 正是合法掩码。行为安全、依据错误。
- 修复方向：至少留 2 槽（含 SID 4/0x404）或改用 vendor 掩码路由；`route_count>num_smr` 必须报错。

### P2-7 硬编码 CB 映像 + ID2 位段读错 + TTBR1 位段写错

- `code_fact`：`VtcrFromId2` 用 id2[3:0] 当 IAS（应为 [11:8]，`S/A650Smmu.cpp:64` vs `R/ArmSmmu4K/ArmSmmu4KContext.c:36`）；头注释同样错（`S/A650Smmu.h:15`）；结果仅作非零门、随后全部走硬编码（`S/A650Smmu.cpp:342-344, 423-450`，TCR2=0x38011 内含 PS=36 位假设）；TTBR1 低字写 `kAsid<<16`（`S/A650Smmu.cpp:430`），ASID 应在 [63:48]（kit `ArmSmmu4KContext.c:57`）；写完无回读校验（kit 有 `ArmSmmu4KValidateContextReadback`，`ArmSmmu4KContext.c:58-90`）。
- `inference`：TTBR1 错误被 EPD1=1 掩盖（死路径）；IAS 错误使自描述校验门失效；OAS≠36 的板子上编程值将静默截断设备地址空间。
- 修复方向：修正位段、按 ID2 推导 TCR2/TCR、回读校验、修 TTBR1。

### P2-8 TLB 同步缺失：map/unmap 无 TLBSTATUS 轮询、Start 无全局 sTLBGSYNC

- `code_fact`：map/unmap 路径写 TLBSYNC 后立即返回（`S/A650Smmu.cpp:163-166, 178-181`）；只有 `InitContext` 轮询 TLBSTATUS（`:457-466`）。msm 每次同步都轮询 `sTLBGSTATUS.GSACTIVE` 并带超时（`M/iommu/arm-smmu.c:1570-1594`），且在写 sCR0 前做全局同步（`:4939`）；参考 kit 的同步接口带 `poll_budget`（`R/Adreno650/NativeAdrenoVm.cpp:442-450`）。`Start()` 的 TLBIALLH/NSNH 之后直接写 sCR0（`S/A650Smmu.cpp:103-104, 109-118`）。
- `inference`：不等待 TLBSYNC 意味着"TLB 已失效"无硬件证据；在 §P0-1 的并发模型修复后，这个等待是"重映射正确性"的必要条件。
- 修复方向：map/unmap 路径补 TLBSYNC + TLBSTATUS 轮询（带预算）；Start 补 sTLBGSYNC/sTLBGSTATUS。

---

## 6. missing_nodes（方向③：本模块缺失的系统节点）

1. **每客户端地址空间节点**：per-client 页表根 + ASID/CB 分配器 + 运行时 SMR/S2CR 重定向（参考 `NativeAdrenoVm` 的 region/handle 模型，`R/Adreno650/NativeAdrenoVm.h:30-55`）。
2. **映射生命周期锁与在飞 job 计数**：外部方法串行化 + `holdJob/retireJobAfterCompletion` 语义（`R/Adreno650/NativeAdrenoVm.cpp:503-525`），使 Unmap 对 GPU 正在使用的 BO 返回 Busy。
3. **页表槽位回收节点**：空 L3/L2 的释放与复用（或动态表池），消除 96 槽硬上限。
4. **重叠/别名预检节点**：IOVA 区间重叠检查 + 物理页跨属性类别名检查（`R/Adreno650/NativeAdrenoVm.cpp:184-185, 313`）。
5. **SMMU 故障处理节点**：FSR/FAR/FSYNR0 的系统消费 + quarantine/复位路径（参考 `fail()`/`faultState()`/`observe()`，`R/Adreno650/NativeAdrenoVm.cpp:83-115, 489-499`）；目前只有日志，且 GMU 侧不清 W1C。
6. **TLB 同步等待节点**：map/unmap/start 全路径的 TLBSTATUS/sTLBGSTATUS 轮询预算。
7. **提交前维护节点**：`invalidateTlb/publishMapped/acquireImported` 的提交路径钩子（`R/Adreno650/NativeAdrenoVm.h:102-126`）——当前 Submit 直通 CP，无任何 SMMU/缓存维护。
8. **BoImport 节点**（ABI 16 已定义未实现）：用户内存描述符导入 → SMMU span 映射（参考 `NativeAdrenoMemory` importTask + `NativeAdrenoSmmuMemory.cpp:20-40` 的 span/审计约束）。
9. **SMMU 故障中断接线**：sCR0.GFIE/GCFGFIE 已置位（`S/A650Smmu.cpp:110`）但无 GIC SPI → 故障在正常运行期无人消费（轮询仅在两个失败诊断路径）。
10. **属性矩阵节点**：writeback/shareability/permissions → 多 AttrIndx 叶子 + MAIR 扩展（等价 msm `IOMMU_CACHE`，`M/gpu/msm/kgsl_iommu.c:1813-1815`），替代当前"全部 NC"的单一策略。

---

## 7. 证据表（每条结论的 file:line 与标注）

| # | 结论 | file:line | 标注 |
|---|---|---|---|
| E1 | 单客户端准入仅拦第二个进程 | `A/service/A650Accelerator.cpp:767-773` | code_fact |
| E2 | 外部方法分派无任何锁 | `A/service/A650Accelerator.cpp:339-345, 384-400`；全包 grep 无锁符号 | code_fact |
| E3 | 页表状态无锁：槽分配/池计数裸奔 | `S/A650SmmuPageTable.cpp:145-171` | code_fact |
| E4 | Map 逐页写、中途失败不回滚 | `S/A650SmmuPageTable.cpp:183-189`；`S/A650Smmu.cpp:131-133` | code_fact |
| E5 | Free 在 e.iova==0 时跳过 Unmap 直接释放物理内存 | `A/service/A650BoArena.cpp:192-203` | code_fact |
| E6 | Unmap 为 VOID、失败静默 | `A/include/GpuSmmu.h:15`；`S/A650Smmu.cpp:171-184` | code_fact |
| E7 | 每次 Map 写 root[0x1fe] 魔数 | `S/A650Smmu.cpp:149` | code_fact |
| E8 | BO 窗口不覆盖 L1 槽 0x1fe | `A/service/A650BoArena.h:32-33` | code_fact |
| E9 | 槽位耗尽永久失败、注释陈旧（"16 个槽位"） | `S/A650SmmuPageTable.cpp:148-157`；`S/A650SmmuPageTable.h:70` | code_fact |
| E10 | Unmap 只清叶子、不回收表 | `S/A650SmmuPageTable.cpp:193-211` | code_fact |
| E11 | writeback/shareability 被丢弃 | `A/service/A650BoArena.cpp:137, 148` | code_fact |
| E12 | 叶子仅两种编码、AttrIndx=0 | `S/A650SmmuPageTable.h:24-26`；MAIR0 `S/A650Smmu.cpp:432` | code_fact |
| E13 | msm 仅在 IOCOHERENT 时用 IOMMU_CACHE | `M/gpu/msm/kgsl_iommu.c:1813-1815` | code_fact |
| E14 | 参考有 16 类属性 + cached-coherent quirk | `R/Adreno650/NativeAdrenoVm.cpp:9-31` | code_fact |
| E15 | map/unmap 写 TLBSYNC 后不轮询 TLBSTATUS | `S/A650Smmu.cpp:163-166, 178-181`；对照 `:457-466` | code_fact |
| E16 | msm 每次同步轮询 GSACTIVE | `M/iommu/arm-smmu.c:1570-1594` | code_fact |
| E17 | Start 无全局 sTLBGSYNC | `S/A650Smmu.cpp:103-104, 109-118` vs `M/iommu/arm-smmu.c:4939` | code_fact |
| E18 | sCR0 编程与 msm 逐位一致 | `S/A650Smmu.cpp:109-118` vs `M/iommu/arm-smmu.c:4915-4936` | code_fact |
| E19 | skip-init 只跳过 SMR/S2CR/CB 重置 | `M/iommu/arm-smmu.c:4903-4908` | code_fact |
| E20 | SMR 格式与 msm 一致（VALID/mask<<16） | `S/A650Smmu.cpp:393-394` vs `M/iommu/arm-smmu.c:2861-2869` | code_fact |
| E21 | 写序偏差：我方先 SMR 后 S2CR；msm 先 S2CR 后 SMR | `S/A650Smmu.cpp:393-396` vs `M/iommu/arm-smmu.c:2885-2890` | code_fact |
| E22 | "SMR.MASK 只有 5 位"注释与寄存器定义矛盾 | `S/A650Smmu.cpp:337-346` vs `M/iommu/arm-smmu-regs.h:111`（`SMR_MASK_MASK=0x7FFF`） | code_fact |
| E23 | 路由集 6 条占满 6 槽；route_count>num_smr 静默丢路由 | `S/A650Smmu.cpp:358, 389-398` | code_fact |
| E24 | vendor DT gmu_user=SID 4（我方注释自述）；SID 4 未路由 | `S/A650Smmu.cpp:349-351, 389` | code_fact |
| E25 | USFCFG(bit10) 未置位 | `S/A650Smmu.cpp:109-118` vs `M/iommu/arm-smmu-regs.h:33` | code_fact |
| E26 | NUMSMRG 解析与 msm 一致（个数语义） | `S/A650Smmu.cpp:358` vs `M/iommu/arm-smmu.c:5411, 5435` | code_fact |
| E27 | IAS 位段读错（id2[3:0]，应为 [11:8]） | `S/A650Smmu.cpp:64`；`S/A650Smmu.h:15` vs `R/ArmSmmu4K/ArmSmmu4KContext.c:36` | code_fact |
| E28 | VtcrFromId2 结果仅作非零门、编程走硬编码 | `S/A650Smmu.cpp:342-344, 423-450` | code_fact |
| E29 | TTBR1 低字写 ASID<<16（应为 [63:48]） | `S/A650Smmu.cpp:430-431` vs `R/ArmSmmu4K/ArmSmmu4KContext.c:57` | code_fact |
| E30 | CB 映像与 kit 逐字段一致（除 TTBR1） | `S/A650Smmu.cpp:405-450` vs `R/ArmSmmu4K/ArmSmmu4KContext.c:45-58` | code_fact |
| E31 | CB 写完无回读校验 | `S/A650Smmu.cpp:468-475` vs kit `ArmSmmu4KContext.c:58-90` | code_fact |
| E32 | 故障只有日志：GMU 侧只读不清 W1C | `A/gmu/A650GmuColdStart.cpp:469-489` | code_fact |
| E33 | CP 侧解码 FSR/FSYNR0 后 W1C 清并返回 Timeout | `A/cp/A650Cp.cpp:327-350` | code_fact |
| E34 | 参考有 faultState/quarantine/observe | `R/Adreno650/NativeAdrenoVm.cpp:83-115, 489-499` | code_fact |
| E35 | 参考 unmap 对在飞 job 返回 Busy | `R/Adreno650/NativeAdrenoVm.cpp:363` | code_fact |
| E36 | GpuDevice::Stop 不调用 smmu.Stop()，先删 memory 后删 smmu | `A/core/GpuDevice.cpp:268-280` | code_fact |
| E37 | bring-up 路径先 Stop 再 Free | `A/kernel/DaguGpuEntry.cpp:153-154` | code_fact |
| E38 | Stop 只清 SCTLR.M 不做 TLBI | `S/A650Smmu.cpp:287-293` | code_fact |
| E39 | 池分配：一次 inhibit-cache 映射 + 一次 flush_dcache64 | `S/A650SmmuPageTable.cpp:28-51` | code_fact |
| E40 | Flush() 恒返回 Ok（空操作） | `S/A650SmmuPageTable.cpp:80-86` | code_fact |
| E41 | MapWithBits 注释与池实现矛盾（"可缓存 VA 写"） | `S/A650Smmu.cpp:138-144` vs `S/A650SmmuPageTable.cpp:28-51` | code_fact |
| E42 | BO/CP/池三处内存均为非缓存映射 + 脏零行清理 | `A/service/A650BoArena.cpp:83-106`；`A/cp/A650Cp.cpp:140-154`；`S/A650SmmuPageTable.cpp:44-51` | code_fact |
| E43 | Submit 直通 CP、无 SMMU/缓存维护 | `A/service/A650Accelerator.cpp:538-546` | code_fact |
| E44 | 参考提交前有 invalidateTlb/publishMapped/acquireImported | `R/Adreno650/NativeAdrenoVm.cpp:442-489` | code_fact |
| E45 | BoImport(16) 在 ABI 中有定义、服务端无分支 | `A/service/A650Abi.h:47`；`A/service/A650Accelerator.cpp:250-262`（方法表无 BoImport 处理） | code_fact |
| E46 | SID 索引=槽位约定 + TBU1 变体展开的依据 | `S/A650Smmu.cpp:347-388` | code_fact |
| E47 | ACTLR.CPRE errata 清除只在非 skip-init 路径 | `M/iommu/arm-smmu.c:4870-4887` | code_fact |
| E48 | 参考每映射带 permissions/writeback/shareability 元数据 | `R/Adreno650/NativeAdrenoVm.h:36-41` | code_fact |
