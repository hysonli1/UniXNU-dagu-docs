# GPU 客户端「设备创建」路径 · 崩溃/挂死缺陷审计

> 审计对象（逐行走查，全部为当前工作树内容，2026-12-04）：
> `package/Gpu/service/A650UserClient.cpp`（20 方法分派、clientMemoryForType、clientClose、free、隧道）、
> `package/Gpu/service/A650BoArena.cpp`（Alloc/Map/Unmap/Free/Descriptor/Mapping/CpuToken/SetOwner/ReleaseAllFor）、
> `package/Gpu/smmu/A650Smmu.cpp`（Map/MapUnpriv/Unmap/MapWithBits）、
> `package/Gpu/smmu/A650SmmuPageTable.cpp` + `.h`（Map/Unmap/Alloc/Flush/GetL2/GetL3）、
> `package/Gpu/vm/A650Vm.h`、
> `package/Gpu/service/A650Publish.cpp`（MakeUserClient、PublishAccelerator/gInfo）。
>
> 交叉证据：`UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc`（客户端，即真机上的调用方）、
> `UniXNU-dagu/out/dagu/ipados-17.7.11-21H461/dagu/tree/.cache/xnu-work/iokit/Kernel/*`（XNU 语义，只读）、
> 参考实现 `refs/other/SM8250_UniXNU-tb371fc/drivers/Adreno650/`。
>
> 证据规则：`code_fact` = 我本人读到的行；`inference` = 由这些行推出的因果，不当作事实；
> 读不到/无法判定的一律写 **未确认** 并列出所需证据。本报告不修改任何被跟踪文件。
> 旧审计（`gpu-audit/service-abi.md`）的行号是重构前 `A650Accelerator.cpp` 的，本报告不沿用，
> 已被修复的旧结论单独列在 §③。

---

## ① 发现（严重度 P0 → P3，同级内按「被触发的难易」排序）

### F1 · P0 · 物理页在任何用户 PTE 仍存活时被释放，且**没有任何强制拆视图手段**

**崩溃/挂死点**：`A650BoArena.cpp:243` 的 `IOFreeContiguous(e.raw, e.bytes)`。

- `code_fact`：`Free()` 里只做四件事——摘 GPU 映射（`:236`）、放掉内核非缓存视图 `e.map`（`:238`）、
  放掉缓存描述符 `e.descriptor`（`:239-242`）、**直接 `IOFreeContiguous` 物理页**（`:243`）；
  全程**不检查**该 BO 是否还有存活的 `IOConnectMapMemory64` 映射（Entry 里根本没有租约/计数，`A650BoArena.h:85-99`）。
- `code_fact`：`BoCpuMap` 只回 token/bytes（`A650UserClient.cpp:516-531`），不记租约；
  `BoCpuUnmap` 只打日志后无条件 `return kIOReturnSuccess`（`A650UserClient.cpp:532-540`）——**连 token 都不校验**。
- `code_fact`：`clientClose()` 在 `terminate()` **之前**就 `gArena.ReleaseAllFor(pid_)`（`A650UserClient.cpp:193`），
  `free()` 再兜一次（`:203`）。`ReleaseAllFor` 逐条 `Free()`（`A650BoArena.cpp:212-228` → `:220`）。
- `code_fact`（用户侧真实行为）：客户端关连接时**不会**逐个 unmap BO——`dw_close_connection` 只 unmap 状态页
  然后 `IOServiceClose`（`tu_knl_darwin.cc:424-440`）；`darwin_device_finish` 在 `dw_close_connection()`
  （`:2413`）之后只 `free(retire->entries)/free(retire->cache)`（`:2425-2429`），**BO 数组里的 mapping/token 被整片丢弃**，
  注释自己写着 "Never return ranges here"（`:2416-2417`）。
  正常 retire 路径才会先 `IOConnectUnmapMemory64` 再 `BoFree`（`tu_knl_darwin.cc:739-751`）。
- `code_fact`（XNU 侧）：`IOConnectUnmapMemory64` 之所以能拆掉一个已建立的映射，是因为它会**再次**调用
  `clientMemoryForType` 拿到同一个 descriptor（`IOUserClient.cpp:4829`）→ `createMappingInTask(kIOMapReference)`（`:4835`）
  → `map->userClientUnmap()`；而这一步在我们驱动里**永远走不通**：`Free` 已把 Entry 清空（`A650BoArena.cpp:249`），
  `HandleForToken` 从此查不到 token（`:101-110`）→ `clientMemoryForType` 返回 BadArgument（`A650UserClient.cpp:148-152`）
  → 内核**无法**再拆那个映射。我们的驱动全树没有任何一处调用 `removeMappingForDescriptor`
  （`grep removeMappingForDescriptor` 在 `package/` 下 0 命中；XNU 的实现在 `IOUserClient.cpp:4781-4806`）。
- `inference`：于是 `IOServiceClose` 之后，进程里仍装着指向已 `IOFreeContiguous` 页面的 PTE；
  那些物理页会被内核重新分配（下一次 `IOMallocContiguous`/任意 zone），而进程还活着并继续通过这些 PTE 读写
  → 内核内存被用户态任意读写；反过来 GPU 若还有残留 PTE/在途 IB 也会写进复用后的页。这是"内核崩在别处"的典型形态。
  **具体是 pmap 断言还是随机踩内存，未确认**——需要 XNU `pmap` 对 io-mapping 的销毁路径证据（本次未走那条代码路径）。

**触发需要客户端做什么**（任一即可）：
1. `BoCpuMap` → `IOConnectMapMemory64` 之后**不 unmap** 就 `IOServiceClose`（或进程内 `VkDevice` 销毁、或崩溃退出前的正常 teardown）；
2. 任何在 `BoFree` 之后才 unmap 的客户端（此时 `clientMemoryForType` 已查不到 BO，unmap 直接失败）。

**为什么这条最像「OPEN #5 之后输出中断」**（`inference`，但链条完整）：
8 次 `BoAlloc→BoMap→BoCpuMap` 正是"已建立 8 个用户 CPU 映射"的状态；
若随后设备创建失败/析构 → `dw_close_connection` → 我们的 `clientClose` → `ReleaseAllFor` 一次性放开这 8 个 BO 的物理页，
而 8 个用户 PTE 还活着。**这是本路径上唯一一条"零额外条件、正常调用序列就会踩"的 UAF。**

---

### F2 · P0 · handle/token 没有归属校验，token 只是 `slot+1`（无代际、可枚举）

**崩溃/挂死点**：`A650BoArena.cpp:101-110`（按 token 全局搜）、`:298-314`（`Descriptor`）、`:230-254`（`Free`）。

- `code_fact`：`token = slot + 1`（`A650BoArena.cpp:65`），**不含 generation**（handle 有，token 没有，`:19-24`）。
  取值恒在 `1..128`，是稠密的可枚举空间。
- `code_fact`：`HandleForToken` 只比 `entries_[i].token`（`:104-108`），**不比对 `owner_pid`**；
  `Descriptor/Lookup/CpuToken/Free/Map/SetMetadata/GetMetadata` 全部只比对 handle，也都不比对 `owner_pid`
  （`:230-254`、`:256-266`、`:268-277`、`:298-314`、`:128-186`、`:317-320` 起）。
- `code_fact`：`clientMemoryForType(type,...)` 把客户端给的任意 `type` 直接当 token 用（`A650UserClient.cpp:148-152`）；
  `BoFree`/`BoCpuMap`/`BoMap`/`SetMetadata` 直接把客户端给的 handle 送进 arena（`:390`、`:522-524`、`:381-383`、`:477`）。
- `code_fact`：`MakeUserClient` 对**非** `0x4147` 的 type 一律授予完整 client（`A650Publish.cpp:146-156` 的门只拦 `0x4147`）；
  客户端自己就支持用 type 0 打开（`tu_knl_darwin.cc:257-259` 注释 "the unsandboxed direct form"，
  `:264-266` 取 `TU_DARWIN_OPEN_TYPE`）。

**触发需要客户端做什么**：
1. 另一条连接（同进程 type≠0x4147 的 client，或另一个被放行的进程）遍历 `IOConnectMapMemory64(conn, token)` 的 `token=1..128`
   → 把别人 BO 的**物理页映到自己地址空间**（`A650UserClient.cpp:148-152` + `A650BoArena.cpp:298-314`）；
2. 或者直接 `BoFree(猜到的 handle)`（`handle = (gen<<32)|(slot+1)`，首次 gen=0 → handle 就是 `1..128`，同样可枚举）
   → 把别人正在用的 BO 摘映射+放物理页，配合 F1 直接构成 UAF。
- `inference`：fl03 那种"8 个客户端串行/并发"的现场，这是**跨进程**的任意物理页读写原语，不只是 DoS。

---

### F3 · P0 · 全局 arena / 页表**零锁**，而 XNU 只对"同一连接"加读锁 → 同一连接内也会并发

**崩溃/挂死点**：`A650BoArena.cpp:233-251`（两条线程同时命中同一 handle → 双重释放 `e.raw`）。

- `code_fact`：`A650BoArena` 与 `A650SmmuPageTable` 全部方法都没有锁/原子（`A650BoArena.cpp` 全文、`A650SmmuPageTable.cpp` 全文；
  `live_`/`entries_[]`/`generations_[]`/`l2_count_`/`l3_count_`/`pool_used_` 都是普通成员）。
- `code_fact`（XNU）：`callExternalMethod` 默认只取**共享读锁**
  （`IOUserClient.cpp:6467` 的 `ipcEnter(defaultLocking ? (singleThread ? kIPCLockWrite : kIPCLockRead) : kIPCLockNone)`），
  而 `defaultLocking=true`、`defaultLockingSingleThreadExternalMethod=false` 是"没设这三个属性、kext 也不依赖 IOSurface"
  时的默认值（`IOUserClient.cpp:4470-4505`）——我们的 `AGXDeviceUserClient` 没设这些属性（`AGXDeviceUserClient.h` 全文）。
  ⇒ **同一条连接上的两个线程可以同时进入 `runInner`**。只有 `clientClose`（`:4615-4617`）和 map/unmap（`:4715`、`:4828`）取写锁。
- `code_fact`（客户端不像会自己串行化）：`dw_call` 里没有任何互斥（`tu_knl_darwin.cc:219-239`）。

**两条具体机制**：
1. **双重释放**：线程 A 在 `:235` 命中 handle、走到 `:243` 释放 `e.raw`，线程 B 在 A 执行 `:249`（`e = Entry{}`）之前同样通过 `:235`
   → 两次 `IOFreeContiguous(e.raw)`（`:243`）、两次 `IOMemoryMap::release()`（`:238`）、两次 descriptor release（`:239-242`）
   → zone 双重释放 / 引用计数下溢 → 内核 panic。窗口横跨 SMMU 寄存器写与日志，很宽。
2. **释放后写回**：线程 B 的 `Map` 已过 `:158` 的 handle 判定，A 的 `Free` 把 Entry 清零并放掉物理页，
   B 继续用 `e.pa`/`e.bytes`（`:167`）映射已释放的页，并在 `:179` 把 `e.iova` 写进一个 `handle==0` 的空 Entry
   → 留下一条**永远无法 unmap** 的 PTE（`Free` 只在 `e.iova` 非 0 时摘映射，但那条 Entry 的 handle 已是 0，
   且该 slot 随后会被 `Alloc` 复用覆盖，`A650BoArena.cpp:41-45`）。

**触发需要客户端做什么**：同一连接两个线程同时 `BoAlloc/BoMap/BoFree`（恶意客户端两行代码）；
或 F2 里的第二条连接（非 0x4147 / 另一进程）与插件连接并发操作同一批 handle。

---

### F4 · P1 · BO 归属按 **pid** 而不是按连接，关掉任一连接就清空同进程其它连接的 BO

**崩溃/挂死点**：`A650BoArena.cpp:212-228` + `A650UserClient.cpp:193`/`:203`。

- `code_fact`：`SetOwner(handle, pid_)`（`A650UserClient.cpp:346`），`pid_ = task_pid(owningTask)`（`:65`），
  `ReleaseAllFor(pid_)` 按 pid 扫全表（`A650BoArena.cpp:216-222`）。
- `code_fact`：同一进程可以同时持有 **两条** 连接：`0x4147` 一条 + 任意非 `0x4147` type 任意多条
  （`A650Publish.cpp:146-156` 的门只对 `0x4147` 生效）。客户端支持 type 0（`tu_knl_darwin.cc:257-266`）。
- `inference`：于是"打点/探测"那种非 0x4147 连接一关闭，就把同进程插件连接正在用的 8 个 BO 一并 `Free` 掉
  ——插件侧后续 `BoMap`/`Submit` 全部 BadArgument（`A650UserClient.cpp:383`、`:421`），
  而它手里的用户 PTE 立刻变成 F1 的悬垂态。

**触发需要客户端做什么**：同进程开两条连接，关掉非 0x4147 那条（或让非 0x4147 那条被 `IOServiceOpen` 失败路径回收）。

---

### F5 · P1 · 页表 `Map` 中途失败留下已写 PTE；`BoMap` 又把所有失败折叠成 BadArgument，客户端随后 BoFree → 永久脏 PTE

**崩溃/挂死点**：`A650SmmuPageTable.cpp:186-188`（循环内 `return`）、配合 `A650BoArena.cpp:167-177`（失败时不设 `e.iova`）。

- `code_fact`：`Map` 按页循环，`GetL3()` 失败即 `return Result::MemoryFailed`（`:187`），
  **此前已写入的叶子不会被回滚**（`:188` 是唯一的写点）；`A650BoArena::Map` 拿到非 Ok 直接 `return r`（`:176`），
  **不设 `e.iova`**（`:179` 在成功分支）。
- `code_fact`：`Free` 只在 `e.iova` 非 0 时摘映射（`A650BoArena.cpp:236`）⇒ 那些残留叶子**永远不会被清**，
  而物理页照旧 `IOFreeContiguous`（`:243`）→ SMMU 页表里留下"指向已释放物理页"的有效叶子（GPU 侧 UAF）。
- `code_fact`：`BoMap` 把 arena 的任何失败统一回 `kIOReturnBadArgument`（`A650UserClient.cpp:383`，`MemoryFailed/SmmuFailed` 全被吞）；
  客户端在 BoMap 失败时会**立即 BoFree 清理**（`tu_knl_darwin.cc:1062-1063`）——正好走进上面这条"永不回滚"的路。
- 可达性：触发点是 `GetL3` 返回 nullptr。两条路径：L3 槽耗尽（`kL3Slots=96`，`A650SmmuPageTable.h:70`）
  或页表池耗尽（`kPoolTables=105`，`:72`；`pool_used_` 只增不减，`:56`）。
  按当前 iova 布局静态核算：启动期 icache 占 8 个 L3 key（iova `0x4000`，`Bytes=0xFFC000`，`A650Memory.cpp:23,30`）、
  CP 4 个（`0x61000000/0x62000000/0x63000000/0x64000000`，`A650Layout.h:33-40`）、GMU 1 个（`0x60000000`，`A650Memory.cpp:31-33`），
  BO 窗口最多 64 个（`0x70000000..0x78000000`，`A650BoArena.h:32-33`）⇒ 合计 ≤77 ≤ 96、表数 ≤80 ≤105。
  **所以按当前常量"槽位耗尽"实际上打不到**——`inference`：这条缺陷目前是**潜在**的，一旦有人改窗口/常量或加映射就会变成现实。
  `Flush()` 恒 Ok（`A650SmmuPageTable.cpp:80-85`）也意味着没有任何一条错误路径能在这里被提前发现。

---

### F6 · P1 · 同一 iova 没有占用检查（页表盲写），而**所有客户端拿到的 `va_start` 相同**

**崩溃/挂死点**：`A650SmmuPageTable.cpp:188`（`l3->virt[...] = ...` 无条件覆盖）+ `A650BoArena.cpp:156-184`（只查本 Entry）。

- `code_fact`：`A650BoArena::Map` 只检查"这个 BO 自己是否已映射"（`:159-164`），**不扫描其它 Entry 的 iova 区间是否重叠**；
  页表侧直接覆写叶子（`A650SmmuPageTable.cpp:188`）。
- `code_fact`：`gInfo.info.va_start` 对所有客户端都是同一个常量 `0x70000000`（`A650Publish.cpp:545`，`A650BoArena.h:32`），
  客户端从 `va_start` 开始分配 iova（`tu_knl_darwin.cc:703-706`）。
- `inference`：两条连接各自从 `0x70000000` 起映射 → 后者的 PTE 覆盖前者；前者仍认为自己的 BO 在映射中（`e.iova` 非 0）。
  随后任一 `Free` 会 `Unmap` 整段（`A650BoArena.cpp:236`，页表 `Unmap` 把该段叶子清零 `A650SmmuPageTable.cpp:203`），
  把**别人的活映射**一起抹掉 → 在途 IB 读到全 0/unmapped → CP abort / GPU 挂死（`A650Smmu.cpp:379-387` 注释自述
  "整条 AHB 挂住"/"总线挂住、整机重启"）。

**触发需要客户端做什么**：两条连接（F2/F4 任一方式）同时持有 BO 并按 ABI 从 `va_start` 起映射；或单连接内两次 `BoMap` 到重叠 iova。

---

### F7 · P1 · 已 `BoFree` 的 BO 再也拆不掉用户映射 → 客户端必然 `vk_device_set_lost`

**崩溃/挂死点**：`A650UserClient.cpp:148-152`（`clientMemoryForType` 查不到 BO 时回 BadArgument）。

- `code_fact`：XNU 的 unmap 依赖"同一 descriptor"（`IOUserClient.cpp:4829,4835`）；
  `Free` 清空 Entry 后 token 反查失败（`A650BoArena.cpp:249`、`:104-108`）→ `clientMemoryForType` 回 BadArgument
  → `is_io_connect_unmap_memory_from_task` 返回错误。
- `code_fact`：客户端把 unmap 失败当致命：`tu_knl_darwin.cc:739-741` → `vk_device_set_lost("deferred CPU unmap failed")`。
- `code_fact`：`BoCpuUnmap` 自身恒成功（`A650UserClient.cpp:539`），所以客户端拿不到任何"时序错了"的信号，
  租约账目与内核实际状态**永久不一致**（参考实现在 `NativeAdrenoUserClient.cpp:608-609` 校验 token 并回 Busy）。
- `inference`：这条把 F1 的窗口"锁死"——一旦顺序错（先 Free 后 unmap），既拆不掉 PTE，又直接判设备丢失，
  表现为"能建管线但永不 Submit/黑屏"，而不是崩机。

---

### F8 · P1 · `Submit` 对"未映射 BO"的校验退化：`iova=0` 被当成合法基址

**崩溃/挂死点**：`A650UserClient.cpp:418-428`。

- `code_fact`：`Lookup` 对未映射 BO 也成功，`iova` 返回 0（`A650BoArena.cpp:66` 初始化为 0、`:261` 原样返回）。
  `mapped = 0` 时 `start < mapped` 不可能成立，`start - mapped = start`，
  于是只要 `start <= bo_bytes` 就通过（`:425-426`），`vas[i] = start`（`:427`）被送进 `SubmitIbs`。
- `inference`：客户端可以让 CP 去取 **GPU VA ∈ [0, BO 大小)**（窗口外、SMMU 必 fault）的 IB。
  后果是 CP translation/permission fault；是否升级成总线挂死 **未确认**
  （需 CP 侧 `cp_int`/`FSR` 现场；`A650Smmu.cpp:379-387` 注释记录了同型"总线挂住"）。
  至少它使"Submit 只能访问我们映射过的 BO"这条安全约束（`:411` 注释）不成立。

**触发需要客户端做什么**：`BoAlloc` 后**不做** `BoMap`，直接 `Submit{buffers[0]={handle, iova=0, bytes<=bo_bytes}}`。

---

### F9 · P2 · 被拒的第二条插件连接：对象已 `attach+start` 才拒绝，`release()` 回收不掉 → 泄漏；将来 `free()` 还会按（可能被复用的）pid 清 BO

**崩溃/挂死点**：`A650Publish.cpp:139-145`（失败/拒绝路径）与 `:146-156`（Busy 路径）。

- `code_fact`：`initWithTask → attach → start` 全在 gate **之前**执行（`:139-140`），拒绝时只 `client->release()`（`:141`、`:149`）。
- `code_fact`：`attach` 会把对象挂进 provider 的 registry 子集合
  （`IORegistryEntry.cpp:2077-2107` `attachToParent` → `makeLink` → `parent->getChildSetReference` + `links->setObject(to)`），
  而 `OSArray::setObject` 对成员 `OSRetain`（`OSArray.cpp:279` `array[index].reset(anObject, OSRetain)`）。
  ⇒ `release()` 之后引用计数仍 ≥1，对象**不会**被析构，也不会有 `detach`。
- `inference`：每次拒绝都留下一个已 `start()`、已注册、`live_=true` 的 `AGXDeviceUserClient` 孤儿
  （`AGXDeviceUserClient.h` 无 detach 逻辑；`A650Publish.cpp` 无 detach 调用）。
  它在 provider 释放时才会走 `free()`（`A650UserClient.cpp:199-205`），届时对 `pid_` 做 `ReleaseAllFor`
  ——若该 pid 已被回收复用，会去清一个**不相干进程**的 BO。
  `IOService::free` 本身不 detach（`IOService.cpp:821-873` 全文无 detach）。
  "拒绝后是否真的泄漏一个 registry 成员" **未确认**到运行时（需要真机 `ioreg` 计数或 refcount 证据）。

**触发需要客户端做什么**：第二条 `0x4147` 的 `IOServiceOpen`（真机日志里就是 `OPEN #2..#5`）。

---

### F10 · P2 · 返回值谎报：内部已失败却回成功 / 把所有失败折叠成同一个码

| 位置 | 事实（code_fact） | 后果 |
|---|---|---|
| `A650UserClient.cpp:383` | `BoMap` 把 `Argument/MemoryFailed/SmmuFailed` 全回 `BadArgument` | 现场无法区分"句柄错""页表满""SMMU 没起" |
| `A650UserClient.cpp:345` | `BoAlloc` 把所有失败回 `NoMemory` | 与"槽位耗尽"不可区分（`A650BoArena.cpp:45`） |
| `A650UserClient.cpp:539` | `BoCpuUnmap` 恒 `Success`，不校验 token | 见 F7 |
| `A650Publish.cpp:503-505` | `gArena.Init` 失败**只打日志**，`PublishAccelerator` 仍回 `Ok` | arena 未就绪时 Query 正常、BoAlloc 全 NoMemory，无任何"未就绪"信号 |
| `A650UserClient.cpp:193`、`:203` | `ReleaseAllFor` 的返回值被丢弃 | 回收失败无痕 |

---

### F11 · P2 · 队列是全局表，任何客户端可关掉别人的队列

- `code_fact`：`gQueues[8]/gNextQueue` 是全局（`A650UserClient.cpp:229-230`）；
  `CreateQueue` 占任意空槽（`:496-503`），`CloseQueue` 按 id 清槽、不检查归属（`:507-514`）。
- `inference`：连接 B `CloseQueue(A 的 id)` → A 之后的 `Submit{queue=id}` 在 `:399-400` 被判 BadArgument
  → 客户端 `vk_device_set_lost`（`tu_knl_darwin.cc:2227-2228`）。

---

### F12 · P3 · 每次映射都往**活页表**写一个哨兵：`root[0x1fe]`

- `code_fact`：`A650Smmu.cpp:149` `if (UINT64 *r = vm_.Root()) r[0x1fe] = 0xA5A5A5A500000000ull | (UINT64)iova;`
  ——这是调试探针（`A650Smmu::Describe` 在 `:310-315` 回读它），却留在生产路径上，每次 `Map` 都写。
- `code_fact`：该值是无效描述符（bits[1:0]=0），覆盖的是 L1 索引 510（iova `0x7F80000000` 段），
  当前所有映射都在 L1[0]/L1[1]（`A650BoArena.h:32`、`A650Layout.h:33-40`、`A650Memory.cpp:30-33`）。
- `inference`：目前不会崩（无效描述符只会让该段 fault），但这是"对硬件正在走的表做无保护写"，
  一旦有人把某个缓冲放到 `<0x80000000` 之外就会命中；属应删的诊断残留。

---

### F13 · P3 · 对齐/长度 ABI 未兑现

- `code_fact`：`align_log2` 只校验 12..24（`A650BoArena.cpp:39`），**从不实施**；实际恒按 `0x4000` 对齐（`:15`、`:47`、`:52`）。
- `code_fact`：`size` 未校验 4 KiB 整数倍（ABI 注释要求，`A650Abi.h` `BoAlloc.bytes`），`AlignUp` 静默上取整（`:47`）；
  `BoCpuMapReply.bytes` 回的是**上取整后**的长度（`A650UserClient.cpp:526` 取自 `Lookup` 的 `entries_[i].bytes`，即 `:68` 的 `bytes`）。
- `inference`：客户端按回复的长度映射，会比自己申请的多映射 ≤16 KiB（不越界，但把"我申请了多大"的契约打破）。

---

### F14 · P3 · fence 32 位截断 / 全局 seq 回绕

- `code_fact`：`WaitFence` 用 `(UINT32)in->fence`（`A650UserClient.cpp:442`）、`Submit` 的 `wait_fence` 同样（`:405`），
  而 ABI 里是 `UINT64`（`A650Abi.h` `WaitFence.fence`）。
- `code_fact`：`gFenceSeq` 是 `UINT32`，`++gFenceSeq` 无回绕保护（`:430`）；`SubmitReply.fence` 注释要求非零（`A650Abi.h`）。
- `inference`：只有 2^32 次提交后才出错，属长期隐患。

---

### F15 · P3 · 死代码 / 不可达的错误处理

- `code_fact`：`A650BoArena::Unmap`（`:188-202`）**无任何调用者**（`grep` 全树只有定义与声明，`A650BoArena.h:53`）；
  也就是说 ABI 层面没有"只摘映射不释放 BO"的能力。
- `code_fact`：`A650SmmuPageTable::Flush()` 恒 `return Result::Ok`（`:80-85`），
  所以 `A650Smmu.cpp:158-159`（`flushed != Ok`）与 `InitContext` 里的同名检查都是不可达分支。
- `code_fact`：`A650BoArena.cpp` 的 `MakeHandle` 标着 `[[maybe_unused]]`（`:20`）但确实在用（`:64`），仅噪声。

---

## ② 必须用真机验证的清单（可判读的日志判据）

日志可用性前提：`bo/smmu/life/publish` 这些行**不节流**，只有 `enter/exit` 逐调用日志受 `dagu-gpu-verbose=1` 控制
（`A650UserClient.cpp:35-41`、`:243-247`）。msgbuf 只有约 95 s 窗口（同处注释），**必须在 `OPEN #5` 之后立刻抓**。

| # | 判据（在 `OPEN #5` 之后的时间窗内 grep） | 命中说明 |
|---|---|---|
| J1 | 存在 `life: CLOSE how=clientClose` 行，但**没有**紧随其后的 `bo: clientClose pid=N released K BO(s)` 行；也没有 `life: clientClose #M` 行 | 崩在 `ReleaseAllFor → Free` 内部，即 `A650BoArena.cpp:236-243`（`smmu_->Unmap` / `IOMemoryMap::release` / `IOFreeContiguous`）→ **F1/F3**。注意 `clientClose` 的三条日志顺序是固定的：`CLOSE`(`:188`) → `released`(`A650BoArena.cpp:224`) → `clientClose #`(`:195`)，缺哪条就定位到哪一段 |
| J2 | `CLOSE` 行的 `methods=[...]` 里含 `BoCpuMap`，但整窗内 `bo: free handle=` 出现 **0 次**，而 `released K` 里 `K≥1` | 客户端关连接时 8 个 BO 的 CPU 映射仍然存活、由内核统一回收 → **F1 命中**（`Free` 跳过 unmap 就是因为 Entry 已清空/从未 unmap，见 F7） |
| J3 | 同一 handle 出现**两条** `bo: free handle=0x...`（或一条 `bo: map handle=0x...` 与一条 `bo: free` 交错出现后紧接 panic） | `Free` 无锁双释放 → **F3**（`A650BoArena.cpp:233-251`）。若同时能看到 `bo: alloc ... live=N` 与 `free` 计数不符，也归这条 |
| J4 | 出现 `publish: clientMemoryForType <n>: no such BO`（`A650UserClient.cpp:150`） | 有人在 BO 释放后才 unmap：客户端随即 `vk_device_set_lost`（`tu_knl_darwin.cc:739-741`）→ **F7 + F1** |
| J5 | 出现 `map refused by smmu (r=..)`（`A650BoArena.cpp:171`）或 `GetL3 slots exhausted` / `GetL3 alloc failed`（`A650SmmuPageTable.cpp:151,165`）或 `page table Map refused`（`:177`） | **F5**（残留 PTE + 永不回滚）；若紧接着出现 `bo: free handle=`，则脏 PTE 已指向已释放物理页，可直接解释后续 GPU abort/挂死 |
| J6（辅助） | `publish: refusing a second plugin client (pid=..)`（`A650Publish.cpp:150`）与 `life: ATTEMPT#n` 的差值 ≥2，且之后没有对应的 `CLOSE` | **F9**（孤儿 client 泄漏）；若这些 pid 后续换了个进程复用，则 `free()` 的 `ReleaseAllFor` 会去清别人的 BO |

---

## ③ 已被排除（检查过、确认安全或有界；行号可直接复用，勿重复审计）

1. **`HandleSlot` 越界索引（旧 GAP-01/P0）已修复**：`Map` 先按**完整 64 位** handle 线性查表再索引
   （`A650BoArena.cpp:140-145`），`HandleSlot` 仅出现在宏里且带 `< kMaxBo` 守卫（`:121-122`）。
   其余 `Lookup/Free/Unmap/CpuToken/Descriptor/SetOwner/ReleaseAllFor` 同样只做整值比较（`:233-235`、`:259-260`、`:271-272`、`:301-303`、`:207-208`、`:216-218`）。
2. **`iova + bytes` 回绕已消除**：窗口判定用减法（`A650BoArena.cpp:149-152`），`bo_bytes > WindowBytes() - window_offset` 不会绕回。
3. **隧道 8 字节解包不越界**：`structureInputSize >= 8` 先判（`A650UserClient.cpp:307`），再 `-8`（`:314`），无下溢；
   指针只是同缓冲 +8（`:313`）；`depth` 递增后 `!depth` 为假，**不可能递归**（`:307`、`:315`）。
4. **栈用量安全（逐个算过）**：`DAGU_ABI_OUT` 的按值结构体最大是 `abi::Metadata`=80 B（`A650UserClient.cpp:482`，`A650Abi.h` `static_assert(sizeof(Metadata)==80)`）；
   其余 `Params`24/`DeviceInfo`64/`SubmitReply`8/`Status`16/`BoCpuMapReply`16/`QueueReply`8/`BoAllocReply`8/`BoMapReply`8/Timestamp 8；
   `SetMetadata` 的 `char text[65]`（`:471`）与 `externalMethod` 的 `char dump[96]`（`:578`）都是有界数组；
   最大单项是 `Submit` 的 `vas[128]`+`lens[128]`=1536 B（`:408-409`）；
   隧道拷贝 `IOExternalMethodArguments shifted`（`:312`）约 200 B。**最坏链 ≈1.9 KiB**，远小于 16 KiB。
   历史 panic 的成因（把 3104 B 的 Submit 记录拷栈）已由 `DAGU_ABI_IN` 只取指针（`:213-219`）消除。
5. **`BuildMethodSet` 不会溢出**：`set[192]`/`prev[192]`（`A650UserClient.cpp:272`、`:75`）写入受 `cap` 全程约束（`A650Diag.cpp:68-84`，
   每步都查 `at + 1 < cap`，收尾 `out[at-1]=0`）。
6. **`snprintf(dump,...)` 有界**：8×`%08x`+7 空格=71 字符 < 96（`A650UserClient.cpp:578-581`）；且 `inPtr[i]` 只在 `i < structureInputSize/4` 时读（`:574-581`）。
7. **同连接内 "clientClose 撞 in-flight 方法" 不成立**：XNU 对 `clientClose` 取写锁（`IOUserClient.cpp:4615-4617`），
   map/unmap 也取写锁（`:4715`、`:4828`），而 externalMethod 取读锁（`:6467`）——写锁会排空读锁。
   **但跨连接没有任何保护**（这是 F3 的范围，别再按"同连接竞态"重复排队）。
8. **`clientMemoryForType` 的 `md->retain()` 是必需的、没有多放**：XNU 在 `createMappingInTask` 之后会 `memory->release()`
   （`IOUserClient.cpp:2050-2051`），而 arena 那份 `+1` 留在 `e.descriptor` 里（`A650BoArena.cpp:304-309`），
   `Free` 时才放（`:239-242`）。引用计数是平衡的。
9. **`ReleaseAllFor` 不会重入 `clientMemoryForType`**：`ReleaseAllFor → Free` 只 release `e.map`（`IODeviceMemory` 的映射，`A650BoArena.cpp:59`）
   与 `e.descriptor`，不经过 `IOUserClient`；XNU 只在 map/unmap 两个 MIG 入口调 `clientMemoryForType`（`IOUserClient.cpp:2043`、`:4829`）。
10. **页表池/槽位预算够用**：最坏 77 个 L3 key、80 张表，`kL3Slots=96`、`kL2Slots=8`、`kPoolTables=105`（`A650SmmuPageTable.h:66-73`）；
    `GetL2` 的越界守卫在 `:138`，`GetL3` 在 `:148`；`AllocTable` 的 `posix_memalign` 分支仅 host（`:60-65`）。
11. **`A650Vm`/`A650SmmuPageTable` 不会被复制**（因而池不会被双重释放）：SMMU 是堆对象，`GpuSmmu *smmu_`（`include/GpuDevice.h:48`，`A650Board.cpp:36`），
    `A650Vm pt_{}` 只作为 `A650Smmu` 的成员（`A650Vm.h:49`、`A650Smmu.h:53`）；`Free()` 自身幂等（`pool_map_/pool_raw_` 置空，`A650SmmuPageTable.cpp:214-220`）。
12. **`align_log2`/`size` 的**越界**校验在**：`size > 1<<28` 拒绝、`align_log2 ∉ [12,24]` 拒绝、`size==0` 拒绝（`A650BoArena.cpp:37-39`）；
    `(BYTES)` 是 `size_t`（`package/common/types.h:58`），**不是 32 位**，不存在长度截断。
13. **`SetMetadata/GetMetadata` 边界**：`bytes ≤ 64` 在分派与 arena 双侧都查（`A650UserClient.cpp:466`、`:483`、`A650BoArena.cpp:319-320`），
    拷贝量取 `min(capacity, metadata_bytes)`（`:337-340` 一带），`metadata[64]` 不会被写越界。
14. **`BoAlloc` 不会覆盖活槽**：槽满时明确 `MemoryFailed`（`A650BoArena.cpp:41-45`），不做环形复用。
15. **`Free` 的"clientClose + free 双调用"在串行下幂等**（Entry 已清零，第二次查不到 handle，`:233-235`）；
    **只在并发下不安全**（见 F3）。
16. **`gInfo` 发布顺序**：`gInfo.params/info` 在 `registerService()`（`A650Publish.cpp:559`）之前写完（`:507-557`），
    `Query/GetDeviceInfo` 读到的是完整值（`:321-337`）。注意 AGXAccelerator 实例更早注册（`:358-368`），
    但那个窗口只有内核线程，用户态不可能已 open——**已排除**，仅记录。

---

## 附：本报告**未确认**项（需要什么证据）

1. `IOFreeContiguous` 释放仍被用户 io-mapping 引用的物理页，究竟表现为 pmap 断言还是静默踩内存
   —— 需读 XNU `pmap`/`IOMemoryDescriptor` 的 io-mapping 拆除路径（本次只确认了"能拆的路径走 clientMemoryForType"这一条）。
2. `F8` 的 CP translation fault 是否升级成总线挂死/整机重启 —— 需真机 `CP_INT`/`CB0_FSR`/`FAR`。
3. `F9` 里被拒 client 是否真的常驻 registry —— 需真机 `ioreg -l` 计数或 `IOService::start` 的引用计数实证。
4. `F5` 的残留 PTE 在当前常量下是否可达 —— 静态核算为**不可达**（≤77 vs 96），故列为潜在缺陷。
