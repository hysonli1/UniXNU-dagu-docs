# GPU 模块审计报告：memory-bo（BO 分配 / 映射 / 句柄 / 回收）

> 对抗式、证据驱动、只读。所有结论均亲自 read/grep 后引用 file:line。
> 三分类：**他们有我们没有 / 我们做了但方式不同 / 我们做错了**。

## 0. 审计范围

| 角色 | 文件 |
|---|---|
| 我方 | `package/Gpu/service/A650BoArena.cpp`(303) / `.h`(99)、`package/Gpu/memory/A650Memory.cpp`(136)/`.h` |
| 我方消费方（亲自核实） | `package/Gpu/service/A650Accelerator.cpp`(1196)、`A650Abi.h`(291)、`smmu/A650SmmuPageTable.cpp/.h`、`smmu/A650Smmu.cpp`、`tests/gpu_host_tests.cpp`、`ARCHITECTURE.md` |
| 参考实现 | `refs/other/SM8250_UniXNU-tb371fc/drivers/Adreno650/NativeAdrenoMemory.cpp/.h`、`NativeAdrenoUserClient.cpp`、`NativeAdrenoVm.cpp`、`NativeAdrenoSubmit.cpp`、`NativeAdrenoVmAlias.h` |
| 开源 msm | `refs/dagu/Xiaomi_Kernel_OpenSource/drivers/gpu/msm/{kgsl.c,kgsl_sharedmem.c}` |
| 消费方契约 | `UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc` |

## 1. 与共享上下文的一致性核对

**未发现冲突。** 亲自核实的事实与 `gpu-audit-context.md` 一致，且补齐了证据行号：

- `BoFree` 调用次数 0、`kMaxBo=128` 全局单 arena、`BoAlloc -> NoMemory` —— 见 `ARCHITECTURE.md:437-438`；单例 `A650BoArena gArena{}` 在 `A650Accelerator.cpp:56`。
- `Alloc` 强制 `IOMallocContiguous` —— `A650BoArena.cpp:52`；`(void)contiguous` 显式忽略 —— `A650BoArena.cpp:37`。
- `BoImport`(16) 未实现且未宣告 —— `A650Accelerator.cpp:650-654` 返回 `Unsupported`；`gInfo.params.flags = abi::kParamsOwnedCoherent` 只宣告这一位 —— `A650Accelerator.cpp:1141`。
- SMMU 只有一种非特权叶子属性、`writeback` 被丢弃 —— `A650BoArena.cpp:149` `(void)writeback; (void)shareability;`，叶子只有 `kLeafPriv/kLeafUnpriv` —— `A650SmmuPageTable.h:54-61`。
- 第二个插件客户端返回 Busy —— `A650Accelerator.cpp:766-777`（`gPluginClientsLive` 门 + :771 拒绝日志）。

## 2. 结论摘要

本模块的句柄编码、分配路径的脏零行处理（`flush_dcache64` 物理地址用法）、BO 窗口校验框架是**正确**的；但存在 **1 个可由客户端句柄触发的内核越界读（P0）**、**回收归属模型缺失（P1，即当前已知阻塞）**、**BoFree 无租约门控（P1）**、**强制物理连续与 msm/参考实现背离（P1）**、**Map 失败不可回滚（P2）**，以及 **writeback 契约空洞（P2）** 与 **BoImport 缺失（P2）**。缓存维护的现有使用点经核实**正确**（第三参数是 phys 标志），缺失的是"提交前/后维护钩子"这一层——当前因全链路非缓存而无需，一旦兑现 `writeback=1`/`OwnedCoherent` 契约即成为真实缺陷。

## 3. 重点问题逐条

### 3.1 物理连续性：强制 IOMallocContiguous vs 参考页段池

- 我方：`A650BoArena.cpp:37` `(void)contiguous;`，:52 `IOMallocContiguous((vm_size_t)bytes, kAllocAlign /*0x4000*/, &phys)`，每个 BO 一律一段连续物理，单 BO 上限 256 MiB（`A650BoArena.h:31`）。
- 消费方：Turnip 永远发 `contiguous=0` —— `tu_knl_darwin.cc:1159` `{.bytes=alloc_size, .align_log2=12, .contiguous=0}`。
- msm 基准：有 MMU 时用户 BO 走页分配器，**只有 MMU_TYPE_NONE 才强制连续** —— `kgsl_sharedmem.c:451-466`（:459 `if (kgsl_mmu_get_mmutype(device) == KGSL_MMU_TYPE_NONE) ret = kgsl_sharedmem_alloc_contig(...)`）；页分配器按页/复合页分配、不要求物理连续 —— `kgsl_sharedmem.c:1039-1100`。
- 参考实现：一次性保留一块物理连续池（`reservePool`，`NativeAdrenoMemory.cpp:72-101`），之后 BO 从池里 best-fit 切段、释放时与邻居合并（`poolTake`/`poolGive`，:26-62），池外走散页 span 路径（:103-159），且 SMMU 映射是**按 span 逐段**的（`NativeAdrenoVm.cpp:331-336`）。
- 差距与风险：我们的 SMMU 映射本身就是按 4 KiB 页逐页写的（`A650SmmuPageTable.cpp:174-190`），**物理连续对硬件无任何收益**，却把"分配成功率"绑定到系统连续物理内存的碎片化程度——12 GiB 设备上 6 MiB 已成、128/256 MiB 的 BO（kMaxBoShift=28 允许）在运行一段时间后必然 NoMemory。这是"我们做了但方式不同"中的**下策分支**，应改为参考的池模型或 msm 的页分配 + 按页 span 映射。

### 3.2 归属与回收：BO 无 client 归属、BoFree 从不被调用

- 我方释放路径：唯一入口是客户端显式调 `BoFree`(4) —— `A650Accelerator.cpp:482-485` → `gArena.Free`（`A650BoArena.cpp:188-213`）。`clientClose()` 只打日志 + `terminate()`，**不回收任何 BO** —— `A650Accelerator.cpp:227-238`；`free()` 同样 —— :243-247。arena 是全局单例、无 per-client 表 —— `A650Accelerator.cpp:56`。
- 参考释放路径（三层保障）：
  1. **每客户端条目表**：`entries_` + 句柄哈希 `index_`，句柄单调递增不复用 —— `NativeAdrenoUserClient.cpp:35-56`；
  2. **关闭回收**：`releaseAll()` 先等提交静默（`submit_->waitRange`）再逐个 `freeBo` —— :121-140；`close()` 在有活对象时**拒绝关闭**（`kIOReturnBusy`）—— :111-118；
  3. **释放可失败可隔离**：`NativeAdrenoMemory::release()` 先恢复页缓存属性、`complete()` 失败则 `quarantined_` 保留现场 —— `NativeAdrenoMemory.cpp:228-263`。
- msm 基准：fd 关闭时 `kgsl_process_private_close` → `process_release_memory` 回收全部条目 —— `kgsl.c:1070-1090`、:1041；单条目释放先摘 MMU 再还页 —— `kgsl.c:496-526`。
- 结论：**他们没有我们没有**的整层"归属 + 生命周期"模型（含 device_references_/holdForDevice/retireAfterQuiescence，`NativeAdrenoMemory.h:92-93`）。我们只有"客户端自觉调 BoFree"一条路，进程退出/崩溃即永久泄漏，128 槽耗尽已实测复现。

### 3.3 BoImport(16) 缺失：参考 importTask 的阶段号诊断值得移植哪些

我方：`A650Accelerator.cpp:650-655` 三个方法（BoImport/SubmitManifest/GetSurfaceGen）统一 `kIOReturnUnsupported`，且 `flags` 不宣告 `kParamsHostImport`（:1141），Turnip 侧有门控（`tu_knl_darwin.cc:1249`）所以当前不会被调。参考 `NativeAdrenoMemory::importTask`（:177-226）值得**整体移植**的诊断机制：

| 参考阶段 | 行号 | 内容 | 移植价值 |
|---|---|---|---|
| stage 10-13 | :179-187 | busy/参数/预算/CPU 4K 状态检查 | 失败原因立即可分 |
| importRange 双路径 | :163-176 | 先 `withAddressRange(...\|kIOMemoryPersistent)`，失败再退无 persistent | 防所有者 unmap 后 VM 对象被拆（int-233/234 死锁教训） |
| stage 14-15 + RO 回退 | :191-202 | `prepare()` 返回 `KERN_PROTECTION_FAILURE`(2) 时改用 `kIODirectionOut` 重 pin、记 `read_only_` | 只读导入（映射文件/常量段）是 Metal 无拷贝缓冲的常态路径 |
| stage 16-18 | :207-218 | `getLength` 校验 + 逐页 `getPhysicalSegment` 校验，失败记 `native_adreno_import_fail_pa/fail_offset` | **必移植**：单看 "BoImport failed: 0x%x" 无法定位是哪一页、什么 PA |
| stage 19 | :223 | 完成标记 | 板上日志一眼看到"走到最后一步" |
| release/complete | :228-263 | `complete()` 失败 → quarantine，不硬释放 | 与我们"只有 release、无 complete"对照 |

配套的用户侧记录：per-client 导入台账（`NativeAdrenoUserClient.cpp:7-19`）与免费拒绝计数（:289-292）。

### 3.4 缓存维护：flush_dcache64 使用点核对

- **提交前维护：全缺，但当前自洽**。BO 的 CPU 视图强制非缓存（`A650Accelerator.cpp:221` `*options |= kIOMapInhibitCache`）、SMMU 叶子 `AttrIndx=0 → MAIR0[7:0]=0x44 Normal Non-Cacheable`（`A650SmmuPageTable.h:54-61`）、ring/SQE 也是 NC（`A650Cp.cpp:140-154`），CPU 写直达内存、GPU 读 NC，无需 clean/invalidate；提交前只有 `dsb sy` 排空写序（`A650Cp.cpp:634-648`）。参考实现的维护三件套 `publishForDevice`（映射前 clean / GPU 要写则 clean+invalidate）、`acquireDeviceWrites`（GPU 写后 invalidate）、`reassertWriteCombined/distrustWriteCombined`（每提交审计）—— `NativeAdrenoVm.cpp:327,372`、`NativeAdrenoSubmit.cpp:179-200`、`NativeAdrenoMemory.cpp:246-273` —— 我方全无。**这属于"他们没有我们没有"的负债：一旦兑现 writeback=1 / kParamsOwnedCoherent 契约（见 MEM-BO-06），这套钩子必须同时落地。**
- **第三参数是 phys 标志**：框架仓自己声明的原型是 `extern "C" void flush_dcache64(addr64_t addr, unsigned count, int phys);` —— `UniXNU/drivers/GopFramebuffer/NativeLegacyDisplay.cpp:374`（:1664 传 `false` 走 VA 路径）。我方所有调用点传 `1`（PA 路径）：`A650BoArena.cpp:55`、`A650Memory.cpp:56`、`A650SmmuPageTable.cpp:57`、`cp/A650Cp.cpp:154` —— **用法正确**（按物理地址清掉 IOMallocContiguous 分配器留下的脏零行，注释与机制吻合：`A650Memory.cpp:51-54`）。clean 与 clean+invalidate 的确切语义 XNU 私有头不在仓内，标注"未确认"，但传参形态与框架已验证用法一致。

### 3.5 句柄编码：generation<<32|slot+1 与参考的差异

- 我方：`MakeHandle = (generation<<32)|(slot+1)`（`A650BoArena.cpp:20-24`），Free 时 `++generations_[slot]` 且 0 保留给空槽（:206），句柄完整 64 位比较 → slot 复用后旧句柄自然失效。设计正确。
- 参考：per-client 单调递增 `next_handle_++`，客户端生命周期内**永不复用**（`NativeAdrenoUserClient.cpp:44-46`），靠哈希 `index_` 反查（:35-40）。
- 关键兼容性核实：Turnip 在 wire 上全程携带完整 64 位句柄（`tu_knl_darwin.cc:1208` `bo->darwin_handle = handle`、:1311/:1615 用 `darwin_handle` 组包）；:1192 `uint32_t gem_handle = (uint32_t)handle` 只用于内部哈希表、不回传。**我们的编码可以完整往返，无截断 bug。**
- 真正的差异点在 **token**：`token = slot+1`（`A650BoArena.cpp:65`）**不受 generation 保护**。slot 复用后，旧 `IOConnectMapMemory64` 的 type 经 `HandleForToken`（:101-114）会解析到新 BO 的描述符（`A650Accelerator.cpp:215-216`），旧映射的 unmap 变成静默 no-op —— 即 `A650BoArena.h:63-65` 自己警告的"用户 PTE 越过 BoFree 存活"的另一条触发路径（见 4.1.3）。

## 4. 对抗式发现（三分类）

### 4.1 我们做错了（真实缺陷）

**MEM-BO-01（P0）BoMap 对未校验句柄越界读。**
`A650BoArena.cpp:135-136` 窗口校验 `iova + entries_[HandleSlot(handle)].bytes > WindowStart()+WindowBytes()` 先于句柄合法性校验执行；`HandleSlot = (UINT32)(handle&0xffffffff)-1`（:24）对任意 64 位句柄可得 0x0~0xFFFFFFFE 的槽号。客户端句柄完全可控（`A650Accelerator.cpp:475-476` 直接透传）。低 32 位为 0 的句柄（如 `0x1_00000000`）→ slot=0xFFFFFFFF → 读 `gArena + 0xFFFFFFFF*sizeof(Entry)` ≈ +137 GB → 内核映射外 → data abort/panic。讽刺的是紧邻的拒绝日志宏自己做了 `HandleSlot(handle) < kMaxBo` 防护（:121-122），而真正的窗口校验没做。**附加面**：合法句柄 + 巨大 iova 时 `iova+bytes` u64 回绕可穿过窗口校验，进入 `MapUnpriv` 后按截断 key 创建垃圾 L2/L3 表，永久消耗页表池（DoS 面，`A650SmmuPageTable.cpp:174-190`）。
`confidence: code_fact`（越界索引是读到的事实；panic/池耗尽后果为 inference）。

**MEM-BO-03（P1）BoFree 无 CPU 映射租约门控。**
`A650BoArena.cpp:188-213` Free 直接 `IOFreeContiguous`，不检查该 BO 是否仍被用户 PTE 映射；`BoCpuUnmap`(14) 是纯日志 no-op（`A650Accelerator.cpp:626-637`），没有租约计数。客户端若在 `IOConnectUnmapMemory64` 之前调 BoFree（或 slot 复用后旧 token 指到新 BO），被释放的物理页仍映射在用户任务里 → 页回收时 pmap 断言/数据破坏（`A650BoArena.h:63-65` 已自述该失败形态）。参考实现：`freeBo` 在 `entry->mapping_leases` 非零时**拒绝并返回 kIOReturnBusy**（`NativeAdrenoUserClient.cpp:302`），租约在 `memoryForToken/mappingLeases` 维护（:138-150）。Turnip 当前顺序合规（先 unmap 再 BoFree，`tu_knl_darwin.cc:744-750`），但 ABI 没有强制该顺序。
`confidence: code_fact`（无租约检查是事实；崩溃后果 inference）。

**MEM-BO-05（P2）BoMap 失败路径不可回滚，留下半映射。**
`A650BoArena.cpp:151-157`：`MapUnpriv` 失败只打日志返回，**不回滚**；而 `pt_.Map` 是逐页循环、中途 `GetL3` 返回 nullptr 时已写下的叶子全部保留（`A650SmmuPageTable.cpp:174-190`，:187 `if (!l3) return Result::MemoryFailed;`）。此时 `e.iova` 仍为 0（:160 才赋值），随后 `Free` 只在 `e.iova` 非零时才 `smmu_->Unmap`（:194）→ **半截 GPU 翻译永久残留**（指向该 BO 的 PA），且已消耗的 L2/L3 槽（池设计，`Free` 只还池整体，`A650SmmuPageTable.cpp:211-235`）永不回收。触发条件：映射跨入新 2 MiB 块时 L3 槽耗尽（kL3Slots=96 对应 64 块窗口 + 16 内核 + 余量，`A650SmmuPageTable.h:69-70`）。参考实现把映射放进一次批事务（`NativeAdrenoVm.cpp:331-350`）。
`confidence: code_fact`（无回滚代码是事实；泄漏后果 inference）。

**潜在缺陷（P3，未列入 top-8）**：`A650Memory::AllocRegion` 的槽位循环（`A650Memory.cpp:72-79`）在 4 个 `maps_/raw_` 槽全占时**不存、不报错、不释放**，`region->cpu` 照常赋值 → map/raw 泄漏且 `Free()`（:106-121）无从释放。当前 `Allocate()` 有 `regions_[0].cpu` 早退（:90）使该路径不可达——属于死路径上的隐患。

### 4.2 他们有我们没有

| 能力 | 参考/msm 位置 | 我方缺口 |
|---|---|---|
| per-client BO 归属表 + 关闭回收 | `NativeAdrenoUserClient.cpp:111-140`；`kgsl.c:1041,1070-1090` | `clientClose` 无回收（`A650Accelerator.cpp:227-238`） |
| 设备引用生命周期 holdForDevice/retireAfterQuiescence | `NativeAdrenoMemory.h:92-93` | 无（Free 即还页，不管 GPU 是否还在用） |
| 页段池（best-fit+合并） | `NativeAdrenoMemory.cpp:26-62,72-101` | 每 BO 强制连续（3.1） |
| importTask 全链路 + 阶段诊断 | `NativeAdrenoMemory.cpp:177-226` | `Unsupported`（3.3） |
| CPU 映射租约计数 | `NativeAdrenoUserClient.cpp:138-150,302` | 无（4.1.3） |
| prepare/complete + quarantine 失败隔离 | `NativeAdrenoMemory.cpp:228-263` | 只有 release，无 complete/quarantine |
| 提交前/后缓存维护钩子 | `NativeAdrenoVm.cpp:327,372`、`NativeAdrenoSubmit.cpp:179-200` | 无（3.4，当前 NC 自洽） |
| 逐页缓存属性管理（SetPagesCacheMode/ReassertWriteCombined） | `NativeAdrenoMemory.h:21,25` | 无 |
| 每页 span 模型 + 逐 span SMMU 映射 | `NativeAdrenoVm.cpp:331-336` | 每 BO 一段连续 PA 直接整段映射 |
| 内存压力回收（kParamsMemoryPressure） | ABI 位 `kParamsMemoryPressure`（`A650Abi.h:65` 我方已定义但未宣告/未实现） | 无 |
| per-page 属性拒绝语义（writeback 差异走不同叶子） | `NativeAdrenoVm.cpp:38,206-223`（aliasClass 按 permissions/writeback/shareability 分 16 类） | 全部一种叶子 |

### 4.3 我们做了但方式不同（记录，非缺陷）

- **句柄编码**：generation<<32|slot+1 vs 单调递增；前者可完整往返（3.5），后者不复用。**token 无 generation 保护是两者的共同弱点，但参考用租约计数补上了，我们没有。**
- **GPU 地址分配**：客户端自选 iova（`kDeviceClientIova`，`A650Accelerator.cpp:1164`）vs msm 内核分配 gpuaddr（`kgsl.c:3607-3626`）。官方 ABI 语义如此，非缺陷。
- **缓存策略**：全 NC（内核视图 + SMMU 叶子 + 客户端视图三重 NC）vs 参考的 WC 池 + 逐页属性。正确但慢，且与 `kParamsOwnedCoherent` 宣告矛盾（见 MEM-BO-06）。
- **窗口模型**：128 MiB 固定窗口 vs 参考每客户端可设窗口（`NativeAdrenoUserClient.cpp:95-108` setScope）。单客户端时期可接受。

## 5. 与 msm 开源流程的偏差（逐条对照）

| # | msm 基准 | 我方 | 判定 |
|---|---|---|---|
| 1 | 有 MMU 时用户 BO 页分配、不连续（`kgsl_sharedmem.c:451-466`）；连续只在无 MMU（:459） | 一律 `IOMallocContiguous`（`A650BoArena.cpp:52`） | 我们做错了（3.1） |
| 2 | 对齐参与分配粒度选择（`kgsl.c:3505-3516` 封顶；`kgsl_sharedmem.c:1055-1075` 升为复合页） | `align_log2` 校验后丢弃，固定 16 KiB（`A650BoArena.cpp:39,52`） | 我们做了但方式不同（MEM-BO-08） |
| 3 | 缓存模式默认 WRITEBACK（`kgsl.c:3451-3467` kgsl_filter_cachemode），用户侧按 cachemode 选页属性（`kgsl.c:4960-4984`），sync 走 `kgsl_cache_range_op`（`kgsl.c:3195-3231` kgsl_ioctl_gpumem_sync_cache） | writeback/shareability 校验后丢弃，全部 NC（`A650BoArena.cpp:143-149`） | 我们做错了/未实现（MEM-BO-06） |
| 4 | 进程关闭回收全部条目（`kgsl.c:1041-1090`）；条目释放先 `kgsl_mmu_put_gpuaddr` 摘映射（`kgsl.c:496-526`） | 关闭不回收；释放时 `if (e.iova) smmu_->Unmap` 顺序正确但依赖 iova 已置位（`A650BoArena.cpp:194`） | 他们没有我们没有（MEM-BO-02 / MEM-BO-05） |
| 5 | 尺寸/标志在入口统一校验（`kgsl.c:3476-3530`） | Alloc 入口校验（`A650BoArena.cpp:38-40`）+ Map 独立校验 | 等价，OK |

## 6. 冗余与死代码

1. **`A650BoArena::Unmap`（`A650BoArena.cpp:172-185`）零调用方**：全仓 grep 仅命中无关的 `gpu_host_tests.cpp:279`（GpuIo）。ABI 没有 BoUnmap 方法（`A650Abi.h:33-53` 方法 1-20），`Free` 又内联重写了一遍摘映射逻辑（:194）而不是调用它。**要么删、要么让 Free 复用它。**
2. `A650BoArena::Mapping`（:237-252）仅自测使用（`A650Accelerator.cpp:826-827`）——保留理由充分（自测），但归属说明应写清。
3. `A650Memory::Clean`（`A650Memory.cpp:123-133`）恒 `Ok` 的设计性 no-op，注释已说明原因（NC 视图无需 flush）；风险在于未来有人把映射改回 WC 时不会记得改这里。
4. 诊断堆（OpenRecord/MethodName/ReturnName）均为已用取证代码，非死代码。

## 7. missing_nodes（方向③：本模块缺失的系统节点）

1. **BoImport(16) 实现节点**：pin 调用方页（`withAddressRange` + kIOMemoryPersistent 双路径）、prepare/complete 生命周期、RO 回退、逐页 PA 校验 + 阶段号诊断（3.3）。
2. **per-client BO 归属表 + 关闭回收节点**：`clientClose` 时释放该 client 全部 BO（对齐参考 releaseAll / msm process_release_memory），消除"全局 128 槽 + BoFree 自觉"模型。
3. **CPU 映射租约计数节点**：`BoCpuMap/BoCpuUnmap` 记账，`Free` 在有租约时返回 Busy。
4. **页段池分配器节点**：一次 reserve + best-fit/合并（或退而求其次：页分配 + 逐页 span 映射），解除强制物理连续。
5. **每页缓存属性管理节点**：SetPagesCacheMode/ReassertWriteCombined + publishForDevice/acquireDeviceWrites 提交前后维护钩子——兑现 `kParamsOwnedCoherent` 与 `writeback=1` 的前置依赖。
6. **Map 失败回滚节点**：`MapUnpriv` 失败时对已写叶子执行 Unmap。
7. **kParamsMemoryPressure 回收节点**：内存压力下主动交还缓存 BO（ABI 位已定义 `A650Abi.h:65`，未实现）。
8. （跨模块，与 memory-bo 直接相关）**每进程 SMMU 页表节点**：当前单页表是"单客户端准入"的根因（`A650Accelerator.cpp:766-777`）。

## 8. Top-8 证据表

| ID | 严重度 | 类别 | 我方 file:line | 参考/msm file:line | 缺陷 |
|---|---|---|---|---|---|
| MEM-BO-01 | **P0** | correctness | `service/A650BoArena.cpp:135-136`（+ :24 HandleSlot、:121-122 对照） | 无对照（参考 find 先验证 `entry.used && entry.handle==handle`，`NativeAdrenoUserClient.cpp:35-40`） | 未校验句柄越界读 → 内核 panic（低 32 位为 0 即触发）；iova+bytes 回绕 → 页表池 DoS |
| MEM-BO-02 | P1 | missing_node | `service/A650Accelerator.cpp:56,227-238,482-485` | `NativeAdrenoUserClient.cpp:121-140`；`kgsl.c:1041,1070-1090` | 无 client 归属、关闭不回收、BoFree 从不被调 → 128 槽耗尽（`ARCHITECTURE.md:437-438` 实测 NoMemory） |
| MEM-BO-03 | P1 | correctness | `service/A650BoArena.cpp:188-213`；`A650Accelerator.cpp:626-637`；`A650BoArena.h:63-65` | `NativeAdrenoUserClient.cpp:138-150,302` | Free 无租约门控、token 跨代复用 → 用户 PTE 越过 BoFree 存活 → pmap 断言/数据破坏 |
| MEM-BO-04 | P1 | flow_msm_deviation | `service/A650BoArena.cpp:37,52` | `kgsl_sharedmem.c:451-466`；`NativeAdrenoMemory.cpp:26-62` | 强制物理连续（Turnip 发 contiguous=0，`tu_knl_darwin.cc:1159`）→ 大 BO 碎片化失败；无池/无 span 模型 |
| MEM-BO-05 | P2 | correctness | `service/A650BoArena.cpp:151-157,194`；`smmu/A650SmmuPageTable.cpp:174-190` | `NativeAdrenoVm.cpp:331-350`（批事务） | Map 中途失败不回滚 → 半映射残留 + 页表槽永久泄漏 |
| MEM-BO-06 | P2 | hardware_contract | `service/A650BoArena.cpp:143-149`；`A650Accelerator.cpp:221,1141` | `NativeAdrenoVm.cpp:327,372`；`kgsl.c:3451-3467,3231` | writeback/shareability 丢弃 + 仍宣告 OwnedCoherent + 无提交前后维护钩子 |
| MEM-BO-07 | P2 | missing_node | `service/A650Accelerator.cpp:650-655,1141` | `NativeAdrenoMemory.cpp:177-226` | BoImport 未实现未宣告；移植清单见 3.3 |
| MEM-BO-08 | P3 | flow_msm_deviation | `service/A650BoArena.cpp:39,52` | `kgsl.c:3505-3516`；`kgsl_sharedmem.c:1055-1075` | align_log2 12..24 校验后丢弃，固定 16 KiB |

## 附：结论标注

- `code_fact`：所有"代码里没有/有某逻辑"的断言（越界索引、无租约检查、无回滚、参数丢弃、无调用方等）。
- `inference`：panic 可达性、池耗尽、碎片化失败率等后果推断，正文已逐一标注。
- 唯一标注"未确认"：XNU `flush_dcache64` 的 clean-vs-clean+invalidate 精确语义（私有头不在仓内），但其第三参数为 phys 标志由框架仓声明佐证（`NativeLegacyDisplay.cpp:374`）。
