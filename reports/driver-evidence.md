# A650 加速器"最小取证补丁"（一次跑机定层级）

基准代码：`UniXNU-dagu/package/Gpu/service/A650Accelerator.cpp`（959 行）、`AGXAccelerator.cpp`（241 行）。
行号均为 **当前工作区实测行号**。本文件只是补丁文本，未改动任何源码。

## 0. 先说三条被核对过的事实（本轮新查，不是猜测）

1. `task_pid(task_t)` 在 `EXPORT_HDRS/osfmk/kern/task.h:1261`，落在 754–1496 的 `__BEGIN_DECLS` 区间内 →
   **C 链接**，C++ TU 里直接调用会解析到内核符号 `_task_pid`（`kernel.macho` 里 `fffffff00b8d1cfc`）。
2. `proc_pid()` 在 `EXPORT_HDRS/bsd/sys/proc.h:296`、`proc_selfpid()` 在 `:264`、`proc_name()` 在 `:289`；
   `current_proc()` 在 `<sys/vm.h>:157` / `<kern/vm_protos.h>:811`。
   **`bsd/sys/proc_internal.h` 不需要，而且里面没有 `proc_pid`/`current_proc`**（grep 实测为空）。
3. 内核编译记录 `IOPlatformExpert.cpo.json` 的 include 里有 `EXPORT_HDRS/osfmk` 与 `EXPORT_HDRS/bsd`
   （args[439..442]），所以 `<kern/task.h>`、`<sys/proc.h>` 都按这个形式 include。
   `build-dagu-gpu-kernel.py` 的 FLAGS 是 `-Wall -Wextra -Werror`（记录里的 `-W*` 被过滤掉）。

真机日志（`gen/bootlog/boot-ownedcoherent-20261203-1825/untagged-173747/msgbuf.txt`）里已可用的既有证据：

| 日志行 | 含义 |
|---|---|
| `:1878` | `initWithTask() user client opened with non-plugin type=0x41476800` |
| `:1899` | `Sandbox: backboardd(58) deny(1) file-write-create /private/var/mobile/Library/Caches/org.unixnu.metal` + `GPU::probe AGXAccelerator::newUserClient type=0x4147` |
| `:2084/:2085` | `=== IOServiceOpen ... (type=0x4147) ===` 紧跟 `Sandbox: mediaserverd(29) deny(1) iokit-open-user-client AGXDeviceUserClient` + `IOUC AGXDeviceUserClient failed MACF in process pid 29` |
| `:2175-2220` | backboardd 连开 `0x414768f2/7fff/7050/7055/7042/7020/706e/706f`，每次 open→close，**0 次方法调用** |
| `:2058-2074` | 唯一一次 `type=0x4147` 的完整 6 方法序列（Query/GetDeviceInfo/SetPriority/GetTimestamp×2 + 隧道 probe） |

`:2085` 那种形态（我们打了 `IOServiceOpen` 成功，但没有一次 `run()`，接着 MACF 失败）就是 Q4 要区分的第二种拒绝位置：
`iokit/Kernel/IOUserClient.cpp:4515` 的 `mac_iokit_check_open`。而第一种（`IOUserClient.cpp:4356`
`mac_iokit_check_open_service`）在 `service->newUserClient`（`:4394`）**之前**就返回了，驱动侧不可能留痕。

---

## P0 共用前置（Q1 / Q3 / Q5 都要用）

### P0.1 include（在 `A650Accelerator.cpp:19` 之后、`:20` 的 `#endif` 之前插入）

```diff
@@ -19,2 +19,5 @@
 #include <libkern/c++/OSMetaClass.h>  /* ... */
+#include <kern/task.h>          /* task_pid()               — EXPORT_HDRS/osfmk/kern/task.h:1261 */
+#include <mach/mach_time.h>     /* mach_absolute_time()     — osfmk/mach/mach_time.h:55 */
+#include <kern/clock.h>         /* absolutetime_to_nanoseconds() — osfmk/kern/clock.h:242 */
 #endif
```

### P0.2 按 pid 聚合的表（在 `:55` `UINT32 gFenceSeq = 0;` 之后插入）

```cpp
/* Q5：按 pid 记 open/close 次数与"每次 open 调了哪些方法"。取证用小表：
 * 12 槽、线性扫描、**无锁** —— 竞态最坏是少记一条，不会把方向判反。 */
struct OpenRecord {
    int    pid;
    UINT32 opens;
    UINT32 closes;
    UINT32 lastType;
    UINT32 methods;       /* 本次 open 期间调用过的方法位图（open 时清零；上一次的留在局部变量里） */
    UINT32 calls;
};
static OpenRecord gOpenTable[12]{};
static UINT32 gOpenAttempts = 0;

static OpenRecord *OpenRecordFor(int pid, bool create)
{
    if (pid <= 0) return nullptr;
    for (UINT32 i = 0; i < 12; i++) if (gOpenTable[i].pid == pid) return &gOpenTable[i];
    if (!create) return nullptr;
    for (UINT32 i = 0; i < 12; i++) {
        if (gOpenTable[i].pid == 0) { gOpenTable[i].pid = pid; return &gOpenTable[i]; }
    }
    return nullptr;
}
static const CHAR8 *BuildMethodSet(UINT32 bits, CHAR8 *out, UINT32 cap);   /* 定义见 Q5 */
```

### P0.3 类成员（替换 `:70-74`）

```diff
@@ -70,5 +70,14 @@
 private:
     IOReturn run(UINT32 method, IOExternalMethodArguments *args, UINT32 depth = 0);
+    IOReturn runInner(UINT32 method, IOExternalMethodArguments *args, UINT32 depth);
+    void     recordMethod(UINT32 method);
+    void     noteClose(const CHAR8 *how);
     bool live_ = false;
     UINT32 opens_ = 0;
+    int      pid_ = 0;          /* Q1：opener 的 pid */
+    UINT32   type_ = 0;         /* Q3：这个 client 是以什么 type 打开的 */
+    UINT32   openIndex_ = 0;    /* Q5：本 pid 第几次 open（1 起） */
+    UINT64   openedAt_ = 0;     /* Q3：mach_absolute_time() */
+    UINT32   methods_ = 0;      /* 本连接调用过的方法位图 */
+    UINT32   calls_ = 0;
+    bool     closed_ = false;
 };
```

---

## Q1 进程身份（pid）

**要点**：`initWithTask` 的 `owningTask` 就是 `IService::newUserClient` 传下来的那个 task
（`IOUserClient.cpp:4394`：`service->newUserClient(owningTask, (void *)owningTask, connect_type, ...)`），
所以 `task_pid(owningTask)` 就是发起 `IOServiceOpen` 的进程 pid，**不需要 `current_proc()`、不需要 bsd 头**。

替换 `:82`（`if (type != abi::kPluginOpenType) {` 之前）插入：

```diff
@@ -81,2 +81,26 @@
     if (!IOUserClient::initWithTask(owningTask, securityID, type, properties)) return false;
+    /* Q1：进程身份。 */
+    pid_      = task_pid(owningTask);
+    type_     = type;
+    openedAt_ = mach_absolute_time();
+    closed_   = false;
+    methods_  = 0;
+    calls_    = 0;
+    OpenRecord *rec = OpenRecordFor(pid_, true);
+    const UINT32 prevType    = rec ? rec->lastType : 0;
+    const UINT32 prevMethods = rec ? rec->methods : 0;   /* 上一次 open 期间调过的方法 */
+    if (rec) {
+        ++rec->opens;
+        openIndex_ = rec->opens;
+        rec->methods = 0;
+        rec->calls = 0;
+    }
+    {
+        CHAR8 prev[192];
+        BuildMethodSet(prevMethods, prev, (UINT32)sizeof prev);
+        LOG_S_INFO(TAG_GPU, "life",
+                   "OPEN pid=%d type=0x%x plugin=%d this-pid-open#%u prevType=0x%x prevMethods=[%s]\n",
+                   pid_, type_, (int)(type == abi::kPluginOpenType), openIndex_, prevType, prev);
+    }
+    if (rec) rec->lastType = type_;
     if (type != abi::kPluginOpenType) {
```

可选（要"进程名"才加，**需编译验证**）：`#include <sys/proc.h>`（`proc_name` 在 `:289`，C 链接，符号
`_proc_name` 在 kernel.macho 里存在），然后
`CHAR8 nm[24]{}; proc_name(pid_, nm, (int)sizeof nm);` 再把 `nm` 加进上面那条日志。

> 不要用 `proc_selfpid()`：它在 `bsd/sys/proc.h`，虽然也能编，但它是"当前线程所在进程"，
> 在 open/close 的异步销毁路径上不可靠；`owningTask` 是唯一正确答案。

---

## Q2 返回码全量（每个方法 enter/exit 两条，含成功）

在 `:164` `static const CHAR8 *MethodName(...)` 之后加 `ReturnName`：

```cpp
static const CHAR8 *ReturnName(IOReturn r)
{
    switch ((UINT32)r) {
    case (UINT32)kIOReturnSuccess:       return "Success";
    case (UINT32)kIOReturnBadArgument:   return "BadArgument";
    case (UINT32)kIOReturnUnsupported:   return "Unsupported";
    case (UINT32)kIOReturnNotOpen:       return "NotOpen";
    case (UINT32)kIOReturnNotPermitted:  return "NotPermitted";
    case (UINT32)kIOReturnNoMemory:      return "NoMemory";
    case (UINT32)kIOReturnNoSpace:       return "NoSpace";
    case (UINT32)kIOReturnNotReady:      return "NotReady";
    case (UINT32)kIOReturnTimeout:       return "Timeout";
    default:                             return "Other";
    }
}
```

把 `:221` 的**函数名**改成 `runInner`，并在它前面插入薄包装（**不改函数体**，所以不需要重排缩进）：

```diff
@@ -221,7 +221,16 @@
+/* Q2：entry/exit 成对，exit 带返回值（成功也打）。真正的分派在 runInner；
+ * 隧道递归仍调 run()（见 body 里 return run(inner, &shifted, depth + 1)），
+ * 因此嵌套方法（Query 等）也是成对的。 */
+IOReturn AGXDeviceUserClient::run(UINT32 method, IOExternalMethodArguments *args, UINT32 depth)
+{
+    if (!args) return kIOReturnBadArgument;
+    const IOReturn r = runInner(method, args, depth);
+    LOG_S_INFO(TAG_GPU, "run", "exit  %s depth=%u pid=%d -> 0x%x %s\n",
+               MethodName(method), depth, pid_, (UINT32)r, ReturnName(r));
+    return r;
+}
+
-IOReturn AGXDeviceUserClient::run(UINT32 method, IOExternalMethodArguments *args, UINT32 depth)
+IOReturn AGXDeviceUserClient::runInner(UINT32 method, IOExternalMethodArguments *args, UINT32 depth)
 {
```

再把 `:226-227` 的 entry 行补上 pid / 序号，并记方法位图：

```diff
@@ -226,2 +235,3 @@
-    LOG_S_INFO(TAG_GPU, "run", "%s depth=%u in=%u out=%u\n", MethodName(method), depth,
-               (UINT32)args->structureInputSize, (UINT32)args->structureOutputSize);
+    recordMethod(method);
+    LOG_S_INFO(TAG_GPU, "run", "enter %s depth=%u pid=%d in=%u out=%u call#%u\n", MethodName(method),
+               depth, pid_, (UINT32)args->structureInputSize, (UINT32)args->structureOutputSize, calls_);
```

`externalMethod`（`:464`）里那条"仅失败才打"的日志**保留不动**：它打的是外层 selector，
和 enter/exit 的 method 号（隧道内层）不是同一个数，两条并存正好互相印证。

---

## Q3 连接/断连因果（type + pid + 存活时长）

```diff
@@ -145,11 +154,12 @@
 IOReturn AGXDeviceUserClient::clientClose()
 {
     /* ...原注释保留... */
     static UINT32 closes = 0;
     live_ = false;
+    noteClose("clientClose");
     terminate();
-    LOG_S_INFO(TAG_GPU, "life", "clientClose #%u (this client opened %u time(s))\n",
-               ++closes, opens_);
+    const UINT32 n = ++closes;
+    LOG_S_INFO(TAG_GPU, "life", "close#%u (this object opened %u time(s))\n", n, opens_);
     return kIOReturnSuccess;
 }

 void AGXDeviceUserClient::free()
 {
     live_ = false;
+    noteClose("free");           /* 覆盖不经 clientClose 的销毁路径（initWithTask 失败等） */
     IOUserClient::free();
 }
```

`noteClose` 实现（放在 Q5 的 `BuildMethodSet` 之后，因为要用 `MethodName`）：

```cpp
void AGXDeviceUserClient::noteClose(const CHAR8 *how)
{
    if (closed_ || pid_ <= 0) return;     /* pid_==0：连 initWithTask 都没成，无存活期可谈 */
    closed_ = true;
    UINT64 nsec = 0;
    absolutetime_to_nanoseconds(mach_absolute_time() - openedAt_, &nsec);
    OpenRecord *rec = OpenRecordFor(pid_, false);
    if (rec) ++rec->closes;
    CHAR8 ms[192];
    LOG_S_INFO(TAG_GPU, "life",
               "CLOSE how=%s pid=%d type=0x%x this-pid-open#%u life=%llu.%03llums calls=%u "
               "methods=[%s] pidOpens=%u pidCloses=%u\n",
               how, pid_, type_, openIndex_,
               (unsigned long long)(nsec / 1000000ull),
               (unsigned long long)((nsec % 1000000ull) / 1000ull),
               calls_, BuildMethodSet(methods_, ms, (UINT32)sizeof ms),
               rec ? rec->opens : 0u, rec ? rec->closes : 0u);
}
```

判读：`life` 只有几毫秒 + `calls=0` → 纯枚举/类型探测；`life` 几十毫秒且 `methods=[Query,...]`
→ 完整插件尝试（本次真机里就是这条路）；`how=free` 而没有 `how=clientClose` → 对象在
`is_io_service_open_extended` 里被拒后直接销毁（`:4515` MACF 那种）。

---

## Q4 "第二次 open 到底有没有发生"

在"创建 user client **之前**"留痕。`A650AcceleratorService::newUserClient` 和
`AGXAccelerator::newUserClient` 两条路都汇到 `MakeUserClient`，所以打在它第一行最省。

```diff
@@ -530,2 +539,13 @@
     if (!handler) return kIOReturnBadArgument;
     *handler = nullptr;
+    /* Q4：创建前的留痕。注意服务级 MACF（IOUserClient.cpp:4356 mac_iokit_check_open_service）
+     * 在 service->newUserClient(:4394) 之前就返回了，那种拒绝驱动侧**不可能**留痕；
+     * 能走到本行的 open 一定会留下这条。区分办法见判读清单第 2 条。 */
+    const int attemptPid = task_pid(owningTask);
+    OpenRecord *attemptRec = OpenRecordFor(attemptPid, true);
+    LOG_S_INFO(TAG_GPU, "life", "ATTEMPT#%u pid=%d type=0x%x provider=%s pidOpensSoFar=%u\n",
+               ++gOpenAttempts, attemptPid, type,
+               (provider && provider->getName()) ? provider->getName() : "-",
+               attemptRec ? attemptRec->opens : 0u);
     AGXDeviceUserClient *client = new AGXDeviceUserClient;
@@ -537,1 +547,1 @@
-        LOG_S_ERROR(TAG_GPU, "publish", "user client attach/start failed (type=0x%x)\n", type);
+        LOG_S_ERROR(TAG_GPU, "publish", "user client attach/start failed (type=0x%x pid=%d)\n", type, attemptPid);
```

`A650AcceleratorService::newUserClient`（`:545-549`）入口加一条（备用服务这条路上目前完全没有入口日志）：

```diff
@@ -545,5 +556,7 @@
 IOReturn A650AcceleratorService::newUserClient(task_t owningTask, void *securityID, UInt32 type,
                                                OSDictionary *properties, IOUserClient **handler)
 {
+    LOG_S_INFO(TAG_GPU, "life", "newUserClient(A650AcceleratorService) pid=%d type=0x%x\n",
+               task_pid(owningTask), type);
     return MakeUserClient(this, owningTask, securityID, type, properties, handler);
 }
```

`AGXAccelerator.cpp` 的入口日志**已经存在**（`:194-195` 的 `IOLog("GPU::probe AGXAccelerator::newUserClient type=0x%x (hook=%p)")`，
真机日志 `:1899/:2150` 可见），只补 pid（**需编译验证**：该 TU 目前没有 include `kern/task.h`）：

```diff
@@ -25,2 +25,3 @@
 #include <IOKit/IOLib.h>
+#include <kern/task.h>          /* task_pid() */
@@ -194,2 +195,2 @@
-	IOLog("GPU::probe AGXAccelerator::newUserClient type=0x%x (hook=%p)\n",
-	    type, (void *)gNewUserClient);
+	IOLog("GPU::probe AGXAccelerator::newUserClient type=0x%x pid=%d (hook=%p)\n",
+	    type, task_pid(owningTask), (void *)gNewUserClient);
```

---

## Q5 枚举调用计数（同一 pid 第 2 次 open 的醒目横幅）

表在 P0.2，计数在 Q1 的 `initWithTask` 里，方法位图在 Q2 的 `runInner` 里。剩下两段实现：

```cpp
/* 在 MethodName 之后（:183 之后） */
static const CHAR8 *BuildMethodSet(UINT32 bits, CHAR8 *out, UINT32 cap)
{
    UINT32 at = 0;
    if (cap == 0) return out;
    out[0] = 0;
    for (UINT32 m = 0; m < 32; m++) {
        if (!(bits & (1u << m))) continue;
        const CHAR8 *name = MethodName(m);
        while (*name && at + 2 < cap) out[at++] = *name++;
        if (at + 2 < cap) out[at++] = ',';
        out[at] = 0;
    }
    return out;
}

void AGXDeviceUserClient::recordMethod(UINT32 method)
{
    ++calls_;
    if (method < 32) methods_ |= (1u << method);
    OpenRecord *rec = OpenRecordFor(pid_, true);
    if (!rec) return;
    ++rec->calls;
    if (method < 32) rec->methods |= (1u << method);
}
```

第二/第三次 open 的横幅（接在 Q1 的 `OPEN ...` 日志之后）：

```cpp
    if (openIndex_ >= 2) {
        CHAR8 prev[192];
        LOG_S_WARN(TAG_GPU, "life",
                   "##### OPEN #%u for pid=%d: previous open type=0x%x methods=[%s]; "
                   "this open type=0x%x -> %s #####\n",
                   openIndex_, pid_, prevType, BuildMethodSet(prevMethods, prev, (UINT32)sizeof prev),
                   type_, (prevType != type_) ? "DIFFERENT TYPE (device create)"
                                              : "SAME TYPE (enumeration/reopen)");
    }
```

这正好回答 Q5：真机 `:2175-2220` 里 backboardd 连开 `0x414768f2→0x41477fff→0x41477050→…`
**每种 type 各一次且 0 次方法调用**，是"扫 type 的枚举探测"；而 `type=0x4147` 每次都跑满 6 个方法
（`:2058-2073`、`:1901-1918`），是"插件真实尝试"。补丁后这两类在同一 pid 下会被 `OPEN #N` + 横幅直接分开。

---

## 判读清单（跑完只看这几行）

1. `grep "ATTEMPT#"`：插件每次尝试一条。条数 < 插件侧 open 次数 → 有 open 在
   `mac_iokit_check_open_service`（`IOUserClient.cpp:4356`）就被拒；去 dmesg 找
   `deny(1) iokit-open-service <类名>`，**这条只有系统能打，驱动侧永远没有**。
2. `grep "iokit-open-user-client\|IOUC .*failed MACF"`：这是我们**已经创建成功**、
   在 `:4515` 被 MACF 拒。对应 `ATTEMPT`+`OPEN`+`=== IOServiceOpen` 都有、`run()` 一条没有，
   且 `CLOSE how=free`（无 `clientClose`）。真机 `:2085` 的 mediaserverd(29) 就是这一类 —— 预期、非缺陷。
3. `grep "OPEN pid="`：**没有 pid 变化的 open 计数不会说谎**。同一 pid 出现 `OPEN #2`
   → 真的发生了第二次 open（Q4 的答案）；只有 `#1` → 第二次 open 根本没到我们。
4. `grep "enter\|exit "`：`exit Query -> 0x0 Success` / `exit GetDeviceInfo -> 0x0` /
   `exit SetPriority -> 0x0` / `exit GetTimestamp -> 0x0` 全绿 → 6 个方法都成功，
   失败点在我们之外（插件/Turnip/缓存目录）。任一非成功 → 层级定死在驱动（看具体 0x%x）。
5. `grep "exit  Unknown"`：隧道 probe（`kProbe`，`in=8 out=0`）返回 0x0 才说明隧道 selector 被插件选中；
   非 0 → 插件根本没有可用的 selector 通道。
6. `grep "CLOSE"`：`life=` 几毫秒 + `calls=0` → 枚举/探测；`calls>=6` → 真实设备创建尝试。
7. 结束判据：若 backboardd 的 `type=0x4147` 尝试 6 方法全成功、`CLOSE life` 正常，
   而插件仍报 `VK_ERROR_INITIALIZATION_FAILED`（49 字符）→ 问题不在 user client 层，
   转查 `nmb_last_error()` 保留的**第一次**错误（插件 `NativeAdrenoMetalPlugin.mm:250-290`
   只留首个错误）与缓存目录 `m2v` 的 `mkdir/access` 结果。

---

## 风险与替代

1. **量**：每次尝试从 ~7 行涨到 ~14 行（6 方法 × 2 + ATTEMPT/OPEN/CLOSE）。真机样本 177 s 内 67 次 open
   → 约 +470 行；现有 msgbuf 全文仅 2614 行 / 377 KB，占比可接受，但**环形缓冲会挤掉最早的行**。
   替代：把 `exit` 从 `MASK_I` 降到 `LOG_S_DEBUG`（`MASK_D`，默认关；`DaguGpuEntry.cpp:54`
   已有 `dagu-gpu-diag=1 → SetLevel(TAG_GPU, MASK_ALL)` 这个现成开关），跑机时带 boot-arg 打开。
   或者只保留 exit 一条（entry 信息 `in/out` 挪到 exit 上），日志量直接减半 —— 判读清单不受影响。
2. **时序**：`kprintf` 是同步格式化进内核日志缓冲；本机 dump 的行间隔大量落在 ~16 ms 网格上
   （2588 个间隔的中位数 16.4 ms，但也有 865 个 <5 ms），说明**行时间戳本身只有 ~16 ms 分辨率**，
   不能拿它算微秒级开销；真正代价是每次 `kprintf` 的格式化 + 缓冲写入，外加（若串口控制台开着）
   UART 阻塞输出。这个平台是否开串口控制台，日志里**没有证据**，不做断言。
   替代：把"每方法两条"改成"每方法一条（在 exit 里带 in/out）"；或把 Q2 的 exit 降到 `MASK_D`。
3. **无锁共享表**：`gOpenTable` 用线性扫描、无锁；并发 open 可能丢一条计数（不会误判方向）。
   要严格就改用 `IOLock`/`IOCommandGate`，但那会给取证补丁引入锁序风险，不建议。
4. **`BuildMethodSet` 的位宽**：方法号 1..20（`A650Abi.h:34-53`），32 位位图够用；
   将来若出现 >31 的方法号会静默丢位 —— 已在 `if (method < 32)` 处显式挡掉。
5. **不要提交**：这是取证补丁，`ATTEMPT/OPEN/CLOSE` 三行每连接都会打，长期跑会持续刷日志；
   定位完应整体回退，或按第 1 条的替代方案降级。
