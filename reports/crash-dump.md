# 用户态崩溃报告（.ips）搬进明文日志窗口

状态：已实现，host 编译/符号校验通过；内核全量构建**未跑**（本任务禁止 `build-all.sh`）。
目标：`Process[213] crashed: backboardd`（16 次建出后 1.4~2.0 s 必现）的 `.ips`（异常类型 + 崩溃线程栈），
在 **APFS Data 卷加密、TWRP 读不了** 的前提下，靠"运行中的内核"把它写进已有明文窗口，回 TWRP `dd` 取出。

改动清单：

| 文件 | 改了什么 |
|---|---|
| `package/CrashDump.cpp` | **新增**。搬运器：boot arg 门控、kernel thread、列目录、选报告、读、截断。 |
| `package/BootLog.cpp` | `boot_log_slot_publish()`（`package/BootLog.cpp:145`）+ `boot_log_tick()` 里挂 `crash_dump_tick()`（`:409`）。msg 区零改动。 |
| `scripts/build-native-ufs-dagu.py` | 编译 `CrashDump.o` 并放进 `libShengUfs.a`（`:178-197`、`:231`）。**不是** `build-dagu-gpu-kernel.py`（见 §2.1）。 |
| `_work/reports/crash-dump.md` | 本文。 |

`UniXNU/` 零修改；未 `git add`/`commit`。

---

## 0. TWRP 一行命令（先给结论）

```sh
# 整个窗口 32 MiB（first_lba 与 14/14 历史工件一致，见 §6）
dd if=/dev/block/by-name/unixnu of=/tmp/bootlog.bin bs=4096 skip=30641920 count=8192
# 只要 slot 区（窗口第 257 块起 16 块 = 64 KiB）外加还原 .ips
dd if=/dev/block/by-name/unixnu of=/tmp/slot.bin bs=4096 skip=30642177 count=16
python3 -c "b=open('/tmp/slot.bin','rb').read();print(b[:64].split(b'\0')[0].decode());open('/tmp/crash.ips','wb').write(b[64:].split(b'\x00')[0])"
```

`skip` 换算公式（**code_fact**，依据 `board.toml:346-348` 的 `lba_bytes = 4096` 与 `NativeUfs.cpp:1788-1794`）：

```
盘上字节偏移 = (first_lba + 窗口内块号) * 4096
slot 区第 k 块字节偏移 = (first_lba + slot_first + k) * 4096 ,  k = 0..15
        = (30641920 + 257 + k) * 4096 = 125510356992 + k*4096
名字记录 = slot 区偏移 0..63；正文 = 偏移 64 起，长度 = header 的 diag_bytes（或"第一个 0x00 之前"）
```

`dd bs=4096 skip=N` 在 Linux 下就是 `N*4096` 字节偏移，所以 `skip=30642177` 对应 125510356992 字节。
之后照旧 `decode-window.py`：`slots.txt`/`latest.txt` 只会看到 `name=...` 那一行（解码器按第一个 NUL 切，见 §6.3），
正文用上面那条 python 或 `dd ... skip=$((30642177))` 后再 `tail -c +65` 取。

### 0.1 怎么打开这个功能（需要用户改一行 + 重建 payload）

开关是 boot arg，不在代码里写死。要到 `board.toml` 的 `kernel_args`（`board.toml:188-198`，现在就有 `log=1`、
`dagu-watch=1` 那一串）里加一项：

```toml
 "dagu-dump-crashes=1",
```

注意 `board.toml:186-187` 写明的 **1000 字节内核命令行上限**（超了会被截断成碎片）；这一项 19 字节，
放在 `log=1` 旁边即可。按 `AGENTS.md` §5 第 4 条，改 `kernel_args` **必须**重建 payload + bootimg。
本条未由本任务修改 `board.toml`（改了就强制要整轮重建，超出本任务范围）。

---

## 1. 触发与生命周期

| 阶段 | 代码 | 说明 |
|---|---|---|
| 挂钩 | `package/BootLog.cpp:409` | `boot_log_tick()` 里、`log=1` 判断**之前**调用 `crash_dump_tick(0)`。窗口 writer 关着也能搬。 |
| 门控 | `package/CrashDump.cpp:388` | `PE_parse_boot_argn("dagu-dump-crashes", …) == 1`，否则连线程都不建（零 I/O）。 |
| 线程 | `package/CrashDump.cpp:381-402` | `kernel_thread_start(crash_thread, …)`，名字 `crash_dump`；`crash_armed`/`crash_running` 保护，只建一次。 |
| 延时 | `package/CrashDump.cpp:373` | 每秒醒一次，直到 `CNTPCT/CNTFRQ >= 60`（`CrashAfterSeconds`）。**一次启动只做一次**。 |
| 搬运 | `package/CrashDump.cpp:313-366` | 列 4 个候选目录 → 选一份 → 读 → 交给 `boot_log_slot_publish()`。 |
| 落盘 | `package/BootLog.cpp:145-177` | 写 slot 块 → 写 header（`slot_count`/`slots_written`/`diag_*`/`tag`）→ `native_ufs_log_sync()`。 |

uptime 用 `CNTPCT/CNTFRQ`（`package/CrashDump.cpp:100-108`），与 `BootLog.cpp` 的 `uptime_s` 同一时基；
`CNTFRQ` 读不出来时按 19.2 MHz 兜底（同 `BootLog.cpp` 的保守值）。
不依赖 `DaguGpuBringUpService::start()`，因为窗口 writer 在 `NativeUfs` 驱动起来时就要能挂
（`NativeUfs.cpp:3125-3127` 调 `boot_log_tick`），GPU 服务是否起来与本功能无关。

## 2. 落点与构建

### 2.1 为什么进 `build-native-ufs-dagu.py`

**code_fact**：`BootLog.cpp` 在本仓只被 `scripts/build-native-ufs-dagu.py` 收集（`grep -rn BootLog.cpp scripts/`
只命中它：`:180` 的 `bootlog_src`、`:190` 的编译日志、`:231` 的 `members`），编进 `libShengUfs.a`（`:231`），
再被 `build-xnu-4k-baseline.sh` 链接进内核。
`build-dagu-gpu-kernel.py` 的源列表里没有 `BootLog.cpp`（`:84-109`），它的 `-DDAGU_GPU_KERNEL=1` 只作用于
`package/Gpu/**`。所以搬运器跟 `BootLog.o` 同仓同 archive：

- `scripts/build-native-ufs-dagu.py:178-197`：新增 `CrashDump.o` 编译（日志 `crashdump-compile.log`），
  额外传 `-DDAGU_GPU_KERNEL=1`；
- `:231`：`members` 增加 `crashdump_obj`。

### 2.2 host / kernel 分叉

`package/CrashDump.cpp:25` 是唯一的门：

```c
#if defined(DAGU_GPU_KERNEL) || defined(KERNEL)
   … 内核实现（含 bsd 头文件）…
#else
   extern "C" void crash_dump_tick(unsigned now) { (void)now; }
#endif
```

**为什么两个宏**：设备侧脚本 `:195` 显式传 `-DDAGU_GPU_KERNEL=1`（本仓"内核侧"约定，`package/Gpu/**` 同款）；
而每条 XNU 内核编译命令本来就有 `-DKERNEL`（编译记录 `IOPlatformExpert.cpo.json` 的 `-DKERNEL` 一项）。
两个都认，好处是：即使有人以后漏传 `-DDAGU_GPU_KERNEL`，功能也不会**静默变成空实现**。
host 侧（无 `KERNEL`/`DAGU_GPU_KERNEL`）得到空 stub，`package/` 的 host 复用不受影响（`clang++ -std=c++17 -c` 实测通过）。

## 3. 磁盘布局（写进 window 的东西）

slot 区 = 窗口块 `257..272`（`slot_first = LogMsgFirst + LogMsgBlocks = 257`，`slot_blocks = 16`，
`BootLog.cpp:129-131`）。本次只写前 15 块，留 1 块余量：

```
slot 偏移 0                    : "name=<basename>" + NUL 补齐到 64 字节      （固定 64B，文件名 ≤63）
slot 偏移 64                   : .ips 原文（≤ 61376 字节）
                                  若被截断，末尾追加 "\n...[truncated N bytes]\n"（N = 未搬出的字节数）
slot 偏移 64+len .. 61440      : 0（record 缓冲 memset 过，所以"第一个 NUL"就是正文结束）
```

- 记录上限 61440 字节 = 15 块；正文上限 `CrashPayloadCap = 61376`（`package/CrashDump.cpp:59-73`）。
- 截断时会先预留 64 字节给标记（`CrashMarkerReserve`，标记最长 44 字节：`"\n...[truncated "` 15 + 20 位十进制 + `" bytes]\n"` 9）。
- header 字段（`package/BootLog.cpp:165-173`）：
  `slot_count = 1`、`slots_written = 实际块数(≤15)`、`diag_first = slot_first(257)`、`diag_bytes = 正文长度`、
  `tag = "crashdump"`。**不动** `msg_first/msg_blocks/msg_bytes/rounds/state`，也不写 msg 区。

**为什么敢用 `diag_*`**：这两个字段在 v4 起就有、当前所有工件里都是 0（`_work/reports/log-forensics.md:44`），
`decode-window.py:64` 只把它解出来打印（`decode-window.py` 全文没有第二个使用点），
所以"slot 区就是这次启动的诊断区"不会和任何在用语义冲突，还让 `header.txt` 直接带上正文字节数。
**inference**：如果以后有人给 `diag_*` 定义别的语义，这里要一起改（`package/BootLog.cpp:167-168` 有注释）。

`slot_count = 1` 与解码器的取槽公式相容（**code_fact**）：`decode-window.py:165-172` 用
`n % slot_count` 定位槽，`slot_count=1` 时任何 `n` 都落在 slot 0，正文不会读到别处。

## 4. KPI：签名与可用性（全部已确认）

源码树：`out/dagu/ipados-17.7.11-21H461/dagu/tree/.cache/xnu-work/`（下称 `xnu/`）。
内核实际用 `build/xnu/ios-obj/EXPORT_HDRS/{bsd,osfmk,iokit}/…`，两份 **行号一致**（逐条核对过）。

### 4.1 用到的 API

| API | 签名（`文件:行`） | 用途 |
|---|---|---|
| `vnode_lookup` | `errno_t vnode_lookup(const char *path, int flags, vnode_t *vpp, vfs_context_t ctx)` — `xnu/bsd/sys/vnode.h:2113` | 拿目录/文件 vnode（带 iocount） |
| `vnode_open` | `errno_t vnode_open(const char *path, int fmode, int cmode, int flags, vnode_t *vpp, vfs_context_t ctx)` — `vnode.h:2143` | 打开要读的文件 |
| `vnode_close` | `errno_t vnode_close(vnode_t vp, int flags, vfs_context_t ctx)` — `vnode.h:2060` | 关闭 |
| `vnode_getattr` | `int vnode_getattr(vnode_t vp, struct vnode_attr *vap, vfs_context_t ctx)` — `vnode.h:1403` | 取 size / mtime |
| `vnode_put` | `int vnode_put(vnode_t vp)` — `vnode.h:1714` | 放 iocount |
| `vn_rdwr` | `int vn_rdwr(enum uio_rw, struct vnode *, caddr_t, int len, off_t, enum uio_seg, int ioflg, **kauth_cred_t cred**, int *aresid, proc_t)` — `vnode.h:2332` | 读文件 |
| `vfs_context_current` | `vfs_context_t vfs_context_current(void)` — `vnode.h:1587`；定义 `xnu/bsd/vfs/kpi_vfs.c:1589-1596` | 线程上下文 |
| `vfs_context_ucred` | `kauth_cred_t vfs_context_ucred(vfs_context_t)` — `vnode.h:1505` | vn_rdwr 的 cred |
| `vfs_context_proc` | `proc_t vfs_context_proc(vfs_context_t)` — `vnode.h:1496` | vn_rdwr 的 proc |
| `VNOP_READDIR` | `extern errno_t VNOP_READDIR(vnode_t, struct uio *, int, int *, int *, vfs_context_t)` — `xnu/bsd/sys/vnode_if.h:1030`（`#ifdef XNU_KERNEL_PRIVATE`，:1028）；定义 `xnu/bsd/vfs/kpi_vfs.c:5325` | 列目录 |
| `VNOP_OPEN` / `VNOP_CLOSE` | `vnode_if.h`（同 `XNU_KERNEL_PRIVATE` 段）；本树用例 `xnu/bsd/kern/kern_exec.c:7794`、`:7873` | 打开/关闭目录 |
| `uio_create/uio_addiov/uio_free/uio_resid/uio_offset` | `xnu/bsd/sys/uio.h:142/176/169/200/215`；`enum uio_rw { UIO_READ, UIO_WRITE }` — `uio.h:92` | readdir 的载体 |
| `struct direntry`（d_ino/d_seekoff/d_reclen/d_namlen/d_type/d_name） | `xnu/bsd/sys/dirent.h:115-118`（`#ifdef KERNEL`）；`struct dirent` 在 `:89-95` | 解析目录项 |
| `VATTR_INIT` / `VATTR_WANTED` / `VATTR_IS_SUPPORTED` | `vnode.h:503` / `:514` / `:506` | 属性请求 |
| `VNODE_ATTR_va_data_size` / `VATTR va_data_size` | `vnode.h:528` / `:703`；`va_modify_time` 在 `:717`、常量 `:538` | size / mtime |
| `VNODE_READDIR_EXTENDED` | `vnode.h:845`（无私有 guard） | readdir flags |
| `FREAD` / `O_NOFOLLOW` / `IO_NOAUTH` | `xnu/bsd/sys/fcntl.h:112` / `:125` / `vnode.h:174` | 打开与读的标志 |
| `PE_parse_boot_argn` / `kernel_thread_start` / `IOMallocAligned` / `IOLog` / `IOSleep` | 同 `package/BootLog.cpp` 已有用法 | 门控/线程/内存/日志 |

### 4.2 可用性证据（三层）

1. **头文件可见**：本 TU 的编译命令就是 `BootLog.cpp` 那条（`scripts/build-native-ufs-dagu.py:107-133`
   从 `IOPlatformExpert.cpo.json` 复制，`-DKERNEL -DKERNEL_PRIVATE -DXNU_KERNEL_PRIVATE` 都在，`-I` 指向
   `EXPORT_HDRS/{bsd,osfmk,iokit}`）。`VNOP_READDIR` 只在 `XNU_KERNEL_PRIVATE` 下声明，而该宏就在命令里。
2. **符号在内核镜像里**（`nm -g build/xnu/ios-obj/DEVELOPMENT_ARM64_BCM2837/mach.development.bcm2837.unstripped`，
   全为 `S`/已定义）：`_VNOP_READDIR`、`_VNOP_OPEN`、`_VNOP_CLOSE`、`_vnode_lookup`、`_vnode_open`、`_vnode_close`、
   `_vnode_getattr`、`_vnode_put`、`_vn_rdwr`、`_vfs_context_current`、`_vfs_context_ucred`、`_vfs_context_proc`、
   `_uio_create`、`_uio_addiov`、`_uio_free`、`_uio_resid`、`_uio_offset`、`_snprintf`、`_bzero`、
   `_PE_parse_boot_argn`、`_kernel_thread_start`、`_IOMallocAligned`、`_IOFree`、`_IOLog`、`_IOSleep`。
   本 TU 的**全部**未定义符号都对上了内核镜像（见 §7.2），只有两个是我们自己两文件互引、由 `ld -r` 证明可解。
3. **同树现成用例**：读文件 = `vnode_open`+`vn_rdwr(IO_NOAUTH)`+`vnode_close`
   （`xnu/bsd/kern/kern_exec.c:7342` 开、`:7330-7331` 读、`:7345` 关，这段是**本板的** staged-apps 代码，读的就是 Data 卷）；
   列目录 = `VNOP_OPEN(dir, FREAD)` → `uio`+`VNOP_READDIR(… VNODE_READDIR_EXTENDED …)` → `VNOP_CLOSE`
   （`xnu/bsd/kern/kern_exec.c:7794` 开目录 → `:7808` 的 `vnode_readdir64` → `VNOP_READDIR`；`:7873` 关；
   `xnu/bsd/vfs/vfs_syscalls.c:10260-10266` 是 `vnode_readdir64` 的定义与它怎么转给 `VNOP_READDIR`）。

### 4.3 内核线程里的 cred 是 root（这是能读 Data 卷的前提）

**code_fact**：`vfs_context_current()` 直接返回 `current_thread_ro()`（`xnu/bsd/vfs/kpi_vfs.c:1589-1596`，
`static_assert` 把 `tro_cred` 对到 `vc_ucred`）；而 `kernel_task` 里的线程在 `uthread_init` 中被赋值
`tro_cred = vfs_context0.vc_ucred`、`tro_proc = kernproc`（`xnu/bsd/kern/kern_fork.c:1326-1331`），
`vfs_context0.vc_ucred` 来自 `posix_cred_create(&kernel_cred_template)`（`xnu/bsd/kern/kern_credential.c:3415`）。
所以 `vfs_context_ucred(vfs_context_current())` 是内核 root cred、`vfs_context_proc()` 是 `kernproc`，
不会出现 NULL cred 传进 `VNOP_*`（`kernel_thread_start` 建的就是 `kernel_task` 线程）。

## 5. 任务书里三处 API 用法按源码不成立（已改，附依据）

这一节是**修正**，不是猜测，每条都有 `文件:行`。

### 5.1 `vnode_iterate()` **不能**列目录

**code_fact**：`int vnode_iterate(struct mount *mp, int flags, int (*callout)(struct vnode *, void *), void *arg)`
— `xnu/bsd/sys/vnode.h:2170`，文档原文（`:2151` 与 `:2168`）："Perform an operation on (almost) all vnodes from a given
mountpoint"；首参是 `struct mount *`，不是 `vnode_t`；实现 `xnu/bsd/vfs/vfs_subr.c:756`。
它是**遍历某个 mount 的 vnode 缓存**（`VNODE_RELOAD`/`VNODE_WAIT`/`VNODE_WRITEABLE` 那套），
而且"skips vnodes which are dead, in the process of reclaim, suspended, or of type VNON"——
一个还没被任何人打开过的崩溃报告**本来就不在缓存里**，就算能遍历也捞不到。

**替代方案（已采用）**：`VNOP_READDIR`。它是内核里唯一能"列目录项"的入口：

- 声明 `xnu/bsd/sys/vnode_if.h:1030`（`XNU_KERNEL_PRIVATE`），定义 `xnu/bsd/vfs/kpi_vfs.c:5325`；
- 内核自己的目录读取全部走它：`vfs_syscalls.c:10266`（`vnode_readdir64` 的 extended 分支）、
  `:10303`（不支持 extended 时的回退分支，flags 传 0、按 `struct dirent` 解析）；
- 本板 kern_exec 的 staged-apps 目录遍历也是这条路（`kern_exec.c:7808`）；
- 用法：`VNOP_OPEN(dir, FREAD)` → `uio_create(1, off, UIO_SYSSPACE, UIO_READ)` +
  `uio_addiov(uio, CAST_USER_ADDR_T(buf), len)` → `VNOP_READDIR(dir, uio, VNODE_READDIR_EXTENDED, &eof, &n, ctx)`
  → 按 `d_reclen` 逐条解析（`package/CrashDump.cpp:168-232`）→ `VNOP_CLOSE` + `vnode_put`。

备选（没用，写在这里备忘）：固定候选文件名逐个 `vnode_lookup`（名字含时间戳，不先列目录就无法拼出全名）；
`vnode_getname()` 从 namecache 反向找（同样只覆盖已缓存 vnode，且名字可能变，`vnode.h:2337` 自己写着 "Use this routine at your own risk"）。

### 5.2 `vn_rdwr()` 的第 8 个参数是 `kauth_cred_t`，不是 `vfs_context_t`

**code_fact**：`xnu/bsd/sys/vnode.h:2332`：

```c
int vn_rdwr(enum uio_rw rw, struct vnode *vp, caddr_t base, int len, off_t offset,
            enum uio_seg segflg, int ioflg, kauth_cred_t cred, int *aresid, proc_t p);
```

`vfs_context_t` 和 `kauth_cred_t` 是两个不兼容的 `struct` 指针，传 `vfs_context_current()` 在 `-Werror` 下直接编译失败。
内核自己的写法是 `vfs_context_ucred(ctx)`（`kern_exec.c:7330`、`mach_loader.c:926`、`vfs_xattr.c:3335`）。
本实现：`vn_rdwr(..., vfs_context_ucred(ctx), &resid, vfs_context_proc(ctx))`（`package/CrashDump.cpp:266-267`）。

### 5.3 `IO_NODELOCKED` 在这里**不能**用

**code_fact**：`vn_rdwr` 自己不拿 vnode 锁（`xnu/bsd/vfs/vfs_vnops.c:915-943` → `vn_rdwr_64` 只是
`uio_createwithbuffer` + `uio_addiov` + MACF + `VNOP_READ(vp, auio, ioflg, &context)`），
`ioflg` 原样下发给文件系统；`IO_NODELOCKED` 的语义是"调用者已持锁"（`vnode.h:157` 注释 "underlying node already locked"）。
而 `vnode_lookup`/`vnode_open` 只返回 **iocount**，不是 vnode 锁（`vnode.h:2105-2113`、`:2143` 的文档只说 iocount）。
所以传 `IO_NODELOCKED` 等于骗文件系统"已经锁了"。

本实现用 `IO_NOAUTH`（`package/CrashDump.cpp:266`）：与**本树自己**读 Data 卷文件的路径一致
（`kern_exec.c:7330-7331` 的 `vn_rdwr(UIO_READ, …, IO_NOAUTH, …)`），且
用 `ioflg = 0` 读 APFS 上的 Mach-O 头（`mach_loader.c:926-927`）——两者都证明"不持 vnode 锁也能读 APFS 文件"。

## 6. 取数（TWRP 侧）

### 6.1 位置

`first_lba` 是**4 KiB 为单位**（**code_fact**）：`board.toml:347-350` `[userdata] first_lba=0x113AF00 last_lba=0x1D3AEFF lba_bytes=4096`，
`NativeUfs.cpp:1788-1795` 用 `gStoreGeometry.last + 1 - kLogReserveBlocks` 得到窗口首块，写盘走
`hostWrite4k(lun, lba, blocks, src)`（`package/NativeUfs-dagu/RootCommands.h:554`，注释"`blocks` 4096-byte blocks … to lba"），
即 **LBA 单位 = 4096 字节**。实测 `last_lba+1-8192 = 30650112-8192 = 30641920`，与 14/14 工件一致
（`_work/reports/log-forensics.md:44`、`:283`），`window_blocks = 8192`（32 MiB）。

### 6.2 命令

```sh
# (a) 整窗（沿用既有流程，decode-window.py 直接吃这个）
dd if=/dev/block/by-name/unixnu of=/tmp/bootlog.bin bs=4096 skip=30641920 count=8192
python3 decode-window.py /tmp/bootlog.bin --out /tmp/bootlog-out

# (b) 只取 slot（快，64 KiB）
dd if=/dev/block/by-name/unixnu of=/tmp/slot.bin bs=4096 skip=30642177 count=16
#     30642177 = first_lba(30641920) + slot_first(257)；±k 块 → 加 k
python3 - <<'PY'
b = open('/tmp/slot.bin','rb').read()
name = b[:64].split(b'\0')[0].decode(); print('report:', name)
open('/tmp/crash.ips','wb').write(b[64:].split(b'\x00')[0])
PY
```

等价字节写法：`dd if=/dev/block/by-name/unixnu of=/tmp/slot.bin bs=1 skip=$((30642177*4096)) count=61440`。

### 6.3 `decode-window.py` 会看到什么（已用合成窗口实测）

`decode-window.py` 的 slot 逻辑是 `split(b'\0')[0]`（`decode-window.py:165-172`），而我们的记录是
"64 字节名字 + NUL 补齐 + 正文"，所以：

- `header.txt`：`slot_count=1 slots_written=15 diag_first=257 diag_bytes=<正文长度> tag=crashdump`；
- `slots.txt` / `latest.txt`：只有 `name=backboardd-2026-12-04-053000.ips` 这一行（**符合预期**）；
- 正文用 6.2(b) 的 python 取出，或 `dd` 后 `tail -c +65 | head -c <diag_bytes>`。

实测（`/tmp/crashdump-sim`，合成 32 MiB 窗口 + 解码器实跑，未落 `out/`）：
`tag=crashdump uptime=77s rounds=12 state=2 msgbuf=4096`，`header.txt` 如上，
dd+python 取出的 61341 字节与"喂进去的正文（含截断标记）"**逐字节相同**。
截断样例：`size=168160 → kept=61312 + 29 字节标记 = 61341 ≤ 61376`，尾部为 `...[truncated 106848 bytes]`。

## 7. 编译 / 链接验证（做了什么，没做什么）

### 7.1 已做的

| 项 | 结果 |
|---|---|
| 用**真实内核编译命令**（`IOPlatformExpert.cpo.json` + `build-native-ufs-dagu.py:107-133` 的附加 flags，`-Wall -Wextra -Werror`）编 `BootLog.cpp` | rc=0 |
| 同上编 `CrashDump.cpp`（`-DDAGU_GPU_KERNEL=1`） | rc=0，无警告 |
| host 空实现分支：`clang++ -std=c++17 -Wall -Wextra -Werror -c package/CrashDump.cpp` | rc=0（只导出 `crash_dump_tick`） |
| `CrashDump.o` 的 35 个未定义符号逐个对内核镜像 `nm -g` 表 | 除 `_boot_log_slot_publish`（`BootLog.o` 定义）外全部命中 |
| `BootLog.o` 的 21 个未定义符号同上 | 除 `_crash_dump_tick`（`CrashDump.o` 定义）外全部命中 |
| `ld -r BootLog.o CrashDump.o` | 成功，两个互引符号就地解析（= `libShengUfs.a` 内部可解） |
| `./package/Gpu/tests/run-host-tests.sh` | **exit=0**，末行 `PASS` |

编译产物放在 `$TMPDIR`，`out/` 未写一个字节（`compile_check.py` 只读记录与头文件）。

### 7.2 没做（本任务的硬约束）

- **没跑全量内核构建/链接**（不许 `build-all.sh`、不许碰 `out/` 输出）。所以"新 `.o` 加进 `mach.development.*`
  链接成功"这一条是**推断**：依据是 §4.2 的符号表 + `ld -r` + 内核静态链接（`.LDFLAGS` 里 `-Wl,-static`，
  无 `-dead_strip`/`-exported_symbols_list`），也就是不会因为"没在 KPI 导出表里"而丢符号
  （`all-kpi.exp:5353/5440/5581/5651` 有 `_uio_create`/`_vfs_context_current`/`_vn_rdwr`/`_vnode_lookup`，
  但没有 `_VNOP_READDIR`——对**静态链接进内核**无影响，只影响 kext 解析；本文件是编进内核的，不是 kext）。
- 顺便记一笔：`_work/tools/forensics/bootlog-tools/hosted/run.sh` 目前**跑不起来**，原因是它的 `test.cpp`
  还按 v6 头（`gpu_*`、`boot_log_msg`）写，而仓库里的 `BootLog.cpp` 是 v5；
  用 `git show HEAD:package/BootLog.cpp` 原样喂它同样报 20 个错（`gpu_head_lo`/`boot_log_msg` 等），
  **与本次改动无关**，属既有失配，未修（不在本任务范围）。

## 8. 失败模式（每种都留痕）

失败一律走 `IOLog("[dagu] crashdump: …")`，即写进本窗口的 msg 区，下一轮 `decode` 就能看到停在哪一步。
另外"选了哪份、多大、多少块"也会打一行，方便判读。

| 情况 | 行为 / 日志 |
|---|---|
| 没设 `dagu-dump-crashes=1` | 不建线程、不碰 VFS、不打日志（零副作用） |
| 窗口开不了（`log` 没开或无 root layout） | `boot_log_slot_publish()` 返回 0 → `slot write failed, N bytes` |
| 目录不存在/不可达 | `dir <path>: lookup err <errno>`，继续下一个候选目录 |
| 目录打不开 | `dir <path>: open err <errno>` |
| readdir 失败 | `dir <path>: readdir err <errno>` |
| 四个候选目录都空 | `no .ips/.panic in 4 directories` |
| 有候选但打开/读失败 | `nothing usable from <path> (err <errno>, 0 bytes)` / `read <path> err <errno>` |
| 文件 0 字节 | 同上（`EINVAL`） |
| 文件超 60 KiB | 截断 + 末尾 `...[truncated N bytes]` + `size N > 61440, kept M` |
| 内存不够 | `out of memory (record … entries …)` |
| 线程建不起来 | `thread start failed` |
| slot 写完但 sync 失败 | publish 返回 0 → `slot write failed` |

**已知边界（未确认/需实机）**：
- **APFS 上 `VNOP_READDIR(VNODE_READDIR_EXTENDED)` 的返回**：本树同款调用点在 kern_exec（`:7808`），跑的是 Data 卷，
  但那条路径是"装应用时的目录拷贝"，**不是** `CrashReporter` 目录，所以"这个目录本身能被 readdir 到"属**inference**。
  若它拒绝，日志会给 `open err`/`readdir err`，退化路径是 §5.1 的备选（固定候选名），届时再补。
- `/private/var` 是否 firmlink 到 Data 卷、内核 `vnode_lookup` 能否穿过：**未在实机确认**。
  第 4 个候选路径直接用 `/System/Volumes/Data/private/var/…` 兜底（`package/CrashDump.cpp:79-84`）。
- 60 s 时 Data 卷是否已挂好：**未在实机确认**。若没挂，日志会是 `dir …: lookup err 2`，把 `CrashAfterSeconds` 调大重试即可。
- `.ips` 是否真的是纯文本（无 NUL）：iOS 的 `.ips` 是 JSON 文本（**inference**，来自文件格式约定）。
  若某份含 NUL，6.3 的"第一个 NUL 切"会短读——届时用 `diag_bytes` 定长取。

## 9. 设计取舍

1. **为什么不写 msg 区**：msg 区每 400 ms 被整段覆盖（`BootLog.cpp:269-289`），塞进去的报告活不过一轮；
   slot 区没人写（`slot_count = 0`），正好拿来当"一份、只写一次、长期留存"的格子。
2. **为什么 15 块而不是 16**：留 1 块余量，避免和"slot 区被别的东西按 16 块整体读"的假设打架；
   60 KiB 对 `.ips` 足够（样例报告几十 KiB 量级），超了有截断标记。
3. **为什么用 mtime 选最新**：不赌文件名里的时间戳格式（`*.ips`/`*.panic` 命名各家不同），
   `vnode_getattr(va_modify_time)` 是文件系统给的；拿不到时用名字降序做确定性次级判据。
4. **为什么 64 字节名字记录**：任务要求"文件名也留下"，固定 64 字节让 `+64` 成为硬偏移，
   正文不用解析前缀；NUL 补齐让"第一个 NUL"这个通用规则同时成立（§6.3）。
5. **为什么单独一个文件**：`BootLog.cpp` 是"窗口 writer"（时序敏感、panic 路径也用它），
   搬运器是一次性、可失败的旁路；分开后 panic 路径完全不碰 VFS，panic 时的行为保持原样。
