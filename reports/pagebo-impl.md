# GAP-09 实现：BO 不再要求物理连续（分段分配 + 逐段映射）

> 证据等级：`code_fact` = 读到的源码行；`measured` = 真机 bootlog 实测；`model` = 按同一控制流写的模型穷举。
> 行号对应改动**后**的工作树。真机语料：`gen/bootlog/boot-fl05-20261204-0445/untagged-042729/msgbuf.txt`（下称 `[L:行]`）。
> 本改动只碰 `package/Gpu/service/A650BoArena.{h,cpp}`；未动 `A650Smmu*`、ABI、方法号、`Result`。

---

## 0. 结论先行

1. **快路径逐字节等价**：`IOMallocContiguous(bytes, kAllocAlign)` 成功时走的代码与改动前完全一致（单 PA、`IODeviceMemory` + `map`、`withPhysicalAddress`、`IOFreeContiguous(e.raw)`）。
2. **慢路径**在快路径失败时启动：按 2 MiB → 256 KiB → 64 KiB → 4 KiB 贪心拼出**同样字节数**（不缩 size、不改客户端请求），段内连续、段间不连续。
3. 6 MiB BO 的段数（`model`，与实现同一控制流）：
   | 情况 | 段数 | 每段大小 |
   |---|---|---|
   | 2 MiB 可用 | **3** | 2 MiB |
   | 2 MiB 不可用 | 24 | 256 KiB |
   | 2 MiB + 256 KiB 不可用 | 96 | 64 KiB |
   | 只有 4 KiB 可用 | **1536** | 4 KiB |
4. `./package/Gpu/tests/run-host-tests.sh` → **PASS**；内核侧用 XNU 编译记录做 `-fsyntax-only`（`DEVELOPMENT` + `IOALLOCDEBUG` + `-Wall -Wextra -Werror`）→ 0 error。
5. **主要担忧**在"6 MiB 全 4 KiB 段"：不是分配不出来，而是 **Map 阶段 1536 次 `MapUnpriv`**，每次在真机上约 19–30 ms 墙钟（`measured`，见 §4），合计 **≈31 s**。这就是本实现按"段"而不是按"页"调用 `MapUnpriv` 的原因（§4.3）。

---

## 1. 改动摘要

### 1.1 `package/Gpu/service/A650BoArena.h`（+38 / −2）

| 位置 | 改动 |
|---|---|
| public 常量 | 新增 `kMaxExtents = 2048`（段表上限；6 MiB 全 4 KiB = 1536） |
| private 类型 | 新增 `struct Extent { void *raw; UINT64 pa; UINT32 bytes; UINT32 reserved; }` |
| `Entry` | 新增 `UINT32 extent_count` / `UINT32 extent_bytes` / `Extent *extents`（`nullptr` = 快路径） |
| private（仅 `DAGU_GPU_KERNEL`） | 声明 `AllocFragmented` / `BuildDescriptor` / `FreeExtents` / `MapExtents` |
| 文档 | `Alloc` 的注释从"始终用 IOMallocContiguous"改为"连续性不再是硬需求" |

`extent_bytes` 必须存：`IOFree` 的 size 要和 `IOMalloc` 完全一致（`IOLib.cpp:566-576` 用传入 size 归还；`IOFreeAligned_internal` 见 `:606-616`），段表容量不能事后反推。

### 1.2 `package/Gpu/service/A650BoArena.cpp`（+230 / −10）

| 函数 | 改动 |
|---|---|
| `Alloc` | `if (!raw)` 里新增慢路径分支；快路径以下逐行未动 |
| `FreeExtents`（新） | 逐段 `IOFreeContiguous` + `IOFree` 段表 + 三个字段清零 |
| `BuildDescriptor`（新） | 段表 → `IOMemoryDescriptor`：单段 `withPhysicalAddress`，多段 `withAddressRanges` |
| `AllocFragmented`（新） | 贪心分段：段表分配、块大小阶梯、脏零行 flush、descriptor + 内核 CPU 视图、日志 |
| `MapExtents`（新） | 逐段一次 `MapUnpriv`；失败时 `Unmap(iova, off)` 回滚已建部分 |
| `Map` | `extent_count > 1` → `MapExtents`，否则原来的一次 `MapUnpriv`（含原错误日志）；成功日志分两版 |
| `Free` | 在释放 `descriptor` 之后、`e.raw` 之前加一行 `FreeExtents(&e)`（快路径 no-op） |
| `Descriptor` | 改调 `BuildDescriptor(&e)`；单段分支与改动前等价 |

**没有**在 `A650BoArena` 里重写逐页 PTE 循环：`A650SmmuPageTable::Map`（`smmu/A650SmmuPageTable.cpp:174-190`）本身就是
`for (n < pages) l3->virt[(va>>12)&0x1ff] = (pa + (n << 12)) | leaf_bits;`（`:184-188`）—— 它只要求**这一段内** `pa` 连续。
所以"段内一次 `MapUnpriv`"就能写满 512 个 PTE，不需要改 `A650Smmu`，也不需要按页调用。

---

## 2. 为什么不会破坏 F1

F1 的机制（`_work/reports/devcreate-audit.md`）：`clientClose` 时若 BO 的 `IOMemoryDescriptor` retain 计数 > 1，
说明用户态 `IOConnectMapMemory64` 的 PTE 还指着这块物理页；此时释放 = UAF。于是 `Free` 返回 `Busy`，
`ReleaseAllFor` 只把 BO 标 `orphaned`、摘 `owner_pid`，由下一次 `Alloc` 入口的 `ReapOrphans` 延后回收。

本改动**没有动**这条链的任何一步：

1. `Free` 的判定顺序不变：先 `getRetainCount() > 1 → Result::Busy`（`A650BoArena.cpp:483-486`），
   再 `Unmap`、再 release `map`/`descriptor`、最后才 `FreeExtents` + `IOFreeContiguous(e.raw)`。
   `Busy` 提前返回时**一段都没释放**，段表也留着 → 孤立 BO 仍然"整块活着"，语义与单块时代一致。
2. descriptor 仍然**只建一份、缓存到 Free**（这是 F1 的前提：`IOConnectUnmapMemory64` 会再次调
   `clientMemoryForType`，只有同一份描述符的映射才被它 unmap）。慢路径把它从"懒建"提前到 `Alloc` 时建，
   对象生命周期反而更固定；`Descriptor()` 仍然是 "有就返回、没有才建"。
3. `ReleaseAllFor` / `ReapOrphans` / `SetOwner` 一行未改。
4. 多段 BO 的 `Unmap`/`Free` 都只用 `(e.iova, e.bytes)` 这一段连续 IOVA（`smmu_->Unmap` 按页清叶子），
   与物理段数无关。

---

## 3. 慢路径：段大小策略与最坏情况

### 3.1 策略（`code_fact`，`A650BoArena.cpp:177-232`）

```
level = 0                        # 当前允许的最大块，失败后只降不升
while got < bytes:
    pick = level; while pick<4 and chunk[pick] > (bytes-got): pick++
    if pick >= 4 or n >= cap: break
    raw = IOMallocContiguous(chunk[pick], 4096, &phys)
    if not raw:                  # 这个大小拿不到连续物理 → 永久降级
        if pick == 3: break      # 4 KiB 也失败：放弃
        level = pick + 1; continue
    flush_dcache64(phys, chunk[pick], 1)
    ext[n++] = {raw, phys, chunk[pick]}; got += chunk[pick]
```

- **单调降级**：一旦某个大小失败，之后的块都 ≤ 它。不会因为"后来内存松了"再退回大块——避免在压力下反复失败/扫描（`kmem_alloc_contig` 每次失败都会扫一遍空闲页表，见 `[L:2767]` 的 `scanned 208577 pages`）。
- `bytes` 已是 16 KiB 倍数（`AlignUp(size, kAllocAlign)`），每块都是 4 KiB 倍数 ⇒ 剩余量恒为 4 KiB 的倍数，`pick >= 4` 与 `n >= cap` 两个 `break` 都只是不变量被破坏时的保护。
- **容量**：`cap = min(bytes/4096, kMaxExtents=2048)`，段表一次性 `IOMalloc(cap * sizeof(Extent))`，6 MiB ⇒ 1536 × 24 B = **36 KiB**。不用动态增长：增长路径（IOMalloc→memcpy→IOFree）在压力下多两次失败点，而且最坏情况下预分配的量恰好是需要的量。
- **单段结局也算慢路径**（`extent_count == 1`）：`Alloc` 打的仍是 `fragmented: 1 extents`，但 `Map`/`Descriptor`/`Free` 都会退回单块分支（`extent_count > 1` 才走多段）。

### 3.2 最坏情况（6 MiB 全 4 KiB）

| 项 | 数量 | 成本来源 |
|---|---|---|
| `IOMallocContiguous(4096, 4096)` | **1536 次** | 每次 = `kmem_alloc_contig(num=1, max_pnum=0xFFFFF)`，见 §3.4 |
| `flush_dcache64(phys, 4096, 1)` | 1536 次 | 每段一次（脏零行，理由同快路径） |
| 段表 `IOMalloc` | 1 次 × 36 KiB | 非连续，压力下比连续分配稳 |
| 段表 `IOMalloc` 临时 ranges（首次 BoCpuMap） | 1 次 × 24 KiB | `withAddressRanges` 会拷贝，临时数组用完即 free |
| `MapUnpriv` | **1536 次** | 见 §4（这是真正的瓶颈） |

`model` 穷举（1..256 MiB 中所有 16 KiB 倍数 × 16 种"哪些块大小不可用"组合 = 262144 组，按同一控制流复算）：
**0 例**出现"本可以继续凑却提前放弃/越界/不收敛"。其中超过 8 MiB 的 BO 在"只剩 4 KiB 可用"时必然
凑不满（2048 × 4 KiB = 8 MiB 是上限），此时返回 `Result::MemoryFailed`——这是 `kMaxExtents` 的**设计上限**，
不是 bug；2 MiB 可用时 256 MiB 也只要 128 段，所以上限只影响"极端碎片 + 超大 BO"。

### 3.3 为什么 `IOMallocContiguous(4096, 4096)` 可能失败，且失败概率最低（`code_fact`）

`IOMallocContiguous`（`iokit/Kernel/IOLib.cpp:848-897`）在给了 `physicalAddress` 时走：

```
physicalMask = 0xFFFFFFFF ^ (alignment - 1)              # alignment=4096 → 0xFFFFF000
bmd = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(kernel_task,
          kIOMemoryPhysicallyContiguous, size, physicalMask)
```

`IOBufferMemoryDescriptor::initWithPhysicalMask`（`iokit/Kernel/IOBufferMemoryDescriptor.cpp:239-252`）把 mask 还原成
`alignment = 0x1000`、`highestMask = 0xFFFFFFFF`，再到 `IOKernelAllocateWithPhysicalRestrict`
（`IOLib.cpp:719-793`）：

```
kmem_alloc_contig(kernel_map, &virt, size=4096,
                  alignMask=0xFFF, max_pnum=atop(0xFFFFFFFF)=0xFFFFF, low_pnum=0,
                  KMA_ZERO|KMA_LOMEM? ...)
```

即 **"任意一枚 4 GiB 以下的空闲页，清零"**。它只在"4 GiB 以下一枚空闲页都没有"时失败。
对照真机日志 `[L:2767]`：`vm_page_find_contiguous(num=1536,low=1048575): found 0 pages ... scanned 208577 pages`：
208577 页 ≈ 815 MiB 的低区（`low` = 0xFFFFF 同上），wired 118201 页 ≈ 462 MiB ⇒ 仍有约 350 MiB 分散空闲页，
**凑不出 1536 页连续，但凑 1536 枚单页绰绰有余**。这就是把 4 KiB 当兜底的依据。
（注意：无论快慢路径，物理地址都在 4 GiB 以下——`kAllocAlign=0x4000` 的旧掩码 `0xFFFFC000` 同样是 32 位掩码，行为一致。）

### 3.4 顺序与释放

`AllocFragmented` 失败时先逐段 `IOFreeContiguous` 再 `IOFree` 段表，`Entry` 保持 `handle == 0`（槽位仍空），
不把半成品留在 arena 里。`BuildDescriptor` 失败也走同一条回滚（`FreeExtents(e)`）。
`Free` 时先 release descriptor 再逐段释放物理页——descriptor 必须在页还在时先放手（`getRetainCount` 检查也已在此之前做过）。

---

## 4. 性能：数据，不是形容词

### 4.1 `measured`：一次 `MapUnpriv` 的墙钟（bootlog 同调用内相邻两行）

| 间隔 | 值 | 说明 |
|---|---|---|
| `[L:2772]→[L:2774]` | 213.921676 → 213.960711 = **39.0 ms** | `Alloc` 日志 → `Map` 日志（6 MiB，含客户端往返） |
| `[L:2773]→[L:2774]` | 213.941751 → 213.960711 = **19.0 ms** | `smmu map`（已写完 PTE）→ `bo Map`：**只有 TLBIALL + TLBSYNC + 返回 + 一行日志** |
| `[L:2765]→[L:2766]` | 215.370191 → 215.398626 = **28.4 ms** | 16 KiB BO 的同一段路径 |
| `[L:2763]→[L:2764]` | 213.722890 → 213.752564 = **29.7 ms** | 4 KiB BO 的同一段路径 |

同一段路径与 BO 大小**无关**（4 KiB 与 6 MiB 都是 20–30 ms）⇒ 每次 `MapUnpriv` 是**固定开销**，不是按页成本。

对照一条纯日志间隔（同函数内、中间只有一个计数器自增）：
`[L:2793]→[L:2794]`（`A650UserClient.cpp:278` noteClose → `:283` totals）= 216.583178 → 216.602303 = **19.1 ms**。
⇒ 这 20–30 ms 里很大一部分是 `kprintf` 本身（`LOG_S_INFO` 直接调内核 `kprintf`，无缓冲，见 `DebugUtil.h:74-81`）。
`A650KernelIo::Barrier()` 是 `OSSynchronizeIO()`（`A650KernelIo.cpp:44-47`），不是轮询，所以不能把时间全算给 TLBSYNC；
两者我**没有**在真机上分开测过（`未确认`），但总量是实测的。

### 4.2 外推

| 场景 | `MapUnpriv` 次数 | 估计耗时（按 20 ms/次） |
|---|---|---|
| 快路径（今天） | 1 | ~20 ms |
| 6 MiB / 3 × 2 MiB | 3 | ~60 ms（+40 ms） |
| 6 MiB / 24 × 256 KiB | 24 | ~0.5 s |
| 6 MiB / 96 × 64 KiB | 96 | ~1.9 s |
| **6 MiB / 1536 × 4 KiB** | **1536** | **~31 s** |

### 4.3 因此：按"段"调，不按"页"调

任务书 §2 写的是"对每段内再按页调 `MapUnpriv`"，同一份任务书的注意项又说"若发现 `MapUnpriv` 的逐页循环已经支持非连续（即它只写一页），就利用它，不要重复实现"。
两条合起来只有一种自洽读法：**段内调用一次、由 `MapUnpriv` 内部的页循环展开**。证据：

- `A650SmmuPageTable::Map`（`A650SmmuPageTable.cpp:174-190`）对一个 `(iova, pa, bytes)` 就写 `bytes/4096` 个 PTE，`pa` 按页递增；
- 每调一次 `A650Smmu::MapWithBits`（`A650Smmu.cpp:130-169`）就多一次 `vm_.Flush()` + `TLBIALL` + `TLBSYNC` + **一行 `kprintf`**；
- 按页调 = 1536 次调用 = §4.2 的 31 s，**和全 4 KiB 段的最坏情况一样贵**，而按段调在 2 MiB 命中时只要 3 次。

即：按段调**严格不差于**按页调（最碎时两者都是 1536 次），而在正常情况下便宜 512 倍。段内连续性由
`IOMallocContiguous` 的语义保证（那是一整块连续物理），不构成"依赖不该依赖的东西"。

### 4.4 我仍然担心的事（6 MiB 全 4 KiB）

1. **31 s 的一次 BoMap**：客户端/看门狗能不能等？Turnip 的 `vkCreateDevice` 之前已经在这台机器上耗 86 s（`[L:1988]` 128 s → `[L:2772]` 214 s 之间是同一轮设备创建），所以 31 s 大概**不会**超时，但会把一次创建推到分钟级。
2. **1536 行 `smmu map` 日志**：每行 ~19 ms（§4.1），光日志就占 29 s，同时把 bootlog 撑大 ~200 KB。若真机出现这种日志，说明内存已经碎到 64 KiB 都拿不到，此时更应该看的是 `fragmented: 1536 extents` 那行。
3. **`Free` 不成问题**：1536 次 `IOFreeContiguous` 不打日志、不做 TLBI，量级是毫秒（`model`，未在真机测）。
4. **概率**：要走满 4 KiB 阶梯，必须 2 MiB、256 KiB、64 KiB **三级全失败**。`[L:2767]` 这种压力下 2 MiB 都可能成功（真机上 6 MiB 单块在 zone_gc 后成功过两次），64 KiB 全失败意味着低区几乎耗尽——那时 6 MiB 本身也不该分配成功。

---

## 5. 真机判据（下次上机只看这几行）

| 想知道 | grep 这个 | 含义 |
|---|---|---|
| **慢路径命中** | `fragmented: 3 extents (largest=0x200000)` | 6 MiB 连续分配失败、被拆成 3 段 2 MiB；后面紧跟 `extent[i] ...` 若干行（≤8 段才打） |
| **仍是快路径** | `alloc handle=0x.. pa=0x.. bytes=0x600000 live=` | 没有 `fragmented` 字样 ⇒ 一次连续分配成功，行为与改动前完全相同 |
| **降级发生了** | `fragmented alloc: chunk 0x200000 unavailable ... degrade to 0x40000` | 2 MiB 那一级拿不到；括号里是"已凑到/总量" |
| **彻底失败** | `fragmented alloc failed: got 0x.. of 0x600000 in N extents (cap=1536)` | 连 4 KiB 都失败或段表满 ⇒ 客户端仍会看到 `OUT_OF_DEVICE_MEMORY`，但这次日志能证明是"真的没页" |
| **多段映射成功** | `map handle=0x.. bytes=0x600000 extents=3 iova=0x70026000` | 多段 BO 的 BoMap 成功；单段/快路径打的仍是 `map handle=... blank=0x0` |
| **映射失败并回滚** | `map refused by smmu (r=.., fragmented): ... extent=1/3 ... (rolled back)` | 页表失败，已建部分已经 `Unmap` 掉，BO 可以重试 |
| **段表/描述符内存不足** | `extent table IOMalloc(...) failed` / `descriptor for N extents failed` | 慢路径的元数据分配失败（元凶是内核堆，不是物理连续） |
| **内核 CPU 视图失败（非致命）** | `kernel CPU map failed (N extents); GPU mapping is still available, Mapping() will fail` | BO 仍可给 GPU 用，只是 `Mapping()` 不可用 |
| 顺带确认 | `smmu map iova=` 的**条数** | 等于 `MapUnpriv` 调用次数 = 段数（3 段应有 3 条），可直接验证 §4.3 的选择 |

---

## 6. 已知语义差异 / 风险（都只发生在慢路径）

1. **PA 对齐从 16 KiB 降到 4 KiB。** 快路径仍 `kAllocAlign=0x4000`；慢路径每段只要求 4 KiB。`e.pa` 只用于日志和单段 descriptor，没有任何使用者依赖 16 KiB 对齐（`grep` 结果：`e.pa` 只在 `Alloc` 日志、`Descriptor`、`Map` 的 `blank=` 里出现）。
2. **慢路径在 `Alloc` 时就建 descriptor + 内核 CPU 映射**（快路径仍是 `IODeviceMemory` + `map`，懒建 descriptor）。理由：内核 CPU 视图要覆盖整段 BO 需要一个多段 descriptor，而它只能由段表生成。内核映射失败只降级（`Mapping()` 返回 `MemoryFailed`），BO 留给 GPU 用。
3. **多段 descriptor 用 `IOMemoryDescriptor::withAddressRanges(ranges, n, kIODirectionOutIn, task=NULL)`**：`task=NULL` 时它自己补 `kIOMemoryTypePhysical64`，和 `withPhysicalAddress` 是**同一条代码路径**（`IOMemoryDescriptor.cpp:1713-1718` 与 `:1755-1777`），只是段数 1 → N；用户态 `IOConnectMapMemory64` 拿到的仍是**连续 VA**。
   **待真机验证的一点**：`populateDevicePager` 里有个 `#if DEBUG || DEVELOPMENT` 的
   `pmap_has_managed_page` 告警（`IOMemoryDescriptor.cpp:5239-5245`），多段时是按段循环的，最坏会有 1536 条 backtrace。
   但现有 6 MiB **单段**物理映射在整份 dump 里该告警 **0 次**（`grep -c "managed page"` = 0），说明这些页要么不走
   `populateDevicePager`、要么不算 managed —— 两种情况对多段同样成立。这条如果真机出现，按"日志洪水"处理而不是按"功能错误"处理。
4. **段表内存**：6 MiB 全 4 KiB 时 36 KiB `IOMalloc`，比 6 MiB 物理小两个数量级，但它在**压力路径**上；失败即整体失败（明确，不半途）。
5. **`kMaxExtents = 2048` ⇒ 4 KiB 级只能覆盖 8 MiB**。> 8 MiB 的 BO 在"只有 4 KiB 可用"时必然失败。要提高上限只改这一个常量（段表内存线性增长：每段 24 B）。
6. **没有改 `A650Smmu`**：`MapUnpriv` 的逐页循环正好是需要的语义（§4.3），改它反而要动已验证的 TLBI 行为。

---

## 7. 验证做了什么、没做什么

做了：

1. `./package/Gpu/tests/run-host-tests.sh` → 末两行：
   ```
     cnoc: cn0=0x50074 data=0x40000000
   PASS
   ```
   （host 构建 `Alloc` 仍返回 `Unsupported`，所以这个脚本验证的是"host 分支仍可编 + 既有契约不变"，**不**覆盖慢路径运行时。）
2. 内核侧语法/语义检查：用 `out/dagu/ipados-17.7.11-21H461/dagu/tree/build/xnu/ios-obj/DEVELOPMENT_ARM64_BCM2837/iokit/DEVELOPMENT/IOPlatformExpert.cpo.json`
   这份 XNU 编译记录拼出与 `scripts/build-dagu-gpu-kernel.py` 相同的 clang 命令行（`-DDAGU_GPU_KERNEL=1` + 本包 include + `-Wall -Wextra -Werror -fno-exceptions -fno-rtti`），
   加 `-fsyntax-only` 跑 `A650BoArena.cpp`：**0 error / 0 warning**。并用"注入 `#error` 的副本"做负对照确认这套命令真的会报错（它确实报了）。
   （这里**没有**跑 `build-all.sh`，也没有写 `out/` 里的任何产物。）
3. `model`：按同一控制流穷举 262144 组（1..256 MiB × 16 种块大小可用性）验证终止性/不超 `cap`/凑满即止。

没做 / 做不到（交回给下一步）：

- 真机运行验证（本机没有设备）——§5 的判据就是为这次上机准备的。
- 多段 `withAddressRanges` 的用户态映射在真机上的实际行为（§6.3）。
- "慢路径 BO 被 CPU 写入后 GPU 读到一致数据"（cache 语义）：物理页与快路径同源（`IOMallocContiguous` + `kIOMapInhibitCache` 映射），**预期**一致，但没在真机验证。
