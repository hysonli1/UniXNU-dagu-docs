# 设备创建期「BO 分配/映射」崩溃路径 · 逐行审计

> 审计对象（当前工作树，2026-12-04）：`package/Gpu/service/A650BoArena.cpp`、`A650BoArena.h`、
> `package/Gpu/smmu/A650SmmuPageTable.cpp` / `.h`、`package/Gpu/smmu/A650Smmu.cpp`、
> `package/Gpu/service/A650UserClient.cpp`、`package/BootLog.cpp`、`package/NativeUfs-dagu/NativeUfs.cpp`。
> 跨仓只读证据：`out/feeds/xnu-b7545ced/iokit/Kernel/IOUserClient.cpp`、`osfmk/kern/printf.c`、
> `osfmk/console/video_console.c`、`patches/xnu/dagu-kprintf-release.patch`。
>
> 证据分级：`code_fact` = 我本人读到的行（含行号）；`inference` = 由这些行推出、尚未在真机证实；
> `capture_fact` = 屏幕上出现过、但**没有落盘工件**（性质见 §1）。
> 本报告只读代码，不修改任何被跟踪文件。
>
> 与既有报告的关系：`_work/reports/devcreate-audit.md`（下称 **F 报告**）已审计过同一条路径的
> F1–F15。本报告**不重复**其结论，只做三件事：① 用新证据回答"重复 Map 行"与"handle=0x258"两个疑点；
> ② 补 4 条 F 报告没有的新缺陷（C1、C2、C5、C6）；③ 把 F 报告里**依赖 XNU 行号**的几条重新核过一遍
> （旧行号偏移已在此修正）。

---

## 0. 三句话结论

1. **重复的 `map handle=… blank=…` 行，在代码层面只有一个来源**：`A650BoArena::Map` 的成功打印点
   全树仅一处（`A650BoArena.cpp:397-399`），而 `e.iova` 一旦置上（`:390`）只能在 `Free` 里随
   `e = Entry{}`（`:502`）一起消失、`Unmap`（`:406-420`）**全树无调用者**。所以两行完全相同的成功行
   ⇒ **同一 handle 的两次 `Map` 曾经并存** ⇒ 两个线程同时越过了 `if (e.iova)`（`:365`）——
   这正是 F3（全局 arena 零锁）在日志上的**指纹**，不是日志瑕疵。
2. **`handle=0x258` 在现编码下不可能**，且用屏幕自己的 `token=37` 就能反证：`token = slot+1`
   （`:65`、`:83`），`token=37 ⇒ slot=36 ⇒ handle 低 32 位 = 0x25`；`0x258` 要求 `token=600`。
   `MakeHandle` 的两处调用点（`:61`、`:82`）喂进去的都是 `[0,kMaxBo)` 的数组下标，低 32 位恒 ≤ 0x80。
3. **崩溃前最后 1 秒可见化**：推荐"每事件一块落点"（§6 A 方案，改 `BootLog.cpp` + 3 个调用点，
   每次 ~1 个 4 KiB 块 + 一次 flush），因为只有它能把**最后一条日志**而不是"上一轮快照"留在盘上。

---

## 1. 先把现场证据钉死（这一步决定后面怎么读截图）

### 1.1 `__LINE__` 打的是调用**右括号**那一行，不是格式串那一行 [已实测]

`LOG_S_INFO` 展开到 `DebugUtil.h:74-82`，`__LINE__` 在替换列表里（`:80`）。clang 的语义实测：

```c
#define LOG(fmt, ...) do { printf("%d: " fmt, __LINE__, ##__VA_ARGS__); } while (0)
LOG("multi %d\n",     // ← 宏名在 6 行
    7);               // ← 右括号在 7 行   →  输出 "7: multi 7"
```
（`/tmp/l.c`，`clang -o l l.c && ./l`）

这条规则让屏幕上的四个行号变成了**可用于对齐版本的指纹**。

### 1.2 三处精确对齐、一处对不上

| 屏幕上的行 | 当前树对应位置 | 右括号所在行 | 是否对齐 |
|---|---|---|---|
| `A650BoArena.cpp:93 alloc handle=… live=` | `A650BoArena.cpp:91-93` | **93** | ✅ 逐字符一致 |
| `A650BoArena.cpp:399 map handle=… blank=` | `A650BoArena.cpp:397-399`（单段成功分支） | **399** | ✅ 逐字符一致 |
| `A650UserClient.cpp:177 clientMemoryForType… asked=… cacheMode=… bytes=` | `A650UserClient.cpp:174-177` | **177** | ✅ 逐字符一致 |
| `A650UserClient.cpp:323 runInner() BoCpuMap…` | 当前树 `:528-530` | 530 | ❌ 差 ~200 行 |

- `inference`：`:93` 与 `:399` 同时精确命中，说明部署的 `A650BoArena.cpp` **在 91..399 这一段与当前树
  逐行相同**（中间若有 1 行增删，两处不可能同时对上）。所以本报告对 arena 的定位可直接用。
- `A650UserClient.cpp:323` 对不上（当前 `BoCpuMap` 的日志在 `:528-530`，格式串完全相同、
  `__func__` 也都是 `runInner`）。`inference`：那一行来自更早的构建，或转录时把行号记错了。
  ⇒ **凡涉及 `runInner` 的方法顺序，只能定性（BoCpuMap 确实打了 token/bytes），不能用它的行号定位代码。**

### 1.3 第一行 Map 的尾部字段**不来自** `A650BoArena.cpp`

屏幕第一行是 `map handle=0x258 iova=0x70800000 bytes=0x8000 leaf=0xe43 root_pa=0xd4823000 …`。
`A650BoArena.cpp:397` 的格式串是 `"map handle=0x%llx iova=0x%llx bytes=0x%llx blank=0x%x\n"`——
**没有 `leaf=`，也没有 `root_pa=`**。`leaf=/root_pa=/root[0]=/l1/l2/l3` 是
`A650Smmu.cpp:150-153`（`MapWithBits`，`__func__ = "MapWithBits"`）的字段。

- `code_fact`：一次成功的 `BoMap` 会打**两行**——先 `[I GPU::smmu] … MapWithBits() map iova=… leaf=…`
  （`A650Smmu.cpp:125-128` → `:150-153`），返回后才是 `[I GPU::bo] … Map() map handle=… blank=…`
  （`A650BoArena.cpp:375-376` → `:397-399`）。**顺序是 smmu 在前、bo 在后。**
- `inference`：屏幕第一行把**两行合并**了（还顺手把 sanmu 行挪到了后面）。⇒ 这份捕获的
  **行边界不可信**，只有"字段取值"可用。§2 的结论必须带上这个前提。

### 1.4 因此

下文所有"屏幕上出现了两次同一行"的推理都基于一个**条件事实**：`capture_fact`（用户看到两行）。
第 2 节先按"真的出现两次"回答代码路径，再给出一次就能判死的方法（§2.4）。

---

## 2. 疑点一：同一行 `map handle=… iova=… bytes=… blank=…` 为什么会打印两次

### 2.1 代码事实（三点，缺一不可）

**(a) 成功打印点全树唯一。** `grep -rn "map handle=" package/` 只有
`A650BoArena.cpp:397`（单段）与 `:393`（多段 `extents=` 文案不同）。`Map` 后半段
（`:362-404` 的第二个循环）只有两个出口：`:401`（成功，紧跟打印）与 `:403`（循环走完，**静默** `Argument`）。

**(b) `e.iova` 的置位点唯一。** `A650BoArena.cpp:390` 的 `e.iova = iova;` 是唯一赋值；
`Map` 入口的 `if (e.iova)`（`:365-370`）就是"已映射"闸门。

**(c) `e.iova` 的清零点只有 `Free`。**
- `A650BoArena::Unmap`（`:406-420`）里 `e.iova = 0;`（`:416`）——但**全树无调用者**：
  `grep -rn "gArena.Unmap\|arena.Unmap" package/` = 0 命中（F 报告 F15 已记，本次复核仍为零）。
  ABI 层也没有对应方法（`A650UserClient.cpp:351` 只有 `kMethodBoMap`，`BoCpuUnmap`（`:532`）只打日志）。
- `Free` 在 `:502` 做 `e = Entry{}`，把 `iova` 连同 `handle` 一起清掉；而且它在 `:501` 先把
  `generations_[slot]++` 做掉了 ⇒ 同一个 slot 再被 `Alloc` 时拿到的是**新 handle**，
  不可能再打印出"同一个 handle 的同一个 iova"。

> 也就是说：**串行世界里，同一 handle 的第二条成功 `map` 行是不存在的**（第二条会撞 `:366`
> 打出 `map refused (already mapped at 0x…)`）。

### 2.2 四问逐条判定

#### ① 是否可能同一 handle 被并发调用两次 → **是，且是唯一自洽的解释**

- `code_fact`（我们这边零锁）：`A650BoArena` 与 `A650SmmuPageTable` 全部方法没有任何锁/原子
  ——`grep -rn "IOLock\|IORecursiveLock\|IOCommandGate\|IOSimpleLock\|mutex" package/Gpu/` **0 命中**；
  `entries_[]`（`A650BoArena.h:143`）、`live_`（`:146`）、`l2_count_/l3_count_/pool_used_`
  都是普通成员。
- `code_fact`（XNU 允许并发）：external method 默认只取**读锁**——
  `IOUserClient.cpp:6430`
  `ipcEnter(defaultLocking ? (defaultLockingSingleThreadExternalMethod ? kIPCLockWrite : kIPCLockRead) : kIPCLockNone);`
  而 `defaultLocking=true / defaultLockingSingleThreadExternalMethod=false` 是"kext 没设属性、
  也不依赖 IOSurface"时的默认（`IOUserClient.cpp:4467-4469`）。`AGXDeviceUserClient` 没设这三个属性
  ⇒ **同一条连接上两个线程可以同时进入 `runInner`**。
  （对照：map/unmap 走的是 `kIPCLockWrite`——`IOUserClient.cpp:4678`（`map_memory_into_task`）、
  `:4791`（`unmap_memory_from_task`）——它们会排空所有 external method。）
- `code_fact`（窗口足够宽）：从 `:365` 的检查到 `:390` 的置位之间，依次执行
  `MapUnpriv`→`vm_.Init()`→`vm_.Map()`（按 `bytes/4096` 逐页写 PTE：0x8000 的 BO = 8 次，0x20000 = 32 次）→`Describe()`→root 哨兵写→
  `Flush()`→两次 MMIO（TLBIALL/TLBSYNC，`A650Smmu.cpp:162-169`）→两行日志。
  这是**微秒级、且含 MMIO 读**的窗口，不是几条指令。
- `inference`：两个线程都读 `e.iova == 0` 通过闸门 → 都写 PTE（同值，幂等，硬件无感）→
  都打印同一行 → 都写 `e.iova = iova`（同值）。**日志表现就是"同一行出现两次"，且中间没有 unmap 行。**
- 与屏幕其它字段自洽：两行 `blank=0x0` 完全一致 ⇒ 两次都是同一 `e.pa`（`0x7f240000 & 0xfff = 0`）、
  同一 `bytes`（`e.bytes` 在两次调用之间没变）。并发重入是**唯一能同时满足"同 handle、同 iova、
  同 bytes、同 pa、无 unmap 行"**的机制。

#### ② `e.iova` 是否可能在成功日志之后被清（Unmap 介入）→ **已排除**

要出现"map → unmap → map"的三行，`Unmap` 必须可调用；`A650BoArena::Unmap` 无调用者（§2.1c）。
即使假设它被调用，它也会在 `:414` 打 `unmap handle=…`——两行 map 之间必须有这一行，而屏幕没有。
另外 `Free` + `Alloc` 复用槽位会换 generation（`:501`），handle 必变，不可能打出同一 handle。

#### ③ 日志本身是否可能重复（kprintf 缓冲/并发写）→ **已排除**

- `code_fact`：kprintf 的字符是**同一路拆两个消费者**——`conslog_putc()`（`osfmk/kern/printf.c:854-862`）
  先 `console_write_char(c)`（`:856`）再 `log_putc(c)`（`:860`，进 msgbuf）。两路各自线性追加，
  没有任何"重放/重试"逻辑；并发只会**交错**（A 的半行插进 B 的行里），不会整行复制。
- `code_fact`：`copy_msgbuf()`（`BootLog.cpp:88-101`）从 `msg_bufx` 起、按
  `(x + i) % size` 逐字节读**整个环一圈**——每个环位置只被读一次，因此不可能把同一行写两遍；
  它的问题是**乱的**（读的过程中 writer 还在写，会读到"新内容出现在旧位置"，表现为乱序/丢失），
  不是重复。而且它只影响**落盘**，不影响**屏幕**。
- `inference`：能造成"屏幕重复而盘上不重复"的只有显示层（`video_console` 的 `gc_` 环重绘；
  该板 console 是 fb text console，见 `patches/xnu/dagu-kprintf-release.patch` 给
  `osfmk/console/video_console.c` 加 `gc_enable(TRUE)`）。**这是 §2.4 判据的另一半。**

#### ④ `A650Arena::Map` 里是否有两条打印同一行的路径 → **已排除**

`:396-400` 只有一条 `else` 分支打 `blank=`；`:391-395` 的 `extents=` 文案不同；`:366` 是拒绝分支、
格式不同。`grep` 在 `package/` 全树对 `"map handle="` 仅 1 处（§2.1a）。

### 2.3 疑点一结论

> **若屏幕上确实出现两行完全相同的 `map handle=… blank=…`，代码层面唯一的解释是：同一 handle
> 的两次 `Map` 并存过，即两个线程同时越过了 `A650BoArena.cpp:365` 的 `if (e.iova)`。**
> 单次 `Map` 只会打一行（`:397-399`）；串行第二次会被 `:366-369` 拒成 `already mapped`；
> `Unmap` 是死代码（`:406-420` 无调用者）；`Free` 会换 generation（`:501`）使 handle 失效；
> kprintf/msgbuf 没有重放路径（`printf.c:854-862`、`BootLog.cpp:88-101`）。

这条的重要性不在"多打一行"（幂等 PTE 写 + 幂等 `e.iova`，硬件无感），而在于它**证明了这条路径上
确实存在并发**——同一个锁缺失同时保护着 `Free`（`:473-507`）和 `Alloc`（`:41-45`/`:81-90`），
那两处的并发窗口是**双重释放/双重 IOFreeContiguous**（F3）和**槽位撞车**（本报告 C2）。

### 2.4 一次就能判死的判据（不用刷机，用已有工件）

从那一次启动的**落盘**日志（`gen/bootlog/*/msgbuf.txt` 或 `log.bin` 解码）里数：

| 盘上出现次数 | 结论 | 归到哪 |
|---|---|---|
| `map handle=0x25 iova=0x70805000` **2 次** | 真重入，且发生在同一毫秒级窗口 | **F3**（本报告 §2.3） |
| 只有 **1 次**（而屏幕 2 次） | 显示层重复（`gc_` 环重绘）；日志本身干净 | 显示，非崩溃路径 |
| **0 次**（屏幕有、盘上连第一行都没有） | 该窗口根本没落盘——落到 §6 的问题上 | 见 §6 |

配套看：该窗口里 `bo: free handle=0x25` 是否出现在两条 map 之间（若有，说明是"map→free→新 BO 复用
同一 handle"——但 §2.1c 已证明不可能，因为 generation 会变，所以出现即说明 `generations_` 被并发踩了，
是更强的 F3 证据）。

### 2.5 顺带：屏幕证据已经落在"两行连续 map 之间没有任何 `[I GPU::smmu]` 行"上

按 §1.3，每次成功 `BoMap` 必先打一行 `[I GPU::smmu] … MapWithBits() map iova=… leaf=…`。
捕获里第二、三行（`handle=0x25` 的那两行）**都没有配对的 smmu 行**。两种读法：
(a) 转录时删掉了"重复"的 smmu 行（人在压缩日志时最常干的事）；(b) 那两行本来就不成对。
无论哪种，都再次说明**行边界不可信**，只有"字段+次数"可信。

---

## 3. 疑点二：`handle=0x258` 是否可能是真实值

### 3.1 编码与全部用法 [code_fact]

```
A650BoArena.cpp:20-23   MakeHandle(slot, gen) = ((UINT64)gen << 32) | (UINT64)(slot + 1)
A650BoArena.cpp:24      HandleSlot(h)       = (UINT32)(h & 0xffffffff) - 1
A650BoArena.h:30        kMaxBo = 128          // 一个客户端可同时持有的 BO 数
A650BoArena.h:143-144   Entry entries_[kMaxBo];  UINT32 generations_[kMaxBo];
```

`MakeHandle` 的**全部调用点只有两处**，喂进去的都是 `entries_` 的数组下标：

| 行 | 路径 | slot 来源 |
|---|---|---|
| `A650BoArena.cpp:82` | 快路径（`IOMallocContiguous` 成功） | `:41-44` 线性找 `handle==0` 的第一个槽，`i < kMaxBo` |
| `A650BoArena.cpp:61` | **慢路径**（分片） | 同上，**同一个 `slot` 变量**（`:41` 初值 `kMaxBo`、`:45` 越界即失败） |

`token` 的同源关系（这是反证的关键）：

```
A650BoArena.cpp:83   e.token  = slot + 1;      // 快路径
A650BoArena.cpp:65   fe.token = slot + 1;      // 慢路径
A650UserClient.cpp:523-524  CpuToken() → out.token   // 客户端拿到的就是它
A650UserClient.cpp:148      clientMemoryForType(type=token) → HandleForToken()
```

### 3.2 `AllocFragmented` 那条慢路径**没有自己算 slot** [code_fact]

`AllocFragmented(bytes, &fe, h)`（`:160`）的第三个参数 `handle` 只用于**日志**
（`:251`、`:256`），函数体里没有任何 `MakeHandle`/`slot` 计算。
⇒ "慢路径会不会让 `slot+1 > 128`"这个假设**不成立**：慢路径拿不到也造不出 slot。

### 3.3 反证：四道独立约束，任一即可否定 `0x258`

1. **编码约束**：低 32 位 = `slot+1`，`slot ∈ [0,128)` ⇒ 低 32 位 ∈ `[1, 0x80]`。
   `0x258 = 600 > 0x80`。**在现编码下 0x258 不可能由 MakeHandle 产出。**
2. **`live_` 约束**：屏幕同一时刻 `live=36/37`；`live_` 只由 `++live_`（`:68`、`:89`）和
   `--live_`（`:503`）维护，恒 ≤ 128。一个 600 号槽需要 600 个槽位存在。
3. **屏幕自洽约束（最有力）**：同一笔 BO 的 `BoCpuMap` 行写着 `token=37`；`token=slot+1`
   ⇒ `slot=36` ⇒ **handle 低 32 位必须是 `0x25`**。若 handle 真是 `0x258`，那 `token` 必须是 `600`。
   两行不可能同时成立，而 `token=37` 与 `live=37`、`0x25=37` 三者自洽 ⇒ **`0x25` 是真值，
   `0x258` 是转录/OCR 多吞了一个 `8`**（相邻行恰好有 `0x25`，且 `0x258` 与 `0x25` 只差一字符）。
4. **`HandleSlot` 反算约束**：`HandleSlot(0x258) = 0x257 = 599`。若某处拿它索引 `entries_[599]`
   就是越界——但树里 `HandleSlot` 只有 3 个出现点（定义 `:24`、宏 `:327`），宏里带
   `HandleSlot(handle) < kMaxBo` 守卫（`:327-328`）。⇒ 0x258 也**不是**能造成越界的输入（见 3.4）。

### 3.4 如果客户端真的发一个 `0x258` 进来，会发生什么（有界）

- `BoMap`（`A650UserClient.cpp:381` → `A650BoArena.cpp:346-350`）：整 64 位逐项比较
  （`:347-349`），查不到 ⇒ `DAGU_MAP_REFUSE("unknown handle")`（`:350`）⇒ 客户端拿 `kIOReturnBadArgument`
  （`A650UserClient.cpp:383`）。**不越界、不崩。**
- `BoFree`（`:390`）→ `Free`：`e.handle != handle` 全表不匹配 ⇒ `Result::Argument`（`:506`）。安全。
- `Descriptor`/`CpuToken`/`Lookup`/`SetMetadata`/`GetMetadata`：同样只做整值比较。安全。
- 结论：**`0x258` 既不可能被发出，发进来也不会越界**；它只能是一个转录错误。

### 3.5 疑点二结论

> `0x258` **不是**真实值。三道算术（`slot+1 ≤ 0x80`）、一道屏幕自洽（`token=37 ⇒ 0x25`）、
> 一道结构（慢路径不自算 slot）全部否定它。真实值是 **`0x25`（slot=36，第 37 个槽）**。

---

## 4. 缺陷清单（按严重度；C* 为本次新增，F* 沿用 F 报告，行号已全部重核）

### C1 · P0 · 慢路径 `extent_count == 1` 时，`IOMemoryDescriptor` 的长度是 **0**

**崩溃/静默错误点**：`A650BoArena.cpp:133-136`（用 `e->bytes` 建 descriptor）+ `:62`→`:67`
（`e->bytes` 的赋值**在** `AllocFragmented` 返回**之后**）。

- `code_fact`：`Alloc` 慢路径顺序是 `:60` 取 `Entry &fe` → `:61` 算 handle → `:62`
  `AllocFragmented(bytes, &fe, h)` → `:67` 才 `fe.bytes = (BYTES)bytes;`。
  而 `Entry` 是由 `entries_[kMaxBo]{}`（`A650BoArena.h:143`）值初始化、或 `Free` 的
  `e = Entry{}`（`:502`）清零的 ⇒ 进入 `AllocFragmented` 时 **`fe.bytes == 0`**。
- `code_fact`：`AllocFragmented` 里 `:220-223` 填好 `extents/extent_count/pa` 后**立刻**调
  `BuildDescriptor(e)`（`:226`）；`BuildDescriptor` 的单段分支直接
  `IOMemoryDescriptor::withPhysicalAddress(e->pa, e->bytes, …)`（`:135-136`）——**取的是 0**。
- `code_fact`：descriptor 随后被缓存（`BuildDescriptor:132` 的 `if (e->descriptor) return Ok;`），
  `Free` 之前不再重建（`:483-495`）。
- **何时 `extent_count == 1`**：`bytes` 恰好等于某一级块大小且快路径 `IOMallocContiguous` 失败。
  按 `kChunkBytes = {2MiB, 256KiB, 64KiB, 4KiB}`（`:110-111` 的匿名 namespace）：
  `bytes = 64 KiB / 256 KiB / 2 MiB` 三种尺寸各只吃一块 ⇒ `n = 1`（`:202-206` 循环退出）。
- `inference`：后果二选一——(a) `withPhysicalAddress(pa, 0, …)` 返回非空 ⇒ 客户端
  `BoCpuMap` 报告 `bytes=0x10000`（`A650UserClient.cpp:526` 取自 `Lookup` 的 `e.bytes`），
  `clientMemoryForType` 打印 `bytes=0`（`:176` 的 `md->getLength()`），`IOConnectMapMemory64`
  映射出**0 长度**视图 ⇒ 客户端写进去的 SMMU 页表/IB 全是空的，客户端**看不出错**；
  (b) 返回空 ⇒ `BuildDescriptor` 失败 ⇒ `:227` 打 `descriptor for N extents failed` 并
  **把已经分配到的物理段全部退掉**（`:228`）⇒ 本可成功的分配变成 `NoMemory`。
- 为什么在这条路径上：`live` 从 36 涨到 37 正是在连续 `BoAlloc` 中；GAP-09 慢路径的存在理由就是
  "内存压力下快路径失败"（`:54-59` 引用的真机证据 `found 0 pages`）。**压力越真实，这条越容易踩。**

### C2 · P0 · `Alloc` 的"找空槽 → 写槽"是两步，中间无锁：并发时**槽位撞车 + IOKit 对象泄漏 + 返回的 handle 立刻失效**

**崩溃/挂死点**：`A650BoArena.cpp:41-45`（找槽）与 `:81-90`（写槽）之间。

- `code_fact`：槽位选择是"扫描 `handle==0`"（`:42-44`），失败才 `MemoryFailed`（`:45`）。
  两条线程同时进来会**选中同一个 slot**；随后各自执行 `IOMallocContiguous`（`:52`）
  + `IODeviceMemory::withRange`（`:75`）+ `mem->map`（`:77`），再各自写 `entries_[slot]`（`:81-88`）。
- `inference`：后写者覆盖前写者 ⇒ 前者的 `raw`/`phys`/`map`（`:87`、`:85`、`:88`）**没有任何指针
  指向它们了** ⇒ 每次撞车泄漏 `bytes + 一张 IOMemoryMap + 一段 descriptor`；同时前者返回给客户端的
  handle 在表里已不存在 ⇒ 客户端下一步 `BoMap` 收到 `map refused (unknown handle)`
  （`:350`）⇒ `kIOReturnBadArgument`（`A650UserClient.cpp:383`）⇒ 设备创建这一段**静默失败**，
  而错误的返回码是 `BadArgument`（不是 `NoMemory`），现场判读会被带偏。
- `code_fact`：`live_` 也会被 `++live_`（`:89`）重复计数、`--live_`（`:503`）只减一次 ⇒
  `live` 从此**永久偏高**，屏幕上的 `live=36/37` 本身也不能当"实际存活数"用。
- 与 §2 的关系：屏幕上那条重复的 Map 行已经证明"同一 BO 的两个操作会并发"；`Alloc` 的窗口
  （含两次 IOKit 分配）比 `Map` 更宽。

### C3 · P1 · `MapExtents` 的回滚只覆盖"已完成的段"，**不覆盖失败段内部的半截 PTE**（F5 的多段变体）

**崩溃/挂死点**：`A650BoArena.cpp:270-283` + `A650SmmuPageTable.cpp:186-188`。

- `code_fact`：`A650SmmuPageTable::Map` 按页循环，`GetL3()` 失败即 `return MemoryFailed`（`:187`），
  **已经写下的 `l3->virt[...] = …`（`:188`）一个都不清**。
- `code_fact`：`MapExtents` 的失败处理是 `if (off) smmu_->Unmap(iova, off);`（`:274`）——
  `off` 是**之前已成功段**的累计长度（`:283`）。失败的这一段内部已经写进去的页
  （`[iova+off, iova+off+已写页)`）**落在回滚区间之外**。
- `code_fact`：`A650BoArena::Map` 拿到非 Ok 后不设 `e.iova`（`:390` 只在成功分支），
  客户端 `BoMap` 失败后按 Turnip 逻辑会立刻 `BoFree`（F 报告 F5 已引 `tu_knl_darwin.cc:1062-1063`）；
  `Free` 只在 `e.iova` 非 0 时 `smmu_->Unmap`（`:488`）⇒ **那些叶子永远留着**，
  而物理段在 `:495-496` 被 `IOFreeContiguous` 归还。
- `inference`：SMMU 页表里留下"有效、AF=1、指向已释放物理页"的叶子。GPU 一旦按该 iova 取指/写
  就是**页表级 UAF**（写进别人的页）；若那些页被 `pmap` 复用，表现为"内核崩在别处"。
- 注意：单段路径同样有这个缺口（`:377-388` 只打日志、不回滚）。F 报告 F5 已定性，但那里说的
  "不可达（77 ≤ 96）"只针对**槽位耗尽**；本报告 §5.1 补充：**页表池耗尽**（`A650SmmuPageTable.cpp:55`）
  与**L2 用满**（`:138`）是同一形态的另外两个入口，也同样打得到 `:187`。

### C4 · P1 · `ReapOrphans()` 全树**没有调用者** ⇒ F1 修复只做了一半，孤立槽位永久泄漏

**崩溃（资源耗尽型）点**：`A650BoArena.cpp:459-471`（定义）与 `:439-444`（标记 orphaned）。

- `code_fact`：`grep -rn "ReapOrphans" package/` = 3 处，全部是定义/声明/文档
  （`:459` 定义、`A650BoArena.h:69` 声明、`ARCHITECTURE.md:558` 声称"新增 `ReapOrphans()`
  在 `Alloc` 入口安全回收"）。`Alloc` 函数体（`:34-99`）里**没有**这个调用。
- `code_fact`：`ReleaseAllFor` 遇 `Result::Busy` 只做 `e.owner_pid = 0; e.orphaned = true;`
  （`:442-444`）——槽位的 `handle` 仍非 0，因此 `Alloc` 的槽位搜索（`:43`）**永远不会**再选它。
- `inference`：`clientClose` 时只要用户 PTE 还活着（F 报告证明这是**正常 teardown 路径**：
  `dw_close_connection` 不逐个 unmap），这个 BO 就永久占住一个槽位。
  一轮设备创建/销毁泄漏十几个 ⇒ 几轮后 128 槽耗尽 ⇒ `Alloc` 返回 `MemoryFailed`（`:45`）⇒
  客户端 `BoAlloc` 拿到 `kIOReturnNoMemory`（`A650UserClient.cpp:345`）⇒ "建不了管线、从不提交"。
  **这正是 fl03 那个症状，而 F1 的修复以为已经解决了它。**
- 严重度按"能否崩"是 P1；按"必然发生"它比 C1 更硬（不需要内存压力、不需要越界）。

### C5 · P1 · `Map` 的第二段循环有一条**完全静默**的失败返回

`A650BoArena.cpp:403` 的 `return Result::Argument;`——第一段循环（`:346-350`）已经用
`DAGU_MAP_REFUSE` 覆盖了"找不到 handle"，第二段循环（`:362-402`）再遍历一遍，理论上是"必然命中"。
唯一能让它**不命中**的情况是：两次遍历之间 entry 被清掉（`Free` 的 `e = Entry{}`，`:502`）——
也就是**并发**（§2）。此时：无日志、无拒绝原因，客户端只看到 `BadArgument`
（`A650UserClient.cpp:383`）。

- `code_fact`：`:403` 前没有任何 `LOG_*`；`DAGU_MAP_REFUSE` 宏（`:320-332`）没被用在这里。
- `inference`：这条分支是"并发已经发生"的**第二个指纹**（第一个是 §2 的重复行）。若在日志里看到
  `BoMap` 返回 `BadArgument`（`run` 的 exit 行，`A650UserClient.cpp:245-247`）而**没有**任何
  `map refused (…)` 行，就说明踩的是这条 —— 直接指向 F3。

### C6 · P1（条件性）· 屏幕证据显示两个 BO 的 iova 区间**重叠 0x3000**，而 `Map` 不做占用检查（F6 的实证化）

- `capture_fact` · 算术：BO A `iova=0x70800000 bytes=0x8000` ⇒ `[0x70800000, 0x70808000)`；
  BO B `iova=0x70805000 bytes=0x20000` ⇒ `[0x70805000, 0x70825000)`。**交集 `[0x70805000, 0x70808000)` = 3 页。**
- `code_fact`：`Map` 只查本 Entry 是否已映射（`:365`）+ 窗口（`:355-358`），
  **不扫其它 Entry 的 iova 区间**；页表侧 `l3->virt[...] = …` 是**无条件覆写**
  （`A650SmmuPageTable.cpp:188`）。
- `inference`：B 的 `Map` 把 A 的最后 3 页 PTE 覆盖成 B 的物理页 ⇒ A 那 3 页悄悄指向别的 BO；
  等 B 的 `Free`（`:488`）或任何 `Unmap` 清到这段，A 的映射被抹掉而 A 的 `e.iova` 仍非 0
  （`Map` 认为它还映射着）⇒ GPU 访问 A 的高 3 页 = translation fault / 读到别的 BO 的内容。
- **前提**：两份 map 之间没有 `bo: free handle=0x258`（否则地址空间是合法的重用）。
  这是 §2.4 要一起 grep 的那一条。
- 若成立，这是 F6（"同一 iova 无占用检查"）在真机上的**第一次直接证据**，也解释了"为什么第 37 个 BO
  之后立刻出问题"。

### C7 · P2 · `clientMemoryForType` 在日志里**无条件解引用** `options`

`A650UserClient.cpp:167-171` 先用 `options ? *options : 0` 做了保护，但 `:176` 的日志参数
`(UINT32)(*options & kIOMapCacheMask)` **没有再判空**。

- `code_fact`：`:176` 直接 `*options`。
- `inference`：XNU 的两个调用点都传 `&options`（局部变量：`IOUserClient.cpp:2043`
  `clientMemoryForType((UInt32)type, &options, &memory)`；`:4792` 同形），所以**当前不可达**；
  但只要有人（我们自己的代码、或将来在 `Descriptor()`/调试路径里）传 `nullptr`，
  就是内核态空指针解引用 ⇒ 立即 panic。属"一行代价、零收益"的隐患。

### C8 · P2 · `mailbox` 的懒创建无锁，且是所有进程共享的一页

`A650UserClient.cpp:130-141`：`static IOMemoryDescriptor *mailbox` 是**函数级 static**（跨连接、
跨进程共享），`if (!mailbox)`（`:131`）→ 创建（`:132-137`）之间无锁。

- `inference`：两个进程（或同进程两线程）首次同时 `IOConnectMapMemory64(0xC0DE)` ⇒ 造两个 buffer，
  一个永久泄漏（4 KiB + descriptor）；更严重的是 A 进程能拿到 B 进程也会看到的那页（本来只是 scratch，
  所以只算 P3，但它是跨进程共享的内核页，不该这样放）。

### C9 · P3 · 现场判读会被两条**过时注释/常量**带偏

- `A650SmmuPageTable.cpp:148-151` 的日志注释写"这里固定 **16** 个槽位（=32 MiB）"，
  而 `kL3Slots` 已经是 **96**（`A650SmmuPageTable.h:70`）。看到 `GetL3 slots exhausted` 时按注释
  会误判"128 MiB 窗口必然放不下"，实际是 96 个 key（§5.1）。
- `A650SmmuPageTable.cpp:138` 写死 `if (l2_count_ >= 8)` 而不用 `kL2Slots`（`.h:66`）——
  现在相等，改一个忘一个就变成"越界写 `l2_[8]`"（`l2_` 数组长度也是 `kL2Slots`）。
- `A650BoArena.h:119-121` 与 `ARCHITECTURE.md:558` 都写着"由下一次 `Alloc` 在安全时回收"，
  而实际没有调用（C4）——**文档说修好了，代码没接上**，比没写更危险。

### 沿用（本次复核，未变）

| 编号 | 一句话 | 关键行（已重核） |
|---|---|---|
| **F3** | 全局 arena/页表零锁，同一连接内也会并发 | 本报告 §2.2①（`IOUserClient.cpp:6430` 读锁） |
| **F5** | 页表 `Map` 中途失败留半截 PTE 且永不回滚 | `A650SmmuPageTable.cpp:186-188`；本报告 C3 补多段变体 |
| **F6** | 同一 iova 无占用检查 | 本报告 C6 补真机证据 |
| **F1** | 物理页在用户 PTE 存活时被释放 | `A650BoArena.cpp:488-496`；本报告 C4 指出其修复未接线 |
| **F2** | `token = slot+1` 无代际 ⇒ 槽位复用后旧 token 指向新 BO | `:65`、`:83`、`:307-316` |

> F 报告里引用的 XNU 行号（`6467`/`4470-4505`/`4829`/`4715`）来自另一版 XNU 源码，本次按
> `out/feeds/xnu-b7545ced/` 重核为 **`6430`**（读锁）、**`4467-4469`**（默认值）、
> **`4678`**（map 写锁）、**`4791-4792`**（unmap 写锁 + 重调 `clientMemoryForType`）。语义不变。

---

## 5. 专项逐项结论（任务点，不与 §4 重复）

### 5.1 页表容量：`live=37` 时 L3 槽位**不会**耗尽；耗尽后的行为是"半截 PTE"

**静态核算**（`kL3Slots = 96`，`kL2Slots = 8`，`kPoolTables = 105`；`A650SmmuPageTable.h:66-73`）：

| 映射来源 | L3 key 数 | 依据 |
|---|---|---|
| GMU icache `[0x4000, 0x1000000)` | **8** | `A650Memory.cpp:23`（`kIcacheBytes=0xFFC000`）、`:30` |
| GMU dummy/log/HFI `0x60000000/4000/8000` | **1**（同一 2 MiB 块） | `A650Memory.cpp:31-33`、`A650Layout.h:27-29` |
| CP sqe/ring/memptrs/scratch | **4** | `A650Layout.h:33-40` |
| BO 窗口 `[0x70000000,0x78000000)` | **≤64**（128 MiB / 2 MiB） | `A650BoArena.h:32-33` |

⇒ 上界 **77 ≤ 96**，余量 19 个 key；表数上界 1+1+77=79 ≤ 105。

**现场（live=37）**：两个 iova `0x70800000` 与 `0x70805000` 都落在 `0x70800000>>21 = 0x384`
这**同一个** key 里（`0x70825000 >> 21` 也是 0x384）⇒ 客户端整体只用 **1 个** L3。
**结论：本次现场不可能因 L3 槽位耗尽而失败。**

**但耗尽时的行为必须写下来**（这是"潜在但一旦触发就是脏页表"的那一类）：

```
A650SmmuPageTable.cpp:148-158  GetL3: l3_count_ >= kL3Slots → 打 GetL3 slots exhausted → return nullptr
A650SmmuPageTable.cpp:186-188  Map:   Table *l3 = GetL3(va>>21); if (!l3) return MemoryFailed;
                                       ↑ 之前页的 l3->virt[...] = … 已经写下，不回滚
A650BoArena.cpp:377-388        单段：只打日志、return r（e.iova 不设）
A650BoArena.cpp:271-281        多段：只回滚 [iova, iova+off)，不含失败段内已写页
```
⇒ 返回码是 `MemoryFailed`（→ 客户端 `BadArgument`），**留下半截 PTE**。另外两个能打到这里入口：
`GetL3` 的分表分配失败（`:163-167`，池满时 `AllocTable` 在 `:55` 返回 `MemoryFailed`）
与 `GetL2` 返回 `nullptr`（`:138` 的 `l2_count_ >= 8`；窗口内只需 1 个 L2，所以实际上只有"有人把映射
铺到别的 1 GiB 段"才可能）。

**槽位获取/回收**：`GetL2/GetL3` 是**只增不减**的缓存（`:135-143`、`:145-170`），
唯一的回收是销毁时 `Free()`（`:217` 起，整池一起放）。所以 key 一旦被某个 iova 段用掉就记到生命周期结束
——这也是余量只剩 19 的现实含义。

### 5.2 iova 与 128 MiB 窗口边界：**校验是正确且防回绕的**；缺的是"重叠"（不是"跨界"）

- `code_fact`：`if (iova < WindowStart()) refuse;`（`:355`）→ `window_offset = iova - WindowStart()`
  （`:356`）→ `if (window_offset >= WindowBytes() || bo_bytes > WindowBytes() - window_offset) refuse;`
  （`:357-358`）。左侧用减法、右侧用 `WindowBytes() - offset`，**两端都不回绕**。
- 现场验证：`0x70805000 - 0x70000000 = 0x805000`；`0x20000 > 0x8000000 - 0x805000 = 0x77FB000`？
  否 ⇒ 通过。`0x70825000 < 0x78000000` ⇒ **不跨窗口末尾**。BO A 同理。
- ⇒ **"跨窗口末尾"这一项已被覆盖**（F 报告 §③2 已排除，本次复核确认）。窗口下限、上限、
  回绕、页对齐（`:340`）四项都在。
- **没被覆盖的**是"与其它 BO 重叠"（C6/F6）与"与内核自用区重叠"：`AllocMapped` 从
  `next_kernel_iova_ = 0x78000000` 往下取（`A650BoArena.h:145`、`A650BoArena.cpp:297-299`），
  只检查了下界（`:297`），客户端可以合法地把 BO 映射到那片区域（`Map` 不知道 `next_kernel_iova_`）。
  当前 `AllocMapped` 只在发布期自测用（`A650Publish.cpp:199-201`，`:299-300` 就释放），
  所以**暂时不可达**，但它是 `P3` 的结构性隐患。

### 5.3 多段 BO（fl06 新增）：PTE 写入正确，回滚有缺口，`e.pa` 只记首段**只影响三处日志 + C1**

**PTE 写入**（`A650BoArena.cpp:262-285`）：每段一次 `smmu_->MapUnpriv(iova + off, seg.pa, seg.bytes)`
（`:270`），段内物理连续、`MapUnpriv` 内部按页 +0x1000 写 PTE（`A650SmmuPageTable.cpp:184-190`）
⇒ **逐段拼出来的 iova 区间是连续且正确的**，`off += seg.bytes`（`:283`）保证不重叠不漏写。
`e.bytes` 是总长（`:67`），与 `off` 的终值相等 ⇒ 映射范围 = 分配范围。

**回滚**：见 C3。`if (off) smmu_->Unmap(iova, off)`（`:274`）少了"失败段内部已写页"这一段。
且 `Unmap` 本身只清**已存在的** L3 叶子（`A650SmmuPageTable.cpp:193-215`，`:203`），不建表——
所以回滚不会顺带清掉别人。

**`e.pa` 只记首段**（`:223`）的影响面，逐个查过：

| 使用点 | 是否受影响 |
|---|---|
| `Map` 单段分支 `MapUnpriv(iova, e.pa, e.bytes)`（`:376`） | **否**——只有 `extent_count <= 1` 才走这里，此时首段就是全部 |
| `BuildDescriptor` 单段分支（`:135-136`） | **是**——`extent_count==1` 时 `pa` 对、`bytes` 错（=0）⇒ **C1 的根因** |
| `Free` 的 `IOFreeContiguous(e.raw, e.bytes)`（`:496`） | 否——慢路径 `e.raw == nullptr`（`:224`），释放走 `FreeExtents`（`:495`） |
| `Map` 失败的日志（`:383-386`）、成功日志的 `blank=`（`:399`） | 是（只是日志值），多段走另一条文案（`:392-395`） |
| `Unmap`/`Describe` | 否——`A650BoArena::Unmap` 用 `e.iova`/`e.bytes`（`:413`），无调用者；`A650SmmuPageTable::Describe` 用 iova 走表（`:87-113`），不碰 `e.pa` |

⇒ 结论：**`e.pa` 只记首段本身没有正确性后果，但它与"`bytes` 晚一拍赋值"叠在一起就是 C1。**

### 5.4 `clientMemoryForType`：37 个 BO 同时存在时不会越界；并发被 XNU 写锁挡住；`getLength` 只在 C1 场景与 `bytes` 不一致

- **`HandleForToken`**（`A650BoArena.cpp:307-316`）：线性扫 128 项（`:310`），比较 `token`
  （`:311`）——**token 只做比较，从不做下标**，所以客户端传 `token=0xFFFFFFFF` 也只是扫一遍返回
  `Argument`。无越界。
- **并发**：`clientMemoryForType` 只在 `map_memory_into_task`（`IOUserClient.cpp:4678` 取
  `kIPCLockWrite` → `:4680` `mapClientMemory64` → `:2043` 调它）与 `unmap_memory_from_task`
  （`:4791` 写锁 → `:4792` 调它）里被调用。**两者都是写锁，会排空所有 external method 读锁**
  ⇒ `clientMemoryForType` **不会**与 `BoAlloc/BoFree/BoMap` 并发。这条是**排除项**，
  比 F 报告 F1 的框架更精确（F1 讲的是 UAF 语义，不是这里的数据竞争）。
  ⇒ 连 `Free` 里那个 `md->getRetainCount() > 1` 的检查（`A650BoArena.cpp:483-486`）也因为
  读写锁互斥而**没有 TOCTOU**。（这一点可以放心，不需要再加锁。）
- **`md->getLength()` 与 `bytes` 不一致时会发生什么**：
  - 快路径：`withPhysicalAddress(pa, e.bytes)`（`:135-136`）⇒ `getLength() == e.bytes`，
    屏幕 `bo token=34 … bytes=32768` 与 `BoCpuMap … bytes=0x8000` 一致，正常。
  - 多段：`withAddressRanges`（`:152-153`）的 total length = 各段之和 = `e.bytes`，正常。
  - **`extent_count == 1` 的慢路径：`getLength() == 0` 而 `e.bytes != 0`** ⇒ 就是 **C1**：
    客户端按 `BoCpuMapReply.bytes`（`A650UserClient.cpp:526`，取自 `Lookup` 的 `e.bytes`）以为
    拿到了 N 字节，`IOConnectMapMemory64` 实际只建了一个 0 长度的映射 ⇒ 写入静默丢失。
    日志上唯一线索是 `clientMemoryForType … bytes=0`（`:176`）**与同 token 的**
    `BoCpuMap … bytes=0x…`（`:528-530`）**不等**。这就是 C1 的现场判据。

---

## 6. 「崩溃前最后 1 秒可见化」（3 条，推荐 A）

**先量化盲窗**（`BootLog.cpp`）：
- writer 线程每轮结束 `IOSleep(LogPeriodMs)`（`:243`），`LogPeriodMs = 400`（`:47`）；
  若 `msg_bufx` 没动就整轮跳过（`:217`）——跳过时**不 sync**，所以"最后一条"仍停在上一轮。
- 轮内要做：`copy_msgbuf()` 抄整环（`:88-101`，最长 1 MiB）+ 最多 256 个块分批写（`:226-232`）
  + 写 header（`:236`）+ `native_ufs_log_sync()`（`:237`）。
- ⇒ **一条 kprintf 落盘的延迟 = 剩余睡眠(0~400 ms) + 本轮拷贝 + UFS 写 + flush**，
  而 `MACH Reboot`/`halt_all_cpus`（`osfmk/arm64/machine_routines.c:804`）之前**没有任何等待**
  （`_work/reports/log-forensics.md` §7.1 的 disk_fact：那行永远不在盘上）。
  panic 路径的 `boot_log_panic_flush`（`:250-295`）先 `native_ufs_log_panic()`（`:258`）
  再抄整环 + 写块 —— 在"总线挂住/整机重启"这类硬挂死里，这一段**本身就跑不完**。

### A（推荐）· 每事件一块落点：把"最后 N 个 BO 事件"同步写到窗口内的固定小块

- **改哪里**：
  1. `package/BootLog.cpp` 增 `extern "C" void boot_log_mark(const char *s)`：
     取窗口内**已预留但未使用**的 slot 区（`h.slot_first = LogMsgFirst + LogMsgBlocks`、`h.slot_blocks = 16`，
     见 `:57`（结构体字段）与 `:125-127`（赋值）；本最小实现 `slot_count = 0` 完全没用它），
     按 8 个 4 KiB 槽轮转，每次 `native_ufs_log_write(LogMsgFirst + LogMsgBlocks + k, 1, block)` +
     `native_ufs_log_sync()`（`NativeUfs.cpp:1804-1816`、`:1867-1870`；rel 语义是整个窗口内偏移，
     窗口 32 MiB：`NativeUfs.cpp:1511` `kLogReserveBlocks = 8192`）。
  2. 调用点（3 处，各一行）：
     - `A650BoArena.cpp:52` 之前 —— 记 `alloc enter bytes=… slot=…`
     - `A650BoArena.cpp:375` 之前 —— 记 `map enter handle=… iova=… bytes=…`（**进 MapUnpriv 之前的最后一个状态**）
     - `A650UserClient.cpp:172` 之前 —— 记 `cpuMap token=… handle=…`
  3. 读侧：`_work/tools/forensics/bootlog-tools/` 里加 8 块 dump（header 已有 `slot_first/slot_blocks`）。
- **代价**：每事件 **1 个 4 KiB 块写 + 一次 cache flush**（UFS 的 `hostWrite4k` + `hostSyncCache`），
  37 个 BO × 3 事件 ≈ 111 块 ≈ 444 KiB／次设备创建；不碰 1 MiB 的 msgbuf 区、不占 `kExportBlocks`
  （`:1514` 的 export 区是 render server 的，别动）。**没有锁问题**：槽位轮转 + 单块写，
  多线程最多是"谁最后写谁留下"（用 `__sync_fetch_and_add` 取序号即可）。
- **为什么推荐**：这是唯一能把**崩溃前最后一条事件**留在盘上的方案——其它两条都还是"窗口/周期"。

### B · 把写延迟从 400 ms 压到 ~50 ms，并把每轮"重抄整环"改成"只写增量"

- **改哪里**：`BootLog.cpp:47` `LogPeriodMs = 400 → 50`，配 `_work/patches-proposed/log-capture-ring.patch`
  （已实现：msg 区 256→4096 块、GPU 专用 8 MiB 环、`version=6`、追加式环；`patch:57-70`、`:101`、`:128`、`:333`）。
  **注意**：该补丁**没有**降低延迟（`patch:70` 仍 `LogPeriodMs = 400`），只解决了"容量/覆盖"。
  要压延迟必须同时把每轮 O(n) 重抄换成增量（`_work/reports/log-capture-analysis.md` §2.3 已给方案：
  环与盘同构、只写新增块）。
- **代价**：中等（改 writer 语义 + 解码器已知 `msg_mode=1` 的环读法，`read-sheng-log.py:109-121` 已支持）。
  收益：盲窗 400 ms → 50 ms，但**仍不是 0**。

### C · 在"下一次危险操作之前"主动提交一轮（最小改动）

- **改哪里**：`package/common/DebugUtil/DebugUtil.cpp` 已有 `PersistBeforeSpin()`（`:107-112`）和
  `boot_log_flush_now()` 的弱引用（`:88`）；把 `PersistBeforeSpin` 提成公开的
  `DebugUtil::PersistNow()`，在 **`A650SmmuPageTable.cpp:148` 的 `slots exhausted`、
  `:165` 的 `GetL3 alloc failed`、`A650BoArena.cpp:366`（already mapped）、`:382`（map refused by smmu）**
  这几处调用。
- **代价**：每次 = **重写整环（≤1 MiB）+ sync**（`BootLog.cpp:137-161`）。只放在失败路径上频率很低，
  但"最后一条成功日志之后的崩溃"仍然抓不到——所以它只能作为 A 的补充，不能替代 A。

> **推荐 A。** A+B 一起做是完整解（A 管"最后 1 秒"，B 管"更长历史"），C 作为零成本兜底。

---

## 7. 已被排除（检查过、确认安全或有界；勿重复审计）

1. **`Map` 里两条打印同一行的路径**——不存在：`package/` 全树 `"map handle="` 仅
   `A650BoArena.cpp:397`（单段）与 `:393`（多段，文案不同）。
2. **`e.iova` 被 `Unmap` 清掉导致二次成功打印**——`A650BoArena::Unmap`（`:406-420`）**全树无调用者**；
   `Free` 清空 Entry 时先 `generations_[slot]++`（`:501`），slot 复用后 handle 必变。
3. **kprintf / msgbuf 会把一行写两遍**——`printf.c:854-862` 是"一字符两消费者"，无重放；
   `copy_msgbuf`（`BootLog.cpp:88-101`）每个环位置只读一次（它会**乱序/丢**，不会**重复**）。
4. **`handle=0x258` 造成越界**——`HandleSlot` 仅 3 个出现点，唯一的索引用法带 `< kMaxBo` 守卫
   （`A650BoArena.cpp:327-328`）；其余全部是整 64 位比较（`:347-349` 等）。
5. **窗口校验漏掉"跨窗口末尾"**——`:355-358` 用减法比较，回绕与跨界都挡住（§5.2）。
   现场两个 iova 各自都在窗口内，`0x70825000 < 0x78000000`。
6. **`live=37` 时 L3 槽位耗尽**——客户端只占 1 个 key（`0x70800000`/`0x70825000` 同一 `va>>21=0x384`）；
   全局上界 77 ≤ 96（§5.1）。
7. **`HandleForToken` 越界 / 并发**——token 只比较不当索引（`:310-311`）；
   `clientMemoryForType` 的两个 XNU 调用点都在**写锁**内（`IOUserClient.cpp:4678`、`:4791`），
   与 external method（读锁，`:6430`）互斥（§5.4）。
8. **`Free` 的 `getRetainCount()>1` 有 TOCTOU**——同上，map/unmap 是写锁，与 external method 互斥。
9. **`flush_dcache64(phys, …, 1)` 参数用错**——XNU 原型是 `flush_dcache64(addr64_t addr, unsigned count, int phys)`
   （`osfmk/arm/caches_internal.h:43`），第三参数 `1` 就是"地址是物理地址"，用法正确。
10. **`AllocFragmented` 失败路径泄漏段表**——`:209-218` 逐段 `IOFreeContiguous` + `IOFree(ext, table_bytes)`，
    长度与 `IOMalloc`（`:169`）一致；`FreeExtents` 用 `extent_bytes`（`:123`）同样是原值。
11. **`MapExtents` 的 iova 拼装会重叠/漏写**——`off` 单调累加 `seg.bytes`（`:283`），
    总长等于 `e.bytes`（`:67`），逐段一次 `MapUnpriv` 写满该段页数。
12. **`Map` 的参数校验有缺口**——页对齐与零（`:340`）、handle（`:338`/`:346-350`）、
    窗口（`:355-358`）、属性 `writeback>1||shareability<2||>3`（`:360`）齐备；
    `permissions&1` 人类可读（`:339`）。
13. **`Alloc` 的长度/对齐校验**——`size==0`、`size > 1<<28`、`align_log2 ∉ [12,24]` 全部拒绝（`:37-39`）；
    `AlignUp(size, 0x4000)`（`:47`）之后再分配与映射，长度自洽。
14. **`e.pa` 只记首段会破坏 `Unmap`/`Free`/`Describe`**——逐点查过（§5.3 表格），只影响日志与 C1。

---

## 附：未确认项（需要真机/工件才能定性）

1. **§2 的重复行到底是"真重入"还是转录/显示层产物** —— 判据见 §2.4（数盘上次数）。
2. **C6 的 0x3000 区间重叠是否真实存在** —— 需要该窗口里 `bo: free handle=0x258` 是否出现
   （没出现 ⇒ 重叠成立；出现 ⇒ 地址空间是合法重用）。
3. **C1 的实际后果是 (a) 0 长度映射还是 (b) 分配失败** —— 取决于
   `IOMemoryDescriptor::withPhysicalAddress(pa, 0, …)` 的行为；离线可查 XNU
   `IOMemoryDescriptor.cpp` 的 `withPhysicalAddress`/`initialize`，本次未走。
4. **C3 的半截 PTE 在现常量下是否已有现场** —— 需要在落盘日志里找
   `GetL3 slots exhausted` / `page table Map refused`，并紧跟 `bo: free handle=`
   （F 报告 J5 判据的加强版：还要看**多段**的 `map refused by smmu (r=…, fragmented)`）。
5. **`gc_` 显示环能否重绘出一行两遍** —— 需要 `osfmk/console/video_console.c` 的
   `gc_scroll_up`（`:1106` 起）逐行核对 + 一次「屏幕 vs 盘」对照；本次未做。
