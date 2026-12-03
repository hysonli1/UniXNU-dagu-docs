# 内核侧准备清单：floor 打通 → 第一次真正建设备

日期 2026-12-03 ｜ 只读分析，未改代码、未跑构建
证据口径：`路径:行`（内核仓 `package/Gpu/…`，用户态 `UniXNU/.cache/mesa-work/src/freedreno/vulkan/…`，参考实现 `refs/other/SM8250_UniXNU-tb371fc/…`）。推断均标 **未确认**。

## 0. 一句话结论

内核链路能撑住"建设备"，但有 **3 处会在第一次建设备或首帧立刻失败/行为可疑**（客户端 BO 的 CPU 视图从未验证、单客户端准入缺失、cache 契约自相矛盾），另有 2 处在首帧必炸（`Submit` 的 iova 精确相等校验、128 个 BO 槽位 + 无上限 BO 缓存）。UFS 解耦（P0）**不建议现在做**，理由见 §4。

---

## A. floor 打通后第一次建设备的真实调用序

Turnip 侧顺序：`tu_CreateDevice` → `vk_device_init` → `tu_drm_device_init(= device_init)` → 队列 → `vk_meta_device_init` → `ir3_compiler_create` → `global_bo` → 空 shader（`tu_device.cc:2853/2871/2954/2974/2989/3042/3044/3065/3076`）。

| # | 客户端动作 | 记录规模 | 内核侧落点 | 现状 |
|---|---|---|---|---|
| 1 | `IOServiceOpen(IOAcceleratorES, 0x4147)` 第 2 次 open | — | `A650Accelerator.cpp:672-700` | ✅ 但现在**任何进程都能开第二份** |
| 2 | 隧道探测：selector 0..255 各发 `{NTNL,0xffffffff}` | in 8 B | `A650Accelerator.cpp:386-390`（任何 selector 都回 0） | ✅ 选中 selector 0 |
| 3 | `Query` | in 8 B / out 24 B | `:398-404`，回 `flags=0x2 max_bo=0x10000000`（`:1062-1063`） | ✅ |
| 4 | `GetDeviceInfo` | out 64 B | `:407-414`，`va=0x70000000+128 MiB`、`flags=kDeviceClientIova`（`:1085`） | ✅ |
| 5 | `SetPriority` | in 8 B | `:557-561` 只打日志 | ✅（仅记账） |
| — | `GetStatus` | — | `tu_knl_darwin.cc:2358-2364` 只在**有状态页**时调用 | ✅ 我们未宣告 `kParamsStatusPage`，不调 |
| 6 | `CreateQueue`（**不是 Turnip 发的**） | in 8 / out 8 | `:536-557` | ⚠️ 见 C4 |
| 7 | `BoAlloc(align_log2=12, contiguous=0)` | in 16 / out 8 | `:417-425` → `A650BoArena.cpp:34-80` | ✅ 小 BO 可过 |
| 8 | `BoMap(perms=3/1, writeback=0, share=2)` | in 32 / out 8 | `:428-436` → `A650BoArena.cpp:112-135`（0xE43 叶子） | ⚠️ 页表容量/窗口 |
| 9 | `BoCpuMap` → `IOConnectMapMemory64(token, Copyback\|Anywhere)` | in 8 / out 16 | `:563-574`；`clientMemoryForType` `:202-206` 强制 `|=kIOMapInhibitCache` | ❌ **未验证过**，见 C1 |
| 10 | 4×`tu_bo_suballocator_init` | — | 首块懒分配 | ✅ 不建 BO |
| 11 | 空/clear-blit shader 创建 | 每 shader 再走 #7/#8 | `tu_shader.cc:3881-3905` | ⚠️ BO 条数未实测 |
| 12 | 首帧 `Submit(queue=0, wait_fence=0)` | in 3104 / out 8 | `:439-479`；`buffers[i]={darwin_handle, bo->iova+offset, bytes}`（`tu_knl_darwin.cc:1614-1618`） | ❌ **必失败**，见 A-注 2 |
| 13 | `WaitFence` | in 16 B | `:482-487` | ⚠️ 见 C5 |
| 14 | `BoFree` / `BoCpuUnmap` | 8 B / 16 B | `:438-440`、`:576-583` | ✅ |

**A-注 1（#7/#8）**：页表只有 16 个 L3 槽位 = **最多 32 MiB 映射跨度**（`A650SmmuPageTable.h:76-77`），L2 槽 8 个（`:74`），表池 48 张（`:71-72`）。Turnip 的 VA 从 `va_start` 起密集下分配（`tu_knl_darwin.cc:693-720`），建设备期 BO 少且集中在前 2 MiB，**大概率能过**（未确认）；但单个 >32 MiB 的 BO、或窗口内碎片化到 >16 个 2 MiB 区段即 `BoMap` 失败。

**A-注 2（#12，必失败）**：内核要求 `iova == BO 的映射基址`（`A650Accelerator.cpp:467`），而 Turnip 发的是 `bo->iova + entries[i].offset`（`tu_knl_darwin.cc:1615`）。凡 `tu_cs` 落在 suballoc BO 内的命令流（`tu_bo_suballocator` 的 pipeline/event/vis 三处）offset≠0 → 一律 `kIOReturnBadArgument`。同一行下面 `bytes > bo_bytes` 也没算 offset（`:469`）。

**A-注 3（#12）**：`Submit` 内部同步等 fence（`A650Cp.cpp:640 return WaitFence(seq)`），与 Turnip 的"异步提交 + 单独 WaitFence"语义不符；超时返回 `kIOReturnTimeout`，而 Turnip 只认 `kIOReturnBusy` 可重试（`tu_knl_darwin.cc:2300-2312`），其余一律 `vk_device_set_lost`。

---

## B. 优先级清单

### B-1 必须在第一次建设备前做

| 项 | 为什么 | 量 | 怎么验 |
|---|---|---|---|
| **单客户端准入**：type=0x4147 且已有 live client → `kIOReturnBusy` | 地址空间/arena/页表全是**单例**：`gArena` 与 `A650Smmu` 挂在同一个 device 上（`A650Accelerator.cpp:1047-1051`）。Turnip 每个进程都从**同一个** `va_start` 播种（`tu_knl_darwin.cc:693-706`），第二个进程的 BO 会落在同一 iova，`A650SmmuPageTable::Map` 直接覆写叶子、不做占用检查（`A650SmmuPageTable.cpp:200-210`）→ 静默改写别的进程的 GPU 内存。参考实现把"第二次 open 必须 Busy"当契约（`refs/…/GpuProbe.cpp:1106-1108`） | S | 真机两进程各 open 一次：日志出现 `ATTEMPT#n` 且第二个返回 0x2d（Busy），第一个 client 的 BoAlloc/Submit 不受影响 |
| **收敛 cache 契约**（`kParamsOwnedCoherent`） | 三处互相矛盾，见 C1。要么宣告且真做 WB（Adreno 不 snoop，做不到），要么不宣告并让 CPU 视图确定是 NC | S（改 2 行）+ 1 次真机实验 | 用户态写 pattern → Submit 一个读该 BO 的 IB → CP 回写值比对（`A650Accelerator.cpp:740-760` 的自检模板可直接复用，但**必须换成客户端映射**，见下一项） |
| **验证客户端 BO 的 CPU 视图通路** | 已"实测通过"的自检走的是**内核自己的** `AllocMapped`+`Mapping()`（`A650Accelerator.cpp:740, 752` → `A650BoArena.cpp:83-108, 206-220`），**从未走过** `clientMemoryForType`（`:167-206`）。而 Turnip 在 `tu_bo_map` 后立刻往 `global_bo` 写字段（`tu_device.cc:3055-3090`），映射错就是插件进程崩、我们日志里什么都没有 | S | 建设备日志里出现 `BoCpuMap handle=… token=…`（`:571-573`）且随后出现下一条 `bo alloc`/shader 分配，说明写没崩；再叠加上一项的 pattern 实验 |

### B-2 必须在第一次真实 submit 前做

| 项 | 为什么 | 量 | 怎么验 |
|---|---|---|---|
| **`Submit` 改区间校验** | A-注 2，首帧必 `BadArgument` | S | 首帧 `enter Submit → Success`，`GetTimestamp` 继续递增 |
| **`Submit` 改异步** | A-注 3；且现在每次提交在 IOKit 调用里忙等（`WaitFence` 是 `kPollCount×kPollDelayUs` 的轮询，`A650Cp.cpp:527-543`），一帧多次提交就是 CPU 空转 + 长占 user client | M | 提交返回耗时 < 1 ms（`rec.call_us`，`tu_knl_darwin.cc:2253`）；连续 100 次 submit 无 lost |
| **BO 槽位与缓存上限** | 内核每 client 只有 128 槽（`A650BoArena.h:41`，全局 kMaxBo），槽满直接 `MemoryFailed`（`A650BoArena.cpp:41-46`）；而 Turnip 的 BO 缓存**默认无上限**（`tu_knl_darwin.cc:169-181, 802-806`：`TU_DARWIN_BO_CACHE_MAX_MB` 未设 → 0 → 不限）→ 缓存持有的 handle 永不 `BoFree`，槽位只增不减 | S | 跑 300 帧后 `bo alloc` 仍有成功；或临时设 `TU_DARWIN_BO_CACHE_MAX_MB=256` 对比 |
| **页表容量扩容** | A-注 1：16 L3 = 32 MiB 总跨度，任何真实场景不够 | M | 连续 BoMap 100 个 4 KiB BO 打散在 128 MiB 窗口全部成功 |
| **大 BO 去物理连续** | `Alloc` 固定 `IOMallocContiguous(AlignUp(size,0x4000))`（`A650BoArena.cpp:36,47,52`），Turnip 明明发 `contiguous=0`（`tu_knl_darwin.cc:1170`）；`IOMallocContiguous` 拿 32–112 MiB（Turnip 自己的注释：`tu_knl_darwin.cc:2604-2610` 提到单次 32–112 MiB 图像）几乎必败 | M | `BoAlloc(64 MiB)` 成功，且 CP 能读到该 BO 内容 |
| **`CreateQueue/CloseQueue` 变 per-client 并在 close 归还** | `gQueues[8]` 是**全局**、`gNextQueue` 只增（`A650Accelerator.cpp:536-557`），client 关闭不回收 → 8 次之后 `kIOReturnNoSpace`，且跨进程互相踩 | S | 反复 open→create 8 次→close，再 open 仍能 create |

### B-3 可以后置

- `BoImport`(16)/`SubmitManifest`(19)/`GetSurfaceGen`(20)：**不宣告就不会被调用**（`tu_knl_darwin.cc:1220` 的 HostImport 门、`:1478` 的 SurfaceGen 门、`:2170` 的 SubmitManifest 门），风险为零。（`BoImport` 同时是将来做 IOSurface 互通的前提。）
- `Status` 恒 0：`GetStatus` 只在有状态页时被调（A#6），且 `faults=0` 语义就是"从未检测到上下文丢失"（`A650Cp.cpp:583-590`），不阻塞。
- `SetPriority` 真参与 DVFS、多队列独立 ring、`BoUnmap`（**ABI 里没有这个方法**，见 C6）、ZAP。

---

## C. 风险点

**C1 cache 契约（最高优先级，且现在是"靠巧合工作"）**
四个事实同时成立：(a) 我们宣告 `OwnedCoherent`（`A650Accelerator.cpp:1062`），ABI 语义是"GPU 侧写回 inner-shareable"（`UniXNU/drivers/Adreno740/NativeAdrenoABI.h:49`）；(b) GPU 侧叶子 `AttrIndx=0`，MAIR0=`0xFF44` ⇒ attr0=`0x44`=**Normal Non-Cacheable**（`A650Smmu.cpp:419-432`、`A650SmmuPageTable.h:20-26`），跟"写回共享"完全相反；(c) Turnip 因此用 `kIOMapCopybackCache` 建 CPU 映射（`tu_knl_darwin.cc:1322-1325`）；(d) 我们的 `clientMemoryForType` 又强行 `*options |= kIOMapInhibitCache`（`A650Accelerator.cpp:202-206`）。
⇒ shader 读到脏数据的**充要条件是 (c) 赢**。若 (d) 赢则一切正确但慢。谁能赢取决于 XNU 里 `mapClientMemory64` 如何合成"调用方 flags"与"clientMemoryForType 返回的 options"——**未确认**（本机没有可读的 iokit 源码，`unixnu-dagu/UniXNU` 不含 `iokit/`）。这不是可以放着不管的"实现细节"：两个 cache 位同时置位是未定义组合。
建议收敛方向：**承认硬件不 IO 一致**（Adreno 不 snoop CPU cache，MAIR0 已是 NC），取消 `kParamsOwnedCoherent` 宣告，`clientMemoryForType` 只返回一个确定的 cache 模式，`tu_knl_darwin.cc` 侧自然回落到 `kIOMapWriteCombineCache`（`:1325`）。代价：`device->memory` 少一个 `HOST_CACHED` 类型（`tu_device.cc:1770-1783`），但 `types[0]` 始终是 `DEVICE_LOCAL|HOST_VISIBLE|HOST_COHERENT`（`:1760-1765`）——即 floor 的 `RING_MEMORY` 需求与 `OwnedCoherent` **无关**。ARCHITECTURE §9.3 说"必须宣告否则 BelowFloor"与这段代码不符，**建议重新验证**（未确认）。

**C2 `BoAlloc` 物理连续**：`AlignUp(size, 0x4000)`（`A650BoArena.cpp:47`）意味着 4 KiB 的请求实占 16 KiB；`IOMallocContiguous` 对大尺寸会失败或极慢，且连续池会被长期碎片化。Turnip 的 `contiguous=0`（`tu_knl_darwin.cc:1170`）明确表示"不要求连续"，我们却硬给——这是自找的限制，与 §B-2 的"去连续"是同一件事。

**C3 `BoMap` writeback**：Turnip **永远**发 `writeback=0`（`tu_knl_darwin.cc:1180`），我们 `(void)writeback; (void)shareability;`（`A650BoArena.cpp:127`）——注意这与 `OwnedCoherent` 的宣告并不一致：即使宣告了，Turnip 也不会在 `BoMap` 里要 WB。所以"BO 对 CPU 可缓存、对 GPU 写回"在这套 ABI 里**只由 `Params.flags` 表达，`BoMap.writeback` 是死字段**。要做 WB 必须改叶子属性表（新增 AttrIndx=1=0xFF），并补每提交的 `dc civac`，而那正是 `SubmitManifest`(19) 的用途（它携带精确的 handle+页区间+读写位，`A650Abi.h:255-275`）——这解释了 19 为什么存在，也说明"真 WB"是一条完整链路，不能只改一行。

**C4 `CreateQueue` 多队列**：Turnip 的 `darwin_submitqueue_new` 只写 `msm_queue_id=0`（`tu_knl_darwin.cc:520-526`），`Submit` 恒发 `queue=0`（`:2185-2187`）——所以**多队列在内核侧目前是纯记账**，且 `Submit` 的队列校验对 0 直接放行（`A650Accelerator.cpp:445-451`）。语义后果：所有队列共用一条 ring、一个全局 fence 序列，队列间**只剩全序、没有任何并行/优先级**。对 bring-up 可接受；一旦 bridge 依赖"两个队列可并发"，就会表现为帧内串行（正确但慢）。真正的隐患是槽位泄漏（§B-2）。

**C5 fence 语义**：`WaitFence` 用 `>=` 比较（`A650Cp.cpp:527-536`，注释说明官方语义就是"至少到"），但每次提交前把 `memptrs.fence` **清零**（`:618-620`）——在"清零→CP 回写"的窗口内，任何对**旧** fence 的查询都会读到 0 而报未完成。对单线程无影响，但 Turnip 有独立的 fence watcher 线程（`tu_knl_darwin.cc:1762-1800`），可能吃到假 `VK_TIMEOUT`；`darwin_reap_locked` 用 `timeout=0` 轮询判定能否回收（`:943`），假超时只会延迟回收，不会错（未确认）。另：`WaitFenceTimeout` 在 `timeout_ns=0` 时只轮询一次（`A650Cp.cpp:549-551`），与 Turnip 的 0 超时轮询语义一致。

**C6 SMMU 页表与 `Unmap` 并发**：**用户态根本没有 Unmap 方法**——`A650BoArena::Unmap`（`:141`）在 `package/Gpu/` 内无调用者，唯一路径在 `Free` 里（`:163`）。所以"Unmap 与走表并发"目前是**不可达路径**，可以降级。真正的并发风险在 `Free`：`Unmap`+TLBIALL（`A650Smmu.cpp:171-179`）之后立刻 `IOFreeContiguous`（`A650BoArena.cpp:168`），如果 CP 还有在途提交引用该 BO，就是物理页 UAF。现在靠 `Submit` 同步等待（C-注/A-注 3）掩盖了它，**一旦把 Submit 改异步（§B-2），必须同时引入 retire/延迟释放**——Turnip 侧本来就有 retire 队列（`tu_knl_darwin.cc:1452-1510, 734-760`），内核侧要配合的是"`BoFree` 返回 `kIOReturnBusy` 而不是强杀"，而我们的 `Free` 永远返回 Ok。

---

## D. GPU↔UFS P0 解耦：现在**不做**

**理由**
1. 对"第一次建设备"零收益也零风险：P0 不碰任何 GPU 代码路径，`NativeUfs.cpp:3134-3148` 的 4 个 `weak_import` 只是**链接载体**，与 GPU 行为无关。
2. 真正有价值的是 P1（独立 `IOService`），而 P1 **会改 boot 时序**：现在是 UFS `startRoot` 内的确定性调用点（在 `boot_log_tick(0)`/`boot_log_mark_boot()` 之后，`NativeUfs.cpp:3128-3148`），P1 之后变成 IOKit 匹配驱动的 `start`，受 `IOResources` 匹配顺序和 addon 挂载影响，必须单独做一轮冷启动验证。只做 P0 等于把风险提前引爆而拿不到收益。
3. 改动落在 boot 必经路径 + `[kernel] archives` 列表（`board.toml:39-60`，GPU 走 `build-dagu-gpu-kernel.py` → `libDaguA650Gmu.a` → `libShengUfs.a` 三级 carrier，见 `scripts/build-dagu-gpu-kernel.py:6-11`）。回归会表现为"启动链坏了"，与 GPU 调试共用同一条日志通道，**无法二分**。
4. 最容易做错的点恰好最贵：所谓"中性文件"若仍放在 UFS archive 里就不能引用 GPU 符号，否则只是换个名字；若改用函数指针注册，就新增了"GPU 入口可能静默不执行"的失败模式——而 boot arg 已经被证明会静默失效（1000 字节截断，`ARCHITECTURE.md:148-152`），这类问题最难查。
   ⇒ 结论：P0 该做，但要**单独一轮**、以"逐条日志等价"为验收，不和设备调试混在同一轮构建里。

**P0 最小改动清单（备好，暂不执行）**
1. `package/NativeUfs-dagu/NativeUfs.cpp:3134-3148`：4 组 `extern … __attribute__((weak_import)); if (&f) f();` → 1 个 `extern "C" void dagu_platform_late_init(void);` + 1 次调用。**调用点、先后顺序、boot arg 名一律不变。**
2. 新增 `package/DaguPlatformLateInit.cpp`：`dagu_platform_late_init()` 的函数体就是现在 `DaguGpuStubs.cpp:157-181` 的 boot-arg 分发（`dagu-gpu-m1/m2/smr/smmuctx`、`dagu-gpu-start`），外加 `dagu_gmu_probe_run()` 的 cmd-db/SMMU dump 开关；默认值、gating 语义逐字照搬。
3. 删除 `DaguGpuStubs.cpp` 里被吸收的 `dagu_gpu_probe_run`，其余三个空壳定义（`dagu_gpu_power_probe_run`/`dagu_gpu_smmu_probe_run`/`dagu_gmu_probe_run`）随 UFS 侧引用一起删（UFS 只剩一个钩子后它们再无引用）。
4. 不动 `board.toml` 的 archives（P2 才给 GPU 单独 `[kernel] archives` 条目、删 `DaguGpuStubs.cpp`）。
5. 验收：产物 sha256 与改前比对 + 一次冷启动，日志中 `published: NativeAdrenoGpu`、`matching IOAcceleratorES -> 1`、`gpu addon: extensions stage=5 status=0` 与改前**逐条一致**（这是"纯解耦"的唯一判据）。
6. 回滚预案：单文件回退（NativeUfs.cpp + 新增文件删除）。

---

## E. 未确认清单（需要一次真机实验或源码才能定）

1. `mapClientMemory64` 里"调用方 flags"与"`clientMemoryForType` 返回 options"的合成规则 → 决定 C1 的实际赢家。
2. 建设备期实际的 `BoAlloc` 次数与 iova 分布（决定 A-注 1 会不会在建设备阶段就炸）。
3. metal2vulkan bridge 是否在建设备前调 `CreateQueue`（Turnip 侧确认不调，bridge 侧无源码）。
4. A650 在 dagu 这条 SoC 配置下是否存在条件性 IO 一致性（无 TRM，只能实验证伪）。
5. `borrowed_max_bo`：`max_bo_bytes` 直传 256 MiB（`A650Accelerator.cpp:1063`），Turnip 可能据此申请超大单 BO，实际 `IOMallocContiguous` 上限未知。
