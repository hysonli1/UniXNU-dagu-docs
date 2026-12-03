# UFS 启动路径块 I/O 定性报告：`NativeUfs::startRoot()` 之后的那次 I/O

- 日期：2026-12-04
- 问题：v5（只写）开机正常、v6（加读）启动即崩、把读挪进线程（fl08）仍崩，为什么？
- 结论级别：**[code]** = 源码行；**[disk]** = 盘上字节/工件；**[screen]** = 用户口述屏幕文本（单源，无工件）；**[inference]** = 由前三者推得；**[未确认]**。
- 路径约定：相对工作区根 `/Users/lihaisong/Desktop/work/unixnu/unixnu-dagu`。
- 源码坐标：**v5 = 工作树 = 当前 HEAD `f4a9a1f`（2026-12-04 08:08）** 的 `UniXNU-dagu/package/BootLog.cpp`（`version=5`，`:118`，369 行）；**v6 = 提交 `8b15aa1`（2026-12-04 07:40:52，fl08 那版）里的同名文件**，本文记作 `BootLog.cpp@HEAD`（该 commit 虽已被 `f4a9a1f` 取代，对象仍在：`git show 8b15aa1:package/BootLog.cpp`）。它与 `UniXNU-dagu/_work/patches-proposed/bootlog-v6-wip.cpp` **逐字节相同**（768 行，`cmp` 无差异），后者可当稳定副本用。

---

## 0. 五条结论（先看这里）

1. **调用点不在 `startRoot()` 里面。** `boot_log_tick(0)`/`boot_log_mark_boot()` 在 `NativeUfs::startRoot()` **返回之后**、同一个 `bsd_init` 线程上：`NativeUfs.cpp:3144`、`:3147`，而 `startRoot` 的返回点在 `:3283`。所以"startRoot 同步路径里不能做 I/O"这个提法与代码不符——该时刻 UFS 传输**已全部就绪**（`gHost.ready` 在 `:1471`，中断在 `:1472`），且**同一线程在同一函数里已经用 `hostRead4k` 读过盘**（`:3167` → `RootLayout.h:65/100/152`）。⇒ `PLAN.md:192` 的归因（"媒体在驱动未完全启动时不可读"）与代码冲突，应撤销。

2. **读与写在传输层没有"读额外需要的前提"。** 两条路径共用同一套前置（`gHost.ready`、slot 池、`gHost.lock`、DMA 区、SMMU bypass、队列已启动），差别只有三处：UTRD 方向位（`RootCommands.h:139`）、完成后对设备写入的缓冲做 invalidate（`:195`）、以及写多一道窗口检查（`:556` vs `:486-489`）。⇒ "v5 写没事、读会死"在**机制**上不成立。

3. **真正的差别是"批量拷贝的方向"：写把调用者的缓冲当源，读把调用者的缓冲当目的。** `hostRead4k` 的 staged 回退**无条件** `memcpy(dst, slot.data, blocks * 4096)`（`RootCommands.h:514`），而 BootLog v6 三处读传进去的目的缓冲都只是 **256 字节**的 `struct boot_log_header`（`BootLog.cpp@HEAD:455` 是**局部变量**，`:368`/`:391` 是 static）。⇒ 一次 4 KiB 读会**越界写 3840 字节**，落在 writer 线程的内核栈上即致命。写路径反过来是"越界**读**"（`RootCommands.h:573`），良性——这正是 v5 只写不死、v6 一读就死的原因。

4. **fl08 修不掉是这个原因：** 它只把读从"调用栈"搬到"另一个线程 + 200 ms"（`BootLog.cpp@HEAD:558-559`），**读进 256 字节缓冲这件事没变**；而 `boot_log_tick()` 在 `mark_boot()` **之前**（`NativeUfs.cpp:3144` vs `:3147`）就把线程建好了，`+200 ms` 仍落在 `bsd_init` 的时间窗内。⇒ 延迟与 `canRead` 门控都没有触及缺陷点。

5. **fl07 的盘证据把崩溃点钉死在"第一次 block0 写之前"。** `gen/bootlog/` 里 fl07 之后的三次导出与 fl06 那次**逐字节相同**（四个 32 MiB `log.bin`，sha256 全为 `bc42a3e46cba7548…`，header 仍是 `version=5 boot_id=1103573496 state=2 rounds=459 uptime_s=191`）⇒ 那几次启动**一个字节都没写进窗口**。v6 在 `commit_header()` 里是"先读、再写"（`BootLog.cpp@HEAD:371` → `:388`），所以"读崩了、写从未发生"与盘面完全自洽。

---

## 1. 证据基线（谁是谁，别搞混）

| 工件 | 身份 | 证据 |
|---|---|---|
| 工作树 `package/BootLog.cpp` | **v5**：open+write+sync，无读、无状态块、无备份槽 | `:118 h.version = 5`；`git diff` 显示相对 HEAD 删了 501 行 |
| `BootLog.cpp@HEAD`（=`8b15aa1:package/BootLog.cpp`=`_work/patches-proposed/bootlog-v6-wip.cpp`） | **v6**：环形流 + 状态块 273 + 双槽提交 + 回读校验 | `@HEAD:425 h.version = 6`；`@HEAD:67-68` 定义 `LogStateFirst=273`/`LogBackupFirst=274` |
| fl06 镜像 | `gen/img/boot-fl06-20261204-0510.img`，mtime 12-04 05:06 | `ls -la gen/img` |
| fl07 镜像 | `gen/img/boot-fl07-20261204-0715.img`，mtime **07:02**，源码**未入库** | 同上；HEAD commit 时间 07:40:52 ⇒ fl07 用的是 commit 之前的 v6 |
| fl08 镜像 | `gen/img/boot-fl08-20261204-0745.img`，mtime **07:40**，源码**≈ HEAD** | 同上 |

⚠️ **fl07/fl08 的确切源码不可得**（只在构建时存在于工作树，未被提交）。凡引用"v6 的行号"都是 HEAD 版；HEAD 里作者自己写明 fl07 的首版在 `boot_log_prepare()` 里就做读（`@HEAD:359-364` 注释："the first v6 cut read here and the machine panicked right after 'NativeRamBlock: driver started'"）。这条注释是**作者陈述**，不是 diff，本文按"未确认"处理。

**屏幕证据的判别力有限**（两行 IOLog 有确定出处，第三行没有）：

| 屏幕行 | 出处 | 说明 |
|---|---|---|
| `NativeUfs: driver started` | `NativeUfs.cpp:3121` | IOLog 同步上屏 |
| `NativeRamBlock: driver started` | `NativeUfs.cpp:3137` | 同上 |
| `MACH Reboot` | `osfmk/arm64/machine_routines.c:804`（`halt_all_cpus`） | **panic 与正常重启共用**，判别力为零（`_work/reports/log-forensics.md:252-255`） |

外加一条会影响判读的事实：本板 **`panic_screen` 未开**（`board.toml:245-247` 注释），所以"屏幕没有 panic 文本"**不能**用来排除 panic。

---

## 2. Q1 调用链、IOKit 阶段、就绪顺序

### 2.1 调用链（逐行）

```
bsd/kern/bsd_init.c  vfsinit() 之后                     patches/xnu/dagu-source-storage-runtime.patch:791-796
└─ native_source_storage_start()                         NativeUfs.cpp:3097
   ├─ OSKextLoadKextWithIdentifier(IOStorageFamily)      :3104
   ├─ preModLoad / native_storage_*_init / postModLoad   :3107-3112   （类注册，无 I/O）
   ├─ waitForMatchingService(IOPlatformExpertDevice)     :3115-3117
   ├─ driver->init / ->attach / ->start                  :3118-3121   ← 手工启动，不是 IOKit 匹配
   │  └─ NativeUfs::start                                :2888
   │     └─ startRoot(provider)                          :3156
   │        ├─ hostBringUp()                             :3163   ← 全部传输初始化
   │        ├─ findRootLayout()                          :3167   ← 已经 hostRead4k 读盘
   │        ├─ gStoreGeometry = …                         :3182
   │        ├─ IOService::start(provider)                :3186   ← 基类，见下
   │        └─ ufsPrepareRootWindows → publishThread     :3270-3283
   ├─ NativeRamBlock init/attach/start                   :3126-3140
   ├─ boot_log_tick(0)                                   :3144   ← 建线程 + 2×1 MiB
   └─ boot_log_mark_boot()                               :3147   ← 第一次 log 窗口 I/O
```

- 返回点：`startRoot` 在 `:3283 return true`；`:3144`/`:3147` 与它同为 `native_source_storage_start` 的语句，**同一线程、同一栈**，`startRoot` 已完全返回。
- **IOKit 阶段**：这一步**不是** `IOService::start()` 上下文，也不是匹配后的 `probe/attach/start` 链；它是 `bsd_init` 手工 `init/attach/start`（`:3118-3121`）。其中 `startRoot` 内的 `IOService::start(provider)`（`:3186`）在 XNU b7545ced 里是**空基类**：`IOService::start(IOService*) { return true; }`（`out/feeds/xnu-b7545ced/iokit/Kernel/IOService.cpp:768-772`），**不代表服务已发布**；发布发生在 `NativeUfsBlock::start()` 的 `registerService()`（`NativeUfs.cpp:2460`），由 `publishThread`（`:2739`，`:3261` 创建）异步完成。
- 另一个决定性事实：`publishThread` **不做块 I/O**，它只在 IOMedia 平面里轮询找卷（`:2760-2769`）。⇒ `mark_boot` 时刻，UFS 上只有内核日志 writer 一个写入者/读者。

### 2.2 `hostBringUp()` 的初始化先后（`NativeUfs.cpp:1230-1475`）

| 步 | 做什么 | 行 |
|---|---|---|
| 1 | 拦早退：`gHost.poisoned` / `gHost.ready` | 1230-1235 |
| 2 | 映射 HC 寄存器窗 | 1238 |
| 3 | `gHost.lock = IOLockAlloc()`（命令槽池的锁） | 1255 |
| 4 | 连续 DMA 区（1 次分配，16/8/1 槽三档）+ 物理连续性校验 | 1259-1279 |
| 5 | 槽几何 + `hostSlotsInit` + `hostSlotGeometryRegionA` | 1282-1285 |
| 6 | 清零 + `cacheCivac` | 1286-1287 |
| 7 | `hostStopQueue` → `smmuBypassStream(0x0e0,…)` → `gHost.smmu` | 1290-1292 |
| 8 | `gDmaLimit` 计算 + `hostSlotsUpgrade` + `hostStartQueue` | 1437-1438 |
| 9 | NOP OUT（传输自证） | 1441 |
| 10 | Query READ ATTRIBUTE(bPWRMode) | 1448 |
| 11 | 需要时 START STOP UNIT + `IOSleep(50)`（唤醒介质） | 1459-1464 |
| 12 | TEST UNIT READY 循环（20 次 × 10 ms）→ **`gHost.ready = true`** | 1466-1471 |
| 13 | `hostEnableInterrupt()`（SPI 265 挂接） | 1472 |

**唯一硬门是 `gHost.ready`**：`hostRead4k` 第一句就是 `if (!gHost.ready || …) return kIOReturnBadArgument;`（`RootCommands.h:486-489`），`hostWrite4k` 同（`:556`），`hostSyncCache` 同（`:589`）。
⇒ **"哪个点之后做 I/O 才安全"：`:1471` 之后。** 这不是推理，是代码的准入条件；而且 `:1471` 之后**同一线程立刻就用上了**：`findRootLayout`（`:3167`）内部三次 `hostRead4k`（`RootLayout.h:65`、`:100`、`:152`），读 GPT 头、GPT 条目表、userdata 首块，并做 CRC 校验（`RootLayout.h:41-59`）。日志窗口的写入窗口还要求 `gStoreGeometry`（`:3182`）与 `native_ufs_log_open`（`:1775-1812`，内部再查一次 `gHost.ready`，`:1780`）——两者都在 `:3147` 之前完成。

### 2.3 此刻"没就绪"的只有跟块 I/O 无关的东西

- IOKit 发布/匹配（`registerService` 在 publish 线程里异步做，`NativeUfs.cpp:2460`）；
- 用户态；
- `panic_screen`（`board.toml:245-247`，本板未开）——影响的是**判读**，不是 I/O；
- 多核：本板 `smp=0`（`board.toml:217`）⇒ writer 线程与 `bsd_init` 线程在同一条 CPU 上靠抢占交错，这一点对第 4 节很关键。

---

## 3. Q2 读与写的实现差异（逐项）

| 维度 | 写 `hostWrite4k` | 读 `hostRead4k` |
|---|---|---|
| 入口 | `RootCommands.h:554` | `:484` |
| 准入 | `!gHost.ready` / `!src` / `!blocks` / `blocks > kXferMax/4096` / `lun != 0` / **`!hostInWindow(lba,blocks)`** `:556` | `!gHost.ready` / `!dst` / `!blocks` / LBA 溢出 `:486`（**无窗口检查**） |
| 零拷贝 PRDT | `hostBuildPrds(src,…)` `:560` | `hostBuildPrds(dst,…)` `:490` |
| 调用者缓冲的角色 | **源**：`memcpy(slot.data, src, blocks*4096)` `:573` | **目的**：`memcpy(dst, slot.data, blocks*4096)` `:514` |
| UTRD 方向 | `direction=1` → `words[0] |= 1<<25` `:129` | `direction=2` → `words[0] |= 2<<25` `:129` |
| doorbell 前缓存维护 | `cacheCivac(src, dataBytes)` `:153` | `cacheCivac(dst, dataBytes)` `:153` |
| 完成后缓存维护 | **无**（设备不写这块数据，`:158-162` 注释） | `cacheInvalidate(slot.data, dataBytes)` `:190` |
| 完成等待 | `hostAwait`→`pollUfsTransfer` / `hostWaitCompletion`（自旋 `gSpinUs=200` → IODelay → `assert_wait_timeout`）`RootCommands.h:383`、`:1063` | **完全相同** |
| 超时 | 2 s `:579` | 1 s `:510` |
| BUSY 重试 | `hostRetryable` `:580` | `:511` |
| 错误后果 | `hostAwait` 失败 → `gHost.poisoned=true; gHost.ready=false` `:185-187` | 同一段代码 `:185-187` |

**补充（行号已核对）**：`hostRead4k` 定义 `:484`、准入 `:486`、staged 拷贝 `:514`；`hostWrite4k` 定义 `:554`、准入 `:556`、staged 拷贝 `:573`；`hostInWindow` `:537-541`；`hostSyncCache` `:587-589`。另：`sizeof(struct boot_log_header)` **v6 = 256 B、v5 = 168 B** —— 已把两版 struct 各自单独编译核实（`cc` + `sizeof`），不是目测。
**结论（[code]）**：读路径**没有**任何写在路径之外的前提。它额外"需要"的东西只有一条，而且是接口契约层面的、v6 违反了它：

> `native_ufs_log_read(rel, blocks, dst)` 的 `dst` 必须能容纳 `blocks × 4096` 字节（`NativeUfs.cpp:1821-1832` 直接把 `dst` 交给 `hostRead4k`；`RootCommands.h:514` 无条件按 `blocks*4096` 拷贝）。

BootLog v6 的调用者违反了这个契约，见第 4 节。这同时解释了"为什么 v5 的写没事"：写路径里调用者缓冲只被**读**（`RootCommands.h:573`），越界读在内核里不会立刻出事；读路径里同一块内存被**写**（`:514`），越界写会破坏内核栈。

---

## 4. Q3 fl08 为什么还崩：v6 在同步路径上多了什么，逐项判死

### 4.1 增量清单（v6 相对 v5，全部带行号）

| # | v6 增量 | 行 | 是"读"还是"写" | 会不会在 fl08 的启动窗内执行 |
|---|---|---|---|---|
| A | `native_ufs_log_read(0,1,&prev)`（首版在 `prepare`/`commit_header` 里） | `@HEAD:371`（另有 `:392` 回读） | 读 | fl07：会；**fl08：`mark_boot` 里被 `canRead` 挡掉**（`:365`，此时 `boot_log_prev_loaded==0`） |
| B | `boot_log_load_prev()` 里的读 | `@HEAD:451-459`，调用点 `:559` | 读 | **fl08：会，且在 `+200 ms`**（`:558`）——`boot_log_tick` 在 `mark_boot` 之前就建了线程（`NativeUfs.cpp:3144` vs `:3147`） |
| C | 状态块写（block 273）+ 额外 sync | `@HEAD:237-260`，`mark_boot` 调用点 `:541` | 写 | 会 |
| D | `commit_header` 内多一次 sync（`mark_boot` 自己再 sync 一次） | `@HEAD:389` + `:540` | 同步命令 | 会（v5 只有 1 次：`:173-174`） |
| E | 备份槽写 block 274 | `@HEAD:376` | 写 | fl08：不会（`havePrimary` 需要先读到合法主槽） |
| F | `volatile` 头字段次序 / CRC / COMT | `@HEAD:346-405` | 纯内存 | 会，无 I/O |
| G | 第二块 1 MiB `IOMallocAligned` | v5 也有：`BootLog.cpp:363`、`:365` | 内存 | **fl06 就带着它跑通了** ⇒ 用盘证据排除 |
| H | weak import 新符号 `native_ufs_log_read` | `@HEAD:50`；定义 `NativeUfs.cpp:1821` | 链接 | 若解析失败只会让 `canRead=0`（`:365`）⇒ 降级不崩 |
| I | `boot_log_tick` 里新增 `crash_dump_tick(0)` | `@HEAD:757` | 建线程 | 需 boot arg `dagu-dump-crashes=1`（`CrashDump.cpp:381`、arg 门 `:388-390`）；`board.toml:189-217` 的 `kernel_args` **没有**该键 ⇒ 本次是 no-op |

### 4.2 能不能判死

- **G（额外 1 MiB）、H（新符号）、I（crash_dump_tick）可以排除**：G 被 fl06 的真机盘证据排除；H 只会降级；I 需要未设置的 boot arg（`board.toml:189-217`，且 `CrashDump.cpp:388-390` 先判 arg 再建线程）。
- **E 可以排除**：它排在 A 之后，且 fl08 的 `canRead==0` 时不会发生（`@HEAD:365`、`:371-378`）。
- **D 无法判死**：多一次 SYNCHRONIZE CACHE 在代码里没有任何额外前提（`RootCommands.h:587-601`，与 v5 同一条命令）；但也没有任何证据证明它绝对安全——只能说"与 v5 同类、次数 +2"。
- **C 无法判死，且有一个可证的真缺陷**：`boot_log_write_state()` 把 `&b`（`struct boot_log_state_block`，**72 字节**）当作 1 个块（4096 字节）的源传给 `native_ufs_log_write`（`@HEAD:255`）→ `hostWrite4k` 会 `memcpy(slot.data, &b, 4096)`（`RootCommands.h:573`），**越界读 4024 字节**。同一毛病 v5 也有（header **168 B** → 越界 3928 B，`BootLog.cpp:173`；`sizeof` 已用编译器核实），而 fl06 证明它无害 ⇒ 它是缺陷，但不是"这一版才出现"的死因。
- **A / B 是唯一能解释"两次都死、且死法一致"的项**，机制见 4.3。

### 4.3 唯一有代码级因果链的项：读进 256 字节的缓冲

```
BootLog.cpp@HEAD:455   struct boot_log_header prev;              ← 写入者的内核栈，sizeof = 256 B
BootLog.cpp@HEAD:458   native_ufs_log_read(0, 1, &prev)
NativeUfs.cpp:1821-1832  → hostRead4k(0, gLogRegionFirst + rel, 1, dst)
RootCommands.h:490     hostBuildPrds(&prev, 4096, …) → 0（栈地址不是页对齐，且不在 DMA 映射里）
RootCommands.h:514     memcpy(dst, slot.data, blocks * 4096)     ← 往 256 B 的对象里写 4096 B
```

- 越界量 = **3840 字节**；在 writer 线程的 16 KiB 内核栈上，这覆盖 `boot_log_load_prev` 的返回地址与 `writer()` 的栈帧（栈向上是调用者）⇒ 下一次 `ret` 就是野地址。这与"打完 `NativeRamBlock: driver started` 之后没有下一行 IOLog"完全一致。
- 同一缺陷的另外两处落在 `.bss`/静态区：`@HEAD:368 static struct boot_log_header backup;`、`:391 static … verify;` ⇒ 越界写 3840 字节进静态区，可能顺带打掉相邻的 `boot_log_live`/`boot_log_buffer` 指针（`@HEAD:131-140` 一带），后果是随后的写用野指针当**源**去 `memcpy`（内存类故障 → 数据中止 → panic）。
- **为什么合成测试没抓到**：宿主桩同样是 `memcpy(dst, g_window + rel*4096ull, blocks*4096ull)`（`_work/tools/forensics/bootlog-tools/hosted/test.cpp:28-33`），而且宿主测试只调 `boot_log_mark_boot()`（`test.cpp:151`），`boot_log_load_prev()` 是静态函数、只有 writer 线程会调 ⇒ **读路径在宿主上从未被执行**。`PLAN.md` 里"合成窗口端到端通过"（07:15 条）覆盖的是写路径。
- **为什么 fl08 的修法无效**：`canRead`（`@HEAD:365`）只是跳过 `mark_boot` 里的读；`boot_log_load_prev()`（`:559`）的读照旧执行，只晚了 200 ms，而 200 ms 之后 `bsd_init` 还在跑（root 挂在 60 s 量级完成，见 `_work/modules/bringup/status.md:29` 的 `mount-complete 68.23 s`）⇒ **读没有离开启动窗，只是换了个线程**。
- 附带的设计缺陷（同样 [code]，值得一起改）：门控判据是"一个被别的线程随手置位的标志"（`@HEAD:365`、`:452-453`），**不是** `current_thread() == writer`。`boot_log_tick` 先建线程（`NativeUfs.cpp:3144`）再 `mark_boot`（`:3147`），所以 `prev_loaded` 随时可能在线程里被置 1，`mark_boot` 里那次 `commit_header` 就可能在别的时序下重新拿到 `canRead=1`。

### 4.4 用盘面区分"fl08 死在哪一段"（下一次插卡前先做，30 秒）

现在的 4 份窗口镜像都还是 fl06 的（sha256 `bc42a3e4…`）。**只要再 `dd` 一次窗口第 0 块**（`_work/tools/forensics/bootlog-tools/read-state-block.py` 或 `pull-bootlog.py`），按 header 分支即可判定：

| 看到什么 | 说明 |
|---|---|
| 仍 `version=5 / state=2 / rounds=459`（即那 4 份的 sha256） | fl08 连 block0 都没写成功 ⇒ 与 fl07 同因，死在写之前（本次启动里唯一的读就是 B，`+200 ms`） |
| `version=6 / state=1 / rounds=0 / msg_bytes=0` | `mark_boot` 的写**成功了** ⇒ 崩在 `+200 ms` 的 B（`load_prev` 的越界写）或其后；A/C/D 被排除 |
| `version=6 / state=2 / rounds>0` | 崩在后续轮次（B 已越界成功过，靠运气没死） |
| `version=6 / state=4..6` | 走的是 panic 通道（`@HEAD:627`、`:677`、`:744`） |

### 4.5 下一版加什么日志能定位（不改交付文件，只给改法）

一条自增编号 + 一个返回值，插在**同步段**（`NativeUfs.cpp:3144-3147` 之间，共 9 个点），本板 IOLog 同步上屏（证据：`:3121`、`:3137` 两行确实出现在屏幕上）：

```c
/* NativeUfs.cpp 3144 之后 */ IOLog("[bl] s0 tick done\n");
/* BootLog.cpp@HEAD:408 进 prepare */ IOLog("[bl] s1\n");
/* @HEAD:410 分配完 */                IOLog("[bl] s2\n");
/* @HEAD:412 open 返回 */             IOLog("[bl] s3 why=%s\n", why);
/* @HEAD:365 门控 */                  IOLog("[bl] s4 canRead=%d\n", canRead);
/* @HEAD:388 写前 */                  IOLog("[bl] s5\n");
/* @HEAD:389 写后 */                  IOLog("[bl] s6 w=%d\n", w);
/* @HEAD:389 sync */                  IOLog("[bl] s7 s=%d\n", s);
/* @HEAD:541 状态块 */               IOLog("[bl] s8 st=%d\n", st);
```
屏上停在哪一号就是哪一句；同时这些行会进 msgbuf，下一次导出能二次确认。若不想动 9 处，最小可用版只要 3 处：`s1`（进 prepare）、`s5`（第一次 block0 写之前）、`s6`（写之后）——它足以把 4.4 的三分支缩到一处。

---

## 5. Q4 正确设计：writer 怎么安全启动

### 5.1 参考项目的事实（先把"抄调用点"这条路堵死）

- `TbNativeRootLogStart()` 在参考仓里**没有调用者**：全仓 `grep -rn TbNativeRootLogStart` 只命中定义本身 `package/RootLog/RootLog.h:130`。它被登记为 `journal-common-source` 通用源码（`upstream/source-manifest.json:718-724`），设备专属绑定不入库（`porting.toml:268`："通用 RootLog 源码公开，设备专属令牌和分区绑定保留本地"）⇒ **我们无法从参考项目抄一个"从哪个上下文调用"的答案**。
- 但它的**结构**可抄，且信息量很大（`package/RootLog/RootLog.h`）：
  1. 先 **bind**：纯校验、不做写，几十次 `hostRead4k` 读 GPT/分区/日志文件（`:41-73`），任何一步不符就返回带编号的 stage（`:44` 起每个 `return N`），`TbNativeRootLogStart` 把这个编号 IOLog 出来并**永久放弃、不重试**（`:136-144`）。
  2. 再**同步做第一次 checkpoint**：注释写明 "Initial checkpoint is synchronous before root publication"（`:113`）——参考实现**也是**在 owner 的 start 路径里同步做第一次 I/O，而且**它读**。
  3. 最后才 `kernel_thread_start`（`:139-146`），worker 有**有限轮预算**：90 轮、早 2 s 晚 9 s、600 s 封顶（`RecorderPolicy.h:8-14`），到点自行退出。
  4. 写路径被传输层闸门锁死：单块、FUA、只允许窗口内、只在 `gTbLogWritesArmed` 为真时（`WriteGate.h:9-21`；`RootLog.h:23-27` 的 `tbLogWrite` 固定 `hostWrite4k(..., true)`）。
  5. 头部注释："Only this worker writes; every command uses the production gHost.lock. **No panic/interrupt I/O, retries, reset or media publish.**"（`RootLog.h:2-4`）。
- ⇒ 参考实现的"安全"不来自"把时间往后挪"，来自 **①先校验再动盘 ②写路径闸门 ③预算有限、失败即停**。

### 5.2 两个候选

**候选 A（推荐）：调用点不动，把"读"改成安全形态，v6 增强全部进线程。**

- 同步段只保留 v5 的两条（`BootLog.cpp:173-174` 的语义）：一次 block0 写 + 一次 sync，无读、无 273、无备份槽。这一段有 fl06 真机背书。
- v6 的读（A/B）、备份槽（E）、回读校验全部移进 writer 线程，**且先修缓冲**：每次读用一块 4 KiB 静态缓冲再 `memcpy(sizeof h)`；或更干净——在 `NativeUfs.cpp` 侧新增 `native_ufs_log_read_into(rel, blocks, dst, dstBytes)`，内部读进 `slot.data` 后只拷 `dstBytes`。
- 线程启动后不要用 `IOSleep(200)` 抢跑；用"本轮已成功提交过一次"作为开读条件，再按参考实现给有限预算。
- 优点：动到的每一处都在**已被 fl06 证明**的上下文里；不需要新的跨子系统顺序。缺点：`mark_boot` 里没有上一轮 header，`boot_index/prev_state` 要等线程起来才有（这正是 fl06 已有的状态）。

**候选 B：把 `mark_boot` 整个搬到更晚的 IOService（例如 `DaguGpuBringUpService::start()` 或 `IOService::registerService` 之后）。**

- 优点：字面上"更晚"。
- 缺点（有代码依据，不是口味问题）：① 本仓已明确写了"存储驱动与图形子系统之间没有任何符号或执行顺序关系"（`NativeUfs.cpp:3149-3155`、`package/Gpu/ARCHITECTURE.md` §11.1），把日志可用性绑到 GPU 上是反向耦合；② 它**不解决**本节的真问题——读进 256 字节缓冲的越界写跟"什么时候"无关（4.3）；③ 参考项目也没有这么做（第一次 I/O 是同步的，`RootLog.h:113`）。
- ⇒ **不推荐**。它只会把"启动即崩"换成"启动后某处崩"，且更难定位。

### 5.3 落到"改哪一行"

（前提：先把 v6 恢复回来。当前工作树是 v5。）

1. **必修（真 bug，与 fl07/fl08 直接相关）**：`package/BootLog.cpp@HEAD:455-458`、`:368-371`、`:391-394` —— 三处 `native_ufs_log_read` 的目的缓冲改成 4 KiB 缓冲 + `memcpy(sizeof)`。**这一处不改，读在哪跑都会崩。**
2. **必修（同步段缩回 v5 语义）**：`package/BootLog.cpp@HEAD:539-541`（`commit_header(StBootStarted)` + `sync` + `boot_log_write_state`）→ 改成与 `BootLog.cpp:173-174` 等价的"一次写 + 一次 sync"。
3. **必修（门控改为身份判据）**：`@HEAD:365` 的 `canRead` 从"标志位"改成"当前线程 + 已提交过一轮"，或干脆删掉 `mark_boot` 里的读（第 2 条已经删了）。
4. **必修（写路径的越界读，虽良性但会污染块尾）**：`@HEAD:255` 与 `:388` 把 `&b`/`live` 换成 4 KiB 零填充缓冲。
5. **建议（对齐参考实现）**：`@HEAD:558-559` 的 `IOSleep(200)` 改为"首轮提交成功后"，并给 writer 一个有限预算（`RecorderPolicy.h:8-14` 的量级）；`@HEAD:756-768` 的 `IOMallocAligned` 两次失败都直接 return，应记一行拒绝原因（现在静默）。

---

## 6. 安全 I/O 时间线（哪个阶段能做什么）

| 阶段 | 位置 | 允许 | 证据 | 不允许 |
|---|---|---|---|---|
| ① `vfsinit()` 之后、`native_source_storage_start` 之前 | `bsd_init.c`（patch `:791-796`） | 无 UFS | 类还没注册 | 任何 `native_ufs_*` |
| ② 类注册 | `NativeUfs.cpp:3104-3112` | 无 UFS | 只有 OSKext/OSMetaClass 调用 | — |
| ③ `hostBringUp` 进行中 | `:1238-1470` | **只有它自己的** bring-up 命令（NOP/Query/SSU/TUR） | 槽池/锁/队列按顺序建立 | 别的线程插进来做 I/O |
| ④ **`gHost.ready=true`（`:1471`）到 `gStoreGeometry` 赋值（`:3182`）之前** | | 读任意 LBA（`hostRead4k`），但**无写窗口**：`hostInWindow` 全假（`RootCommands.h:537-541`、`hostWrite4k` 准入 `:556`） | `findRootLayout` 就是在这个区间读的（`:3167`） | 写 |
| ⑤ `:3182` 之后 | | 读 + 写（仅 `[gLogRegionFirst-kExportBlocks, +kLogRegionBlocks)` 窗口，`NativeUfs.cpp:1790`）+ SYNC | `native_ufs_log_open` 打开窗口 | 窗口外写 |
| ⑥ `startRoot` 返回后（`:3144`/`:3147`） | | ⑤ 的全部——**v5 在这里写+同步，fl06 已证明成功** | 盘上 fl06 的 `state=2 rounds=459` | 用小于 `blocks*4096` 的缓冲做 `native_ufs_log_read` |
| ⑦ writer 线程运行期 | `BootLog.cpp@HEAD:547-616` | 同上（＋读，前提是缓冲够大） | 参考实现同样在线程里做（`RootLog.h:113-146`） | 在持有 `gHost.lock` 时重入（`RootCommands.h:383`、`:423`） |
| ⑧ panic 路径 | `BootLog.cpp:250-294`、`NativeUfs.cpp:1890` | 只轮询、不等待锁（`RootCommands.h:392-411`、`:434-436`） | 已实现 | 新的分配/新线程 |

---

## 7. Q5 最小安全版（回退保护）：能拿到什么证据

**做法**：保持工作树现状（v5）不动，把 v6 的全部增强放进 writer 线程，**线程启动后延迟到 60 s 再开 v6 逻辑**（读上一轮 header、备份槽、状态块、回读校验），且第 5.3 条的 1/4 两条必须先修（否则 60 s 后照样越界）。

**能拿到**：
- 崩溃前的**全部控制台输出**：msg 区每 400 ms 一轮（`BootLog.cpp:217`、`:243`），`header.msg_bytes` 与 `rounds` 让"死在多少秒"可量化（fl06 的 `rounds=459/uptime=191` 就是这么读出来的）；
- **panic 是否发生**：`state=5`（`BootLog.cpp:287`）与 msg 区里的 `[boot_log] panic flush:`（`:269-270`）；panic 通道不依赖 60 s 延迟；
- **这一轮 boot 的锚点**：`state=1 / rounds=0`（`:170-171`），把"上次是崩的还是干净的"变成一个可读字段；
- 心跳：`dagu-watch=1` 每 5 s 一行（`BootLog.cpp:209`），用来区分"安静"与"挂死"。

**拿不到**：
- `boot_index / prev_state / prev_uptime_s`（v6 的 `@HEAD:459-470`）——即"上一次启动是不是崩的"这条链，60 s 内崩就没有；
- 双槽 A/B 的防撕证据（`@HEAD:346-405`）与状态块（`@HEAD:237-260`）的秒级进度；**若崩溃发生在 60 s 内，当轮一条也不会有**（这正是 fl07/fl08 现在的状态：盘面停在 fl06）。
- 好消息：`v5` 的 `state=1` 写入发生在启动最早期，**"我们到底走到 mark_boot 了没有"这个最关键的事实不需要等 60 s**。

---

## 8. 未确认清单（不要当成结论用）

1. fl07 首版与 fl08 的确切源码**不在当前 HEAD 里**（`8b15aa1` 保留了 fl08 版，`f4a9a1f` 又退回 v5；fl07 的行为只能由 `8b15aa1` 里 `@HEAD:359-364` 的作者注释描述）。
2. `gen/bootlog/untagged-072559`、`untagged-072609` 两次导出与"当时设备正在跑 fl07 镜像"之间**缺一份时间戳记录**；本文的推理依赖"07:02 之后那几次启动用的是 fl07 镜像"这一环（镜像时间 07:02、导出时间 07:25/07:26、HEAD 提交 07:40 —— 顺序自洽但不是直接证据）。
3. fl08 之后**没有任何导出工件**（`gen/bootlog` 最后一个目录仍是 07:26，fl08 镜像 07:40）⇒ "fl08 仍崩"目前只有 `[screen]` 单源；第 4.4 节的 `dd` 是把它变成盘证据的最便宜办法。
4. 屏幕三行的原始字节从未被保存（与 `_work/reports/log-forensics.md:261` 同一缺口）。
5. 崩溃是 panic、还是挂死后复位：屏幕无 panic 文本，但本板 `panic_screen` 未开（`board.toml:245-247`）⇒ **不能据此排除 panic**。
6. `static` 那两处越界写是否恰好打掉 `boot_log_live` 等相邻符号，取决于链接后的 `.bss` 布局（未在产物上核对过 `nm` 偏移）；栈上那一处（`@HEAD:455`）不需要这个前提即可致命。
