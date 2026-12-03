# 「关键窗口日志抓不到」根因分析与修复方案

日期：2026-12-04 · 范围：`package/BootLog.cpp`、`package/NativeUfs-dagu/NativeUfs.cpp`、`board.toml`、
XNU `bsd/sys/msgbuf.h`、取证脚本 `_work/tools/forensics/bootlog-tools/`
证据基线：`../gen/bootlog/*/*/`（14 份窗口转储，含最新 4 轮 fl01..fl04）

标注约定：**[事实]** = 我亲自读到的代码/数据（带 `文件:行`）；**[实测]** = 从 14 份转储量出来的数；
**[推断]** = 由事实推出的结论；**[未确认]** = 现有材料判不了。

---

## 0. 一页结论

1. **数据一直在盘上，是解码器把它扔了。** 每次启动只把「自己那段流」从窗口偏移 0 开始写，而只写
   `ceil(msg_bytes/4096)` 个块；**块尾之后留着上几次启动的整段日志**。`read-sheng-log.py:119`
   只返回 `area[:msg_bytes]`，于是这部分从来没被看过。把块全读出来以后，
   **14 份转储里 14 份都含 149–250 s 的 GPU 行**（734–3118 行）；用现在的解码器只有 6 份有。
   最新那份 `boot-fl04/untagged-035911/log.bin` 的第 2 段（块 52..142）就是上一次启动的
   121.594 s→285.875 s，用户截图里的 `OPEN #4 … DIFFERENT TYPE` / `Query -> abi=2` /
   `DeviceInfo -> chip=0x6050002 gmem=1179648` / `GetTimestamp` / `CLOSE` /
   `OPEN #5 … SAME TYPE (enumeration/reopen)` 原样在里面，时间 144.730–145.262 s。
2. **128 KiB 的 msgbuf 不是瓶颈**（这条前提是错的）。`board.toml:194` 已经写着 `msgbuf=1048576`，
   而 `MAX_MSG_BSIZE` 就是 1 MiB（`bsd/sys/msgbuf.h:68`），实测有转储 `msg_bytes=773867`
   直接证明生效。按实测 2.2 KB/s 算，1 MiB 能装 **472 s**；而失败的那几份只用了 **20 %
   （212 KB ≈ 95 s）**——空间根本没用完。
3. **真正丢掉「最后 11 秒」的是两处**：①每轮重抄整个线性副本，窗口内容 = 一个 400 ms 的快照，
   写盘一旦卡住（UFS 主机锁被死线程握着、或 panic 期间写不进去）就再也不前进；②panic 路径
   **先写 1 MiB 再写头部，且所有返回值都不检查**，写失败时盘上留下的仍是上一轮的 `state=2`，
   和「根本没 panic」完全一样。14 份转储全部 `state=2`，说明 panic 落盘**一次都没成功过**。
4. 修法（`log-capture-ring.patch`）：把窗口改成**两条增量追加的环形流**（msg 16 MiB + GPU 专用
   8 MiB，都在现有 32 MiB 窗口内，pull 侧 dd 不变），**跨重启续写**（新启动读回上一份头部接着写，
   不再从 0 覆盖），**两阶段提交**（先写 `state=7` 表「本轮开始」，写完写 `state=2`，卡死就留在 7），
   **panic 先落「企图」再落数据**。覆盖时长从「95 s / 一次启动」变成「约 2 小时（全量）/
   1.5–9.7 小时（GPU）」，且崩溃重启后仍然读得到。
5. 立刻可做、零风险的一步：**用新解码器把手上 14 份 `log.bin` 重新解一遍**，目标窗口当场就有了
   （§7.1），不用刷机。

---

## 1. 决定性发现：窗口里早就有目标内容

### 1.1 写入规律 [事实]

`package/BootLog.cpp`（HEAD）每轮做的是「线性副本 + 只写有字的块」：

- `:89` `memset(out, 0, LogMsgBlocks * LogBlock)` —— 每轮清 1 MiB 暂存；
- `:223` `uint32_t n = copy_msgbuf(boot_log_buffer);` —— 把**整个** msgbuf 环按「从 `msg_bufx`
  起、跳过 `\0`」重排成线性文本，长度 `n`；
- `:225-232` `msgBlocks = ceil(n/4096)`，只写 `msgBlocks` 个块，**块 0..msgBlocks-1**。

所以盘上每个 4 KiB 块要么属于「本次启动的流」，要么是**上一次启动留下的、本次没覆盖到的那一段**。
而头部 `msg_bytes` 只描述本次启动 ⇒ 后者对解码器不可见。

### 1.2 实证：最新那份 fl04 [实测]

`log.bin` 的消息区（块 1..256，1 MiB）按 64 KiB 切、逐段取时间戳：

| 偏移 | 块 | 时间戳 |
|---|---|---|
| 0 | 0 | 52.20–58.69 |
| 131072 | 32 | 71.10–143.32 |
| 196608 | 48 | 121.59–154.99（**跨代际点**：块 51 结束 = 本次 147.718） |
| 262144 | 64 | 155.44–201.26 |
| … | | |
| 720896 | 176 | 277.10–886.70 |
| 983040 | 240 | 894.21–896.71 |

头部（`header.txt`）：`version=5 msg_bytes=212216 uptime_s=82 rounds=196 state=2 msg_head=0`。
`212216 / 4096 = 51.8` ⇒ 本次只写了块 0..51；**块 52..255 是更早启动的流**，最新的一段到
285.875 s，更早的一段到 896.706 s。

块 52..142（= 上一次启动的 121.594→285.875 s）里，用户截图那串逐行都在：

```
[  144.730184]: Sandbox: backboardd(126) deny(1) ... GPU::probe AGXAccelerator::newUserClient type=0x4147 (hook=0xfffffff00bfc22b8)
[  144.774160]: [I GPU::life] A650Publish.cpp:135 MakeUserClient() ATTEMPT#15 pid=126 type=0x4147 provider=AGXAccelerator pidOpensSoFar=3
[  144.793693]: [I GPU::life] A650UserClient.cpp:86 initWithTask() OPEN pid=126 type=0x4147 plugin=1 this-pid-open#4 prevType=0x41476a3f prevMethods=[]
[  144.813767]: [W GPU::life] A650UserClient.cpp:93 initWithTask() ##### OPEN #4 pid=126: previous type=0x41476a3f methods=[]; now type=0x4147 -> DIFFERENT TYPE (device create) #####
[  144.872967]: [I GPU::client] A650UserClient.cpp:320 runInner() Query -> abi=2 in=32 out=36 flags=0x2 max_bo=0x10000000
[  144.892647]: [I GPU::client] A650UserClient.cpp:330 runInner() DeviceInfo -> chip=0x6050002 gmem=1179648 va=0x70000000+0x8000000 ubwc=0 flags=0x1
[  144.942621]: [I GPU::client] A650UserClient.cpp:444 runInner() GetTimestamp -> ticks=0x76ff8685
[  144.981515]: [I GPU::life] A650UserClient.cpp:272 noteClose() CLOSE how=clientClose pid=126 type=0x4147 this-pid-open#4 life=185.127ms calls=11 methods=[Unknown,Query,GetTimestamp,GetDeviceInfo,SetPriority]
[  145.052827]: [I GPU::life] A650UserClient.cpp:86 initWithTask() OPEN pid=126 type=0x4147 plugin=1 this-pid-open#5 prevType=0x4147 prevMethods=[Unknown,Query,GetTimestamp,GetDeviceInfo,SetPriority]
[  145.090440]: [W GPU::life] A650UserClient.cpp:93 initWithTask() ##### OPEN #5 pid=126: previous type=0x4147 methods=[Unknown,Query,GetTimestamp,GetDeviceInfo,SetPriority]; now type=0x4147 -> SAME TYPE (enumeration/reopen) #####
```

（从 `log.bin` 直接读、不经任何解码器；复现命令见 §7.1。）

### 1.3 14 份转储：解码器口径 vs 全块口径 [实测]

「149–250 s 区间内的 GPU 行数」：

| 转储 | 现解码器 | 全块读取 |
|---|---|---|
| boot-decoupled-20261203-2105 | 0 | 734 |
| boot-fl01 | 1009 | 2930 |
| boot-fl02 (033649) | 0 | 1901 |
| boot-fl02 (034220) | 0 | 1869 |
| boot-fl03 | 1163 | 2365 |
| **boot-fl04（用户最新）** | **0** | **1202** |
| boot-l3 | 734 | 1468 |
| boot-l3fix | 0 | 734 |
| boot-p1 | 1559 | 3118 |
| boot-p1b | 1331 | 2998 |
| boot-sk01 | 0 | 1667 |
| boot-sk02 | 261 | 2007 |
| boot-sk03 | 0 | 1746 |
| boot-sk04 | 0 | 1746 |

**8/14 → 14/14。** 换句话说：这 4 轮不是「抓早了」，也不是「缓冲区不够」，是**读的时候只读了 20 %**。

> 注意这不等于修复：残留只在「下一次启动写得比上一次少」时幸存，位置靠猜、时间靠时间戳推。
> 它救得回事故现场，救不回长期可靠性。真正的修法见 §5。

---

## 2. 五项分析

### 2.1 msgbuf 的真实上限：1 MiB，已经是上限

- **[事实]** `bsd/sys/msgbuf.h:68`：`#define MAX_MSG_BSIZE   (1*1024*1024)`。
- **[事实]** `bsd/kern/subr_log.c:609`（`log_setsize`）：`if (size == 0 || size > MAX_MSG_BSIZE) return EINVAL;`
- **[事实]** `bsd/kern/subr_log.c:841-843`（`oslog_init_msgbuf`，`STARTUP(OSLOG, STARTUP_RANK_SECOND)`）：
  `if (PE_parse_boot_argn("msgbuf", &msgbuf_size, sizeof(msgbuf_size))) { (void) log_setsize(msgbuf_size); }`
  —— **返回值被 `(void)` 丢掉**，所以超限时既没有报错也没有日志，只是静静地继续用
  `CONFIG_MSG_BSIZE` 的 128 KiB 静态缓冲。
- **[实测]** `boot-p1` 的 `msg_bytes=773867`（>131072）⇒ 1 MiB 的 boot arg 确实生效了。

**能不能更大？** 能，但必须改内核：把 `msgbuf.h:68` 的 1 MiB 抬到 4 MiB（`log-capture-msgbuf-xnu.patch`），
同时把 `board.toml` 的 `msgbuf=4194304` 一起改。**两者必须同进**，只改配置会静默退回 128 KiB。

**提升后能覆盖多少秒？** [实测] 稳态速率 = `msg_bytes / (末行时间 − 首行时间)`：

| 份数 | 速率 | 行/秒 | 平均行长 |
|---|---|---|---|
| 10 份安静 | 1 953–2 296 B/s（中位 2 234） | 19.0–21.1 | 109 B |
| 2 份插件忙 | 2 957 / 3 609 B/s | 21.5 / 25.2 | 137 / 143 B |
| 2 份早期突发 | 6 289 / 6 405 B/s（仅 24 s） | ~70 | 90 B |

按 2 222 B/s：**1 MiB → 472 s（7.9 min）；4 MiB → 1 888 s（31 min）**。
但见 §2.3：**持久化根本不依赖这个数字**，因为写入是「每 400 ms 抽一次增量」，msgbuf 只是
400 ms 的暂存（≈889 B）。1 MiB 已经够用，抬到 4 MiB 只是「writer 万一停摆 30 min 也还在」的保险。

### 2.2 当前是否已设 msgbuf boot arg：已设

- **[事实]** `board.toml:194`：`"msgbuf=1048576"`；同处的注释 `board.toml:250-251` 也写明了
  `CONFIG_MSG_BSIZE 128 KiB → MAX_MSG_BSIZE 上限 1 MiB`。
- **[事实]** 命令行上限是 1000 B 硬失败：`UniXNU/scripts/unixnu/payload.py:52-53`
  （`if len(line) > 1000: raise Error(...)`），拼装见 `:144`（`extra + [spec 里的 kernel_args]`）。
- **[实测]** 当前 `kernel_args` 拼起来 **528 B**（29 项），加 `dagu-watch=1` 后 542 B，余量充足。
- **[事实]** 构建后核对：`_work/tools/build/build-boot.sh:157` 会打印
  `payload.json kernel_args = ...`，是最省事的确认点。

### 2.3 「快照式持久化」的浪费：每轮 O(n) 重抄，而 n 会涨到 1 MiB

- **[事实]** HEAD `BootLog.cpp:89` 每轮 `memset` 1 MiB，`:223` 重排整个环，`:225-232`
  写 `ceil(n/4096)` 个块。`:217` 只在 `msg_bufx` 没动时跳过整轮。
- **[实测]** 每轮实际新增只有 2 222 B/s × 0.4 s ≈ **889 B**，但每轮要重写 `n` 字节：
  - `n=212 KB`（失败那几份）：52 块/轮 × 2.5 轮/s ≈ 130 块/s ≈ 0.5 MB/s；
  - `n=584 KB`（fl03）：143 块/轮 ≈ 358 块/s ≈ **1.4 MB/s**；
  - `n=1 MiB`（绕满）：256 块/轮 ≈ 640 块/s ≈ **2.5 MB/s**。
  这些全是重复内容：写进去的 99.6 % 和上一轮一模一样。

**改造方向：只写增量。** 每轮只把「自上次提交以来新增的字节」追加到环形区尾部。

**环回跨零点怎么办？** 不要在磁盘上维护「线性副本 + 重排」，而是把磁盘区做成**和内核环同构的
追加环**：`head` 是单调字节计数（跨启动继续），第 i 个字节写在第 `(i/4096) % blocks` 块的第
`i%4096` 字节。读者按 `head % cap` 起点拼两段即可，**绕回天然正确、不需要零点对齐**。
关键在于：这个格式**上游解码器已经实现了**——`read-sheng-log.py:43`（`MSG5` 结构）、`:109`
（版本 ≥5 读 `msg_mode/msg_resyncs/msg_head`）、`:114-121`（`msg_mode==1` 时按环取
「最新 `min(msg_head, area)` 字节，以 `msg_head % area` 结尾」）。我们的 `BootLog.cpp` 现在写的是
`msg_mode=0`，等于把这个已经定义好的能力关掉了。

**块内零填充的安全性：** 追加时若当前块没写满，就把整块写下去、`fill` 之后补 0。补 0 的字节
位于 `head` 之后，**本来就不在保留窗口里**（环满时它们是马上要被覆盖的最旧字节），所以不会
破坏有效内容。代价是每轮最多多写 1 个块（4 KiB ≈ 10 KB/s），比现状低两个数量级。

### 2.4 「GPU 专用持久通道」：可行，而且比预想更划算

- **[实测]** `GPU::` 行占总量的比例：安静启动 **9.6 %–12.6 %**（每份 ~150–210 行），
  插件活跃时 **26.6 %–54.1 %**（最多 3 242 行）。字节速率 239 B/s（安静）～1 601 B/s（忙）。
- **[事实]** 窗口本身足够大：`NativeUfs.cpp:1511` `kLogReserveBlocks = 8192`（32 MiB）；
  `NativeUfs.cpp:1806` 的写入口只要求 `rel < gLogRegionBlocks`（整个 32 MiB 都能写）；
  `pull-bootlog.py:74` 的 `dd ... count=8192` 已经把 32 MiB 全拉回来了。
  当前只用了块 0（头）+ 1..256（msg）+ 257..272（slot）≈ 1.07 MiB，**31 MiB 闲置**。
- **[事实]** 窗口下方还有 `kExportBlocks = 65536`（256 MiB，`NativeUfs.cpp:1514`）的 export 区，
  但它属于 render server 的 pipeline-cache 导出（`native_ufs_export_write`），**不建议挪用**：
  会和导出功能抢地盘，而且 pull 侧要额外 dd 一次（`read-sheng-log.py` 的 `region()`）。

**方案（已实现于补丁）：** 在窗口内划 `LogGpuFirst=4097`、`LogGpuBlocks=2048`（8 MiB）的专用环，
按行过滤，只把含 `GPU::` 的行追加进去（`[I/[W/[E/[D GPU::` 与裸 `GPU::probe` 都命中；
实测最长 GPU 行 6 859 B，8 KiB 行缓冲足够，超长行按块续写、不丢尾巴）。

**收益：** 8 MiB ÷ 239 B/s ≈ **9.7 h**（安静）／1 601 B/s ≈ **1.5 h**（忙）；
同样 8 MiB 的**全量**流只有 ~37 min（忙）。配合 §2.3 的 16 MiB 全量环（2.1 h），
GPU 通道把「插件活动集中在几十秒内」这件事的余量从「够用」变成「怎么都够」。

**版本兼容：** 新字段全部追加在 v5 逻辑尾部（偏移 164）之后，`version=6`、`header_bytes=232`。
`read-sheng-log.py` 只读到 164（`MSG5` 到 148+16），HEADER 结构不变 ⇒ **旧解码器照样能读**，
只是看不到 `gpu_*`/`prev_*`。`msg_first/msg_blocks` 是头部字段，所以把 msg 区从 256 块扩到
4096 块、slot 区挪到 6145，旧解码器也自动跟随。

### 2.5 panic / 重启：[事实] panic 落盘一次都没成功过

- **[事实]** HEAD `BootLog.cpp:250-295` `boot_log_panic_flush()`：先
  `native_ufs_log_write(LogMsgFirst+at, ...)` 写 1 MiB 消息区（`:283-286`），再写状态 5 的头部
  （`:287-288`），**所有返回值都没检查**；`boot_log_panic_flush_text()`（`:297-352`）同理，写状态 6（`:349`）。
- **[实测]** 14 份转储的 `state` **全部 = 2**，没有一份是 5/6。⇒ 走 panic 路径的落盘**从未成功**，
  而失败与「没 panic」在盘上完全同形——这就是过去 4 轮反复看不出结论的直接原因。
- **[事实]** hook 是齐全的：`patches/xnu/dagu-panic-logging.patch:112-113`
  （`panic_trap_to_debugger` 里先 `boot_log_panic_flush()`）、`:136-137`/`:149-153`
  （`debugger_collect_diagnostics` 里 `boot_log_panic_flush_text(2)`）、`:14-15`
  （`SavePanicInfo` → `(3)`）；板级还有 `DebugUtil.cpp:155-156`（`panic_mark` 先 `flush_now` 再 `panic`）。
  所以「没被调用」不是原因；**调用到了、写不下去了**。
- **[事实]** `native_ufs_log_panic()`（`NativeUfs.cpp:1873-1876`）只是把 `gHostPanic` 置真，
  让后续命令不再等主机锁；它不能修「媒体本身不响应」。
- **[推断]** `fl04` 本次启动的最后一轮提交在 **147.718 s**（`msg_bytes=212216`，`uptime_s=82`），
  而屏幕在 149–159 s 还在滚 GPU 日志 ⇒ 提交**比控制台早停了约 11 s**。两种机制与数据一致、
  但**无法区分（未确认）**：
  (a) 148 s 附近 panic，`boot_log_panic_flush` 把 1 MiB 写下去时失败（返回值被忽略），
      writer 已被 `boot_log_panicked=1` 停掉 ⇒ 盘面停在最后一轮；
  (b) writer 线程卡在 UFS 写里（主机锁被死线程持有/媒体停摆），控制台由别的子系统继续打。
  两者的工程结论相同：**不能依赖「临终一次大写入」**。

**「重启后仍能拿到崩溃前 GPU 日志」的方案：**
1. panic 一进来**先写一行小头**（`state=4` + `panic_attempts++`），再搬数据 ⇒ 即使数据搬不动，
   盘上也会留下「某轮 uptime T 进了 panic」这一条铁证（`state=4` 而非常见的 2）。
2. 临终只搬**增量**（通常几百字节）+ panic 文本，而不是 1 MiB ⇒ 写入量降 3 个数量级。
3. 头部两阶段提交：每轮先写 `state=7`（本轮开始、带 uptime/head），成功后写 `state=2`；
   卡死时盘面停在 **7**，直接给出「卡在哪一轮、当时 uptime 多少」。
4. 新启动**不重置 head**：读回上一份头部（`native_ufs_log_read`）继续追加，并在流里写
   `[boot_log] === boot N started; previous boot X state S uptime U ===` 分隔行 ⇒
   崩溃前的最后几十分钟不会被新启动的头几轮覆盖。
5. 空闲时头部每 ≤5 s 刷一次 `uptime_s`（不依赖任何 boot arg）⇒ 「这台机器最后一次活着是什么时候」
   可以从窗口直接读出来。

---

## 3. 根因分解（与现象的对应）

| # | 根因 | 证据 | 这一轮的作用 |
|---|---|---|---|
| R1 | **解码只读块 0..msg_bytes/4096**，块尾之后的历次启动残留从不读取 | `read-sheng-log.py:119`；§1.2/§1.3 | 直接造成「抓不到」：8/14 目标窗口为 0 行 |
| R2 | **每轮重抄整个线性副本**，盘面 = 400 ms 前的快照；写盘一卡就不前进 | `BootLog.cpp:89,223,225-232,217`；§2.3 | 造成「最后 ~11 s 丢失」 |
| R3 | **panic 路径无返回值检查、且先写大数据后写头**，失败与未发生无法区分 | `BootLog.cpp:250-295,349`；14/14 `state=2` | 崩溃信息永久丢失，且看不出丢了 |
| R4 | **每次启动从偏移 0 重写**，新启动的头几轮覆盖上一次的头部与开头 | `BootLog.cpp:135-160`（`prepare` 里 `memset` 头 + 线性写）| 崩溃证据只能靠「写得少」偶然幸存（R1 的残留是同一个机制的另一面）|
| R5 | **msgbuf 只有 1 MiB（已到内核上限）且日志从 BSD init 才开始**（实测首行在 23.5–53.8 s） | §2.1；14 份首行时间 | 不是本轮瓶颈（只用了 20 %），但决定了「长跑必然绕圈」|

次要观察（[实测]，供参考）：`sk01/sk03` 的 `uptime_s=11` 就停了（22 轮），
`fl02/fl04` 停在 82 s，`fl03` 到 253 s ⇒ 这批镜像的存活时长差异极大，
所以「按固定时间取日志」不可靠，必须靠「窗口自己记得住」。

---

## 4. 推荐方案与备选方案

### 推荐（P1，一条补丁解决 R2/R3/R4 并把 R1 的偶然变成必然）

`_work/patches-proposed/log-capture-ring.patch`：重写 `package/BootLog.cpp` 的持久化核心，
并在 `NativeUfs.cpp` 加一个 `native_ufs_log_read`。

- msg 环 16 MiB（块 1..4096）+ GPU 环 8 MiB（块 4097..6144），slot 区挪到 6145；
- 增量追加、块内零填充、`msg_mode=1`（复用上游已实现的解码语义）；
- 跨重启续写 + boot 分隔行 + `prev_*` 摘要；
- 两阶段提交 `state=7 → 2`；panic 先 `state=4` 再搬增量；
- 内核侧内存从 2×1 MiB 降到 3×4 KiB + 1×8 KiB（16 KiB 栈铁律：全部走 `IOMallocAligned`）；
- GPU 通道可用 `dagu-log-gpu=0` 关掉。

### 备选

| 方案 | 评价 |
|---|---|
| A. 只把 `LogMsgBlocks` 抬到 4096（保持线性快照） | **否决**：写入量 16×（16 MiB×2.5/s ≈ 40 MB/s），且绕回后仍然「整段重排」，没有任何一项根因被解决 |
| B. 用 export 区（256 MiB）做 GPU 区 | **否决**：与 pipeline-cache 导出共用（`native_ufs_export_write`），pull 侧还要多一次 dd；而窗口内还有 31 MiB 闲置，够用 |
| C. 把 msgbuf 抬到 4 MiB（`log-capture-msgbuf*.patch`） | **可选保险**：不解决冻死/覆盖，只是让「writer 停摆 30 min」也还在；需内核+配置同进 |
| D. 开 `smp=1` 免得 writer 被饿死 | **不推荐**：本轮数据里用户进程（backboardd 每 0.2 s 一次 open）一直在跑，调度没死，冻结发生在 I/O/panic 侧；而 `smp=1` 是高风险改动 |
| E. 在打印路径里同步落盘（pump） | **暂不做**：能覆盖「writer 线程被饿死」，但把 UFS 写引入任意打印上下文（锁倒置、panic 期重入）。R2/R3 修好后收益/风险比不划算；若将来真的观测到饿死（`state=2` 且 `uptime_s` 明显落后于控制台），再按 `DebugUtil.cpp:110` 的模式加 |
| F. 只换解码器（§1 的抢救） | **必须做，但不够**：救得回历史，救不了下一次（残留靠运气） |

---

## 5. 交付物

### 5.1 补丁（`git apply -p1` 已验证，见 §5.4）

| 文件 | 目标树 | 内容 |
|---|---|---|
| `_work/patches-proposed/log-capture-ring.patch` | 设备仓 | `package/BootLog.cpp`（全文重写持久化核心）+ `package/NativeUfs-dagu/NativeUfs.cpp`（`native_ufs_log_read`） |
| `_work/patches-proposed/log-capture-msgbuf.patch` | 设备仓 | `board.toml`：加 `dagu-watch=1`；`msgbuf=1048576` → `4194304`（**必须与下一个补丁同进**） |
| `_work/patches-proposed/log-capture-msgbuf-xnu.patch` | XNU 源码树 | `bsd/sys/msgbuf.h`：`MAX_MSG_BSIZE` 1 MiB → 4 MiB。入库方式：存成 `patches/xnu/dagu-msgbuf-cap.patch` 并在 `patches/xnu/series` 加一行 |

> 任务里点名的 `log-capture-gpu-ring.patch` **没有单独拆出来**：msg 环和 GPU 环共用同一套
> 追加/刷块/跨重启续写代码、改的是同一个文件的同一处重写，拆成两个 diff 只会让第二个变成
> 第一个的超集。GPU 通道在补丁里是独立小节（`// ---- GPU line filter ----` + `boot_log_gpu`），
> 运行时用 `dagu-log-gpu=0` 即可整体关掉。若评审要求分离，正确做法是先把 `LogGpuBlocks` 设为 0
> 并把 `line_put` 替换成直通，而不是叠两个补丁。

### 5.2 解码/取证脚本

`_work/tools/forensics/bootlog-tools/decode-window.py`（新，与 `pull-bootlog.py --decoder` 兼容）：

```bash
# 解一份已有的 32 MiB 窗口（v5 老转储、v6 新转储都吃）
python3 _work/tools/forensics/bootlog-tools/decode-window.py --decode log.bin --out bootlog/
```

输出：`header.txt`（含 v6 的 `gpu_*`/`prev_*`/`sys_msg_bytes`）、`msgbuf.txt`（本次启动，
`msg_mode=1` 时按环重建并去掉块尾零填充）、`gpu.txt`（v6 的 GPU 专用通道）、
`slots.txt`/`latest.txt`，以及 **`segments.txt` + `segments/seg-NNN.txt`**：
按 4 KiB 块切代际，把「上几次启动残留的流」全部导出（v5 窗口的有效手段；v6 环形流不需要）。

### 5.3 主机侧回归（验证补丁逻辑，不刷机）

`_work/tools/forensics/bootlog-tools/hosted/`（`run.sh` + `test.cpp`）：把**真实的**
`package/BootLog.cpp` 编到主机上（只替换 2 行 ARM 计数器 asm 和 `weak_import` 属性），
用 32 MiB 假窗口 + 1 MiB 假 msgbuf 跑三个场景（增量回流、16 MiB 绕回、跨重启续写）。上次运行结果见 `hosted/last-run.log`。

### 5.4 已验证项

- **[已验证]** 三个补丁 `git apply -p1 --check` 全过；顺序 apply 后与 `/tmp` 工作副本逐字节一致。
- **[已验证]** 主机 harness 跑真实代码：`boot1 msg tail matches source tail = YES`、
  `boot1 gpu exact = YES`、`boot2 restored head=6291668 fill=212 boot_index=1 prev_state=2`、
  `wrap msg=16773843`（环满后仍是最新 16 MiB 的连续尾）、`wrap: gpu ends with this boot's GPU lines = YES`、`ALL OK`。
- **[已验证]** `decode-window.py` 能吃 v6 窗口（`msgbuf=16773843 gpu=3291934`）也能吃 v5 老转储
  （fl04：`salvage=3 segments`，第 2 段 121.594–285.875）。
- **[未验证]** 内核编译与真机启动（约束禁止跑 `build-all.sh` / 碰 `out/`）。这是唯一的空白。

---

## 6. 实施顺序

| 阶段 | 动作 | 需要刷机? | 风险 |
|---|---|---|---|
| **P0（立刻）** | 用 §7.1 的命令把手上 14 份 `log.bin` 重新解一遍，先拿到 149–250 s 的 GPU 行 | 否 | 无（只读） |
| **P1** | `git apply log-capture-ring.patch` → 重建内核+payload+bootimg（`build-all.sh boot` 之前先 `kernel`）→ 刷机 | 是 | 中：内核侧改动未经编译验证；首次启动必须核对 §7.2 |
| **P2** | `git apply log-capture-msgbuf.patch`；若要 4 MiB，同时把 `log-capture-msgbuf-xnu.patch` 存成 `patches/xnu/dagu-msgbuf-cap.patch` 并登记 `series` | 是（payload） | 低；**只改 board.toml 不改内核 = 静默退回 128 KiB**，务必成对 |
| **P3** | 取证流程：`pull-bootlog.py --decoder decode-window.py`；失败后**尽快**拉一次（≤1 h 内） | 否 | 无 |

**首次升级的已知一次性行为：** 盘上是 v5 头部时不满足 `prev.version >= 6`，新代码从 `head=0`
开始 —— 第一次启动会覆盖旧窗口。之后跨重启续写才生效。想保留旧数据，先按 P0 把当前 `log.bin` 备份出来。

**其他风险：**
- 16 MiB msg 区把 slot 区从块 257 挪到 6145：旧解码器读 `slot_first=0`… 实际它读头部字段，
  所以兼容；但**外部手工脚本**若硬编码 257 会失效。
- 写入放大降低后，`state=7` 会短暂出现在盘上（400 ms 窗口）。读的时候按
  `state in {1,2,4,5,6,7}` 解释，不要把它当异常。
- `__sync_bool_compare_and_swap` 是 clang 内建，XNU 内核态可用（`libkern/OSAtomic` 同源）；
  若某版本内核编译报 `-Werror`，可换成 `os_atomic_cmpxchg`（`<kern/atomic.h>`）。

---

## 7. 怎么证明修好了

**判据（唯一）**：任意时刻取回的窗口（含 panic 重启之后），解出来的数据里必须有
149–250 s 的 GPU 行；且 `header.txt` 能说明「这次启动活到第几秒、上一启动是怎么结束的」。

### 7.1 现在就做（不用刷机，验证 §1 的结论）

```bash
cd <工作区>
for f in gen/bootlog/*/*/log.bin; do
  python3 _work/tools/forensics/bootlog-tools/decode-window.py --decode "$f" --out /tmp/salvage
done
# 目标窗口的 GPU 行数（期望每份都 ≥ 700；已在 14 份转储上跑过，结果见 §1.3 的表）
for d in /tmp/salvage/*/*/; do
  n=$(cat "$d"segments/*.txt "$d"msgbuf.txt 2>/dev/null \
      | grep -a "GPU::" | awk -F'[][]' '$2+0>=149 && $2+0<=250 {n++} END{print n+0}')
  echo "$n  $d"
done
```

（`grep -a` 是必要的：残留段尾部可能带旧固件的二进制垃圾。）

单份深挖（fl04，应为 1202 行、含 `OPEN #4/#5` 那段）：

```bash
python3 _work/tools/forensics/bootlog-tools/decode-window.py \
  --decode gen/bootlog/boot-fl04-20261204-0430/untagged-035911/log.bin --out /tmp/fl04
grep -a -n "OPEN #5\|Query -> abi=2\|gmem=1179648" /tmp/fl04/*/segments/seg-001.txt | head
```

### 7.2 刷机后（一次开机就能判）

```bash
python3 _work/tools/forensics/bootlog-tools/pull-bootlog.py --out bootlog \
  --decoder _work/tools/forensics/bootlog-tools/decode-window.py
```

看起来应该像：

```
bootlog/untagged-<boot_id>: ... state=2(round-committed) msgbuf=NNNNNN gpu=NNNNN salvage=0 segments
  prev boot <id> state=2(round-committed) uptime=<U>s panic_attempts=0 resyncs=0
```

逐项判：

1. `header.txt` 里 `version=6`、`msg_mode=1`、`sys_msg_bytes=1048576`（或 `4194304`）、
   `gpu_blocks=2048`、`msg_head` 明显大于 `msg_bytes`。
2. `msgbuf.txt` 的**首行时间戳**应回到本次启动的早期（不再是「只剩 95 s」），
   跨度 = 从 BSD init 到最后一轮（≤2.1 h）。
3. `gpu.txt` 非空，且 `min(ts)..max(ts)` 覆盖你关心的窗口。
4. `state`：正常 `2`；`7` = **上一轮写盘卡死在 UFS**（这就是我们一直缺的那条证据，配
   `uptime_s` 直接给出卡死时刻）；`4/5/6` = 走了 panic 且落盘成功；`3` = writer 放弃。
5. 重启一次再拉：`boot_index` 递增、`prev_boot/prev_state/prev_uptime_s` 指向刚结束的那次启动、
   `msgbuf.txt` 里能在同一条流里看到 `=== boot N started; previous boot X state S uptime U ===`。
6. **目标窗口判据**：

```bash
grep -ac "GPU::" bootlog/*/gpu.txt                       # 期望：与这次开机的插件活动量相符
awk -F'[][]' '/GPU::/ && $2+0>=149 && $2+0<=250 {n++} END{print n+0" 行在 149..250 s"}' bootlog/*/gpu.txt
# 期望 ≥ 数百（实测同等活动量下 734–3118）
```

### 7.3 回归（改了补丁以后）

```bash
sh _work/tools/forensics/bootlog-tools/hosted/run.sh    # 必须打印 ALL OK
git apply -p1 --check _work/patches-proposed/log-capture-ring.patch
git apply -p1 --check _work/patches-proposed/log-capture-msgbuf.patch
git -C ../UniXNU apply --check _work/patches-proposed/log-capture-msgbuf-xnu.patch  # 在 XNU 树里
```

---

## 8. 未确认项（不猜）

1. **fl04 在 148 s 到底是 panic 还是 UFS 卡死** —— 两种都与数据一致（§2.5）。
   `state=7`（补丁后）能一次性区分；现在这份转储里没有区分所需的信息。
2. **`state=2` 的 14 份里，writer 是「跑完最后一轮后机器死掉」还是「3 次写错误后主动退出」** ——
   HEAD 的 `BootLog.cpp:237-239` 在放弃时**不写头部**，所以 `write_errors` 永远是 0，
   两种情况无法区分。补丁里改成每轮都写 `state`/`write_errors`，可区分。
3. **`prev_uptime_s` 的历史**：本次分析只能看到「上一次启动残留的最后时间戳」，
   拿不到它的 `state`/`rounds`（旧代码不留）。
4. **`CONFIG_MSG_BSIZE` 的实际值**：`msg_bytes` 最大 773 867 证明 ≥773 KB，
   但「1 MiB 是否每次都被装配上」只能靠补丁后的 `sys_msg_bytes` 直接读。
5. 96 秒这个数字与 `log-reserve`/`kLogReserveBlocks` 的关系：窗口大小恒为 32 MiB，
   与覆盖时长无关（覆盖 = 速率 × 容量），已排除。
