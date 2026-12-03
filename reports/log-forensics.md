# BootLog 取证：`OPEN #5` 之后系统到底发生了什么

> 取证对象：`gen/bootlog/*/untagged-*/`（14 个工件，13 个启动 + boot-fl02 目录下的 2 次导出）
> 结论级别：本文把每条判据分成 **[disk_fact]**（盘上比特/字节偏移）、**[code_fact]**（源码行）、**[inference]**（由前两者推得）。
> 所有路径相对工作区根 `/Users/lihaisong/Desktop/work/unixnu/unixnu-dagu`；源码在 `UniXNU-dagu/` 下。

---

## 0. 三句话结论（先看这里）

1. **没有任何一个工件在 `OPEN #5` 之后"什么都没有"。** 7 个工件里 `pid=58 this-pid-open#5` 存在，其中 6 个其后还有 **616–3673 行 / 75 KB–559 KB** 的内容；只有 `boot-l3fix-20261203-2045/untagged-202532` 其后仅剩 **11 行 / 1626 字节**（且停在一次 `runInner() enter Unknown ... in=8 out=64 call#4` 分派中途）。另外 7 个工件（含与截图完全对得上的 `boot-fl04`）**根本没有 `open#5` 落盘**——它们的最后一轮快照正好停在 `open#5` 之前。
2. **全部 14 个工件都找不到任何 panic 落盘痕迹**：header `state` 全为 `2`（`state=5` 才是 panic 落盘，见 README 与 `BootLog.cpp:287`）、`write_errors` 全为 0、`slots_written` 全为 0，msg 区里没有 `[boot_log] panic flush:`／`panic text (`／`[dagu] debugger entry op=`／`panic(cpu`／`Debugger called`／`MACH Reboot` 任何一条。
3. **结论：`open#5` 之后没有发生"会走 XNU panic 路径的 panic"——但也没有证据显示系统继续正常运行。** 盘上证据能严格证明的只有一件事：**最后一次成功提交的那一轮之后，`boot_log` 线程再也没跑过任何一轮**（否则 `state` 会变成 3，或者会落盘更新内容）。"是 panic 没落盘 / 是 hang / 是硬复位"**未确认**，缺的数据在 §8 列清。

---

## 1. 方法与复现

```bash
# 头解析 + msg 区/ slot 区提取 + 与 msgbuf.txt 对比（本文 §2/§3 的表由它生成）
python3 /tmp/lf/parse_bootlog.py  gen/bootlog/*/untagged-*/log.bin
python3 /tmp/lf/cmp_msg.py        gen/bootlog/<dir>/log.bin gen/bootlog/<dir>/msgbuf.txt
python3 /tmp/lf/scan_regions.py   # log.bin 里哪些块非零
python3 /tmp/lf/report.py         # §2/§4 的表
python3 /tmp/lf/panic_scan.py     # §5 的 panic 词表扫描
```

关键片段（可复现，全部只用标准库）：

```python
# 字段布局：与官方解码器 UniXNU-dagu/_work/tools/forensics/bootlog-tools/read-sheng-log.py:34-43
# 完全一致；与 UniXNU-dagu/package/BootLog.cpp:52-84 的声明顺序按 8 字节对齐后一致。
HEADER = struct.Struct('<8sIIQQ8I6I32s')        # 8+4+4+8+8+ 8*4 + 6*4 + 32 = 120 B
#  + EXPORT '<4I' @120  + EXPORT3 '<I' @136  + DIAG4 '<II' @140  + MSG5 '<4I' @148
#  => 164 B used, sizeof == 168 == header_bytes（尾部 4 B 对齐填充，盘上为 0）
msg  = log_bin[msg_first*4096 : msg_first*4096 + msg_bytes]     # msg_first=1
slot = log_bin[slot_first*4096 : (slot_first+slot_blocks)*4096] # slot_first=257, slot_blocks=16
```

---

## 2. ① 每个工件的 header 状态表 [disk_fact]

全部 14 个工件的**布局字段完全一致**：`magic=SHLOG001 version=5 header_bytes=168 first_lba=30641920 window_blocks=8192 msg_first=1 msg_blocks=256 slot_first=257 slot_blocks=16 gpt_open=0 gpt_last=0 export_first/ blocks/ bytes/ generation/ below 全 0 diag_first/diag_bytes=0 msg_mode=0 msg_resyncs=0 msg_head=0 tag=""`。
因此下表只列差异字段（证据：各目录 `header.txt`，与我用 `struct` 从 `log.bin` 块 0 解出的值逐字段相同）。

| 工件 | boot_id | state | rounds | write_errors | uptime_s | msg_bytes | slot_count | slots_written |
|---|---|---|---|---|---|---|---|---|
| boot-decoupled-20261203-2105/untagged-205112 | 1117242823 | 2 | 191 | 0 | 87 | 212184 | 0 | 0 |
| boot-fl01-20261204-0345/untagged-032522 | 1137142823 | 2 | 427 | 0 | 177 | 401322 | 0 | 0 |
| boot-fl02-20261204-0400/untagged-033649 | 788986200 | 2 | 197 | 0 | 82 | 212061 | 0 | 0 |
| boot-fl02-20261204-0400/untagged-034220 | 681032515 | 2 | 198 | 0 | 82 | 213397 | 0 | 0 |
| boot-fl03-20261204-0410/untagged-035103 | 590859728 | 2 | 611 | 0 | 253 | 584252 | 0 | 0 |
| **boot-fl04-20261204-0430/untagged-035911** | 1106770193 | 2 | 196 | 0 | 82 | 212216 | 0 | 0 |
| boot-l3-20261203-2035/untagged-201708 | 550872214 | 2 | 314 | 0 | 138 | 525810 | 0 | 0 |
| **boot-l3fix-20261203-2045/untagged-202532** | 595039044 | 2 | 191 | 0 | 87 | 216708 | 0 | 0 |
| boot-p1-20261203-2115/untagged-210318 | 589790093 | 2 | 598 | 0 | 249 | 773867 | 0 | 0 |
| boot-p1b-20261203-2130/untagged-212741 | 658492652 | 2 | 541 | 0 | 225 | 541557 | 0 | 0 |
| boot-sk01-20261204-0235/untagged-023009 | 1128747675 | 2 | **22** | 0 | **11** | 154231 | 0 | 0 |
| boot-sk02-20261204-0255/untagged-025728 | 760551590 | 2 | 286 | 0 | 119 | 290066 | 0 | 0 |
| boot-sk03-20261204-0310/untagged-030441 | 1132059448 | 2 | **22** | 0 | **11** | 154301 | 0 | 0 |
| boot-sk04-20261204-0325/untagged-031343 | 605277289 | 2 | 175 | 0 | 73 | 167745 | 0 | 0 |

### 2.1 state 的取值语义 [code_fact]

`UniXNU-dagu/package/BootLog.cpp`：

| state | 写入点 | 含义 |
|---|---|---|
| 1 | `:170 live->state = 1`（`boot_log_mark_boot`） | 本次启动已占窗，尚无一轮提交（rounds=0） |
| 2 | `:234 h.state = ok ? 2 : 3`（writer 每轮，header 最后写） | 该轮**写成功**并已提交 |
| 3 | 同上（ok=0） | 该轮写失败 |
| 5 | `:287 live->state = 5`（`boot_log_panic_flush`） | **panic 已落盘** |
| 6 | `:349 live->state = 6` + `:350 slots_written = phase` | panic 文本通道已落盘（phase 2/3） |

`UniXNU-dagu/_work/tools/forensics/bootlog-tools/README.md` 亦注明：「`state`（5=panic 落盘）」。

### 2.2 "哪些 boot 是非正常结束" [inference]

- **header 本身无法标记"非正常结束"**：14/14 都是 `state=2` + `write_errors=0`，即**每一次导出的最后一轮都是干净提交的**。真正能区分的是"最后一轮之后内容长什么样"，见 §4。
- `rounds` 不能跨启动直接比大小（`uptime_s` 是**相对 writer 启动**的，见 §9 第 2 条）：校验一致性 `rounds*0.4s ≈ uptime_s` 全部成立（例：fl04 `196*0.4=78.4` vs `82`；fl03 `611*0.4=244.4` vs `253`；sk01 `22*0.4=8.8` vs `11`），说明 writer 是**连续**跑了 `uptime_s` 秒，不是因为错误提前退出（`LogMaxErrors=3` 的错误退出路径 `:233-235` 会把 `boot_log_state` 置 3 并 return，但 header 里 `write_errors=0`）。
- 两个"最短启动"：`sk01`、`sk03` 都只有 22 轮 / 11s，且**两者最后一行是同一类消息**（`shared_region: ... check_np(...) vm_shared_region_start_address() failed`，`sk01:1708`(t=77.533574)、`sk03:1709`(t=78.069819)）。这是 14 个工件里唯一一对"以相同消息收尾且总时长几乎相同"的启动。

---

## 3. ② `log.bin` 解析验证 [disk_fact]

对 **14/14** 个工件：`log.bin[4096 : 4096+msg_bytes]` 与同目录 `msgbuf.txt` **逐字节相同**（sha256 相同）。例：

```
boot-fl04-20261204-0430/untagged-035911:
  header.msg_bytes = 212216
  log.bin msg payload = 212216 bytes sha256=d42db914a4c2f4da...
  msgbuf.txt          = 212216 bytes sha256=d42db914a4c2f4da...
  IDENTICAL
  slot area all-zero: True   (blocks 257..272)
```

`msg_mode=0` ⇒ 线性模式，`msg = msg[0:msg_bytes]`（与 `read-sheng-log.py:115-124` 的 `messages()` 完全一致），无需按 ring 回绕。所以 **`msgbuf.txt` 的最后一字节 = 最后一轮提交时内核 msg 环里最新的字节**——这是本文所有"内容在此处停止"判断的前提。

### 3.1 块占用 [disk_fact]

`scan_regions.py`：每个 `log.bin` 恰好 8192 块（32 MiB = `window_blocks`），非零块只有 **`[0..256]` 和 `[8191]`**；`[273..8190]` 全零。

- `[0]` = header；`[1..256]` = msg 区（`msg_first=1`、`msg_blocks=256`）；
- `[257..272]` = slot 区（`slot_first=257`、`slot_blocks=16`）——**恒为全零**，见 §6；
- `[8191]` 不是 BootLog 写的，是 `NativeUfs` 自己写盘自检留下的标记：`UniXNU-dagu/package/NativeUfs-dagu/NativeUfs.cpp:2990` 取 `rel = blocks - 1`，`:2980-2987` 定义 "UFSWTEST"+seq 图案。我用 seq=2 复算 4096 字节，与盘上块 8191 **逐字节相等**（`block8191 == UFSWTEST pattern(seq=2): True`）。这从第三个角度反证 `window_blocks=8192` 与块 0 号基址正确。

---

## 4. ③ 定位 `OPEN #5`：其后的内容（每个工件一行）

匹配式（严格）：`initWithTask() OPEN` 且含 ` pid=58 ` 且含 `this-pid-open#5 prevType=`（避免误吃 `#50..#59`）。
`log.bin` 内偏移 = `msgbuf.txt` 偏移 + 4096（`msg_first=1`）。

| 工件 | `OPEN #5` 行号 / 文件偏移 | 该行时间戳 | 其后行数 | 其后字节 | 最后时间戳 | 最后一行 |
|---|---|---|---|---|---|---|
| boot-decoupled/205112 | **无此行使** | — | — | — | 147.462840 | `GPU::run A650Accelerator.cpp:344 run() exit Unknown depth=0 pid=58 -> 0x0 Success` |
| boot-fl01/032522 | #1974 / 215276（log.bin 219372） | 150.105602 | **1445** | 186045 | 244.222263 | `A650UserClient.cpp:196 run() exit Unknown depth=0 pid=188 -> 0x0 Success` |
| boot-fl02/033649 | **无此行使** | — | — | — | 130.589569 | `A650UserClient.cpp:263 runInner() enter Query depth=1 pid=58 in=0 out=24 call#3` |
| boot-fl02/034220 | **无此行使** | — | — | — | 125.603138 | `A650UserClient.cpp:217 run() exit Unknown depth=0 pid=58 -> 0x0 Success` |
| boot-fl03/035103 | #1937 / 211997（216093） | 121.393284 | **2667** | 372255 | 285.875457 | 交错的 `so_gencnt: 783 t_state: LISTEN process: siriactionsd:190 ...`（行未对齐，见注） |
| **boot-fl04/035911** | **无此行使（文件正好停在它前一行）** | — | — | — | **147.718125** | `A650UserClient.cpp:278 noteClose() CLOSE ... this-pid-open#4 life=167.963ms calls=11 ...` |
| boot-l3/201708 | #1980 / 223034（227130） | 120.161901 | 1687 | 302775 | 169.190674 | `apfs_trim_to_prev_fsize:180: ...` |
| **boot-l3fix/202532** | #1975 / 215081（219177） | 120.110271 | **11** | **1626** | 120.325341 | `A650Accelerator.cpp:390 runInner() enter Unknown depth=0 pid=58 in=8 out=64 call#4` |
| boot-p1/210318 | #1964 / 214205（218301） | 120.601456 | 3673 | 559661 | 287.282818 | `DAGU-SURF: slot +0x2d0=fffffff8f0751ca0 first=unread` |
| boot-p1b/212741 | #1971 / 214956（219052） | 124.725793 | 2545 | 326600 | 266.567296 | `A650Accelerator.cpp:344 run() exit Unknown depth=0 pid=251 -> 0x0 Success` |
| boot-sk01/023009 | **无此行使** | — | — | — | 77.533574 | `shared_region: ... [1(launchd)] check_np(...) vm_shared_region_start_address() failed` |
| boot-sk02/025728 | #1967 / 214406（218502） | 129.521112 | 616 | 75659 | 166.697116 | `A650UserClient.cpp:65 ... OPEN pid=126 type=0x41476803 this-pid-open#8 ...` |
| boot-sk03/030441 | **无此行使** | — | — | — | 78.069819 | 同 sk01 的 `shared_region ... check_np failed` |
| boot-sk04/031343 | **无此行使** | — | — | — | 112.084357 | `ustate: caching container path {...}` |

注：fl03 最后一行是两条 printk 交错（多 CPU 并发写环），所以行首没有 `[ts]:`。这不影响"最后一字节 = 最新字节"的判断。

### 4.1 两个"内容几乎为 0"的工件，本质不同

**(a) `boot-l3fix-20261203-2045/untagged-202532` ——`open#5` 之后只有 11 行**（全文，`msgbuf.txt:1976-1986`）：

```
1976 [  120.145951]: [W GPU::life] A650Accelerator.cpp:160 ... ##### OPEN #5 pid=58: previous type=0x4147 ... -> SAME TYPE (enumeration/reopen) #####
1977 [  120.164841]: [I GPU::publish] ... [after mount] gpu addon: extensions stage=5 status=0, daemons stage=5 status=0, files=10 written=0 failed=0 error=0
1978 [  120.182949]: [I GPU::publish] ... === IOServiceOpen: AGXDeviceUserClient (type=0x4147) ===
1979 [  120.200915]: [I GPU::run] A650Accelerator.cpp:390 runInner() enter Unknown depth=0 pid=58 in=8 out=0  call#1
1980 [  120.218566]: [I GPU::run] A650Accelerator.cpp:344 run() exit  Unknown depth=0 pid=58 -> 0x0 Success
1981 [  120.236442]: [I GPU::run] A650Accelerator.cpp:390 runInner() enter Unknown depth=0 pid=58 in=8 out=24 call#2
1982 [  120.254159]: [I GPU::run] A650Accelerator.cpp:390 runInner() enter Query depth=1 pid=58 in=0 out=24 call#3
1983 [  120.272113]: [I GPU::client] A650Accelerator.cpp:421 runInner() Query -> abi=2 in=32 out=36 flags=0x2 max_bo=0x10000000
1984 [  120.289831]: [I GPU::run] A650Accelerator.cpp:344 run() exit  Query depth=1 pid=58 -> 0x0 Success
1985 [  120.307528]: [I GPU::run] A650Accelerator.cpp:344 run() exit  Unknown depth=0 pid=58 -> 0x0 Success
1986 [  120.325341]: [I GPU::run] A650Accelerator.cpp:390 runInner() enter Unknown depth=0 pid=58 in=8 out=64 call#4   ← 文件到此结束
```

**这不是"`open#5` 立刻死"**：客户端在 `open#5` 之后 215 ms 内正常完成了 4 次外部方法（call#1..#4 起了 3 次、Query 落了一次结果 `abi=2`）。
**"下一行必然是什么"是可算的** [disk_fact + inference]：同一文件里 `open#4` 走过**完全相同**的一行 `enter Unknown depth=0 pid=58 in=8 out=64 call#4`（`msgbuf.txt:1947`，t=119.618352），它 **17.598 ms 之后**就打印了嵌套的 `enter GetDeviceInfo depth=1 ... call#5`（`:1948`，t=119.635950）。所以本次快照时刻 `T0 ∈ [120.325341, 120.342939)`，停机发生在 `call#4` 的分派内部（进 `GetDeviceInfo` 之前/之中）。

**(b) `boot-fl04-20261204-0430/untagged-035911` ——`open#5` 压根没落盘**：最后 4 行（`msgbuf.txt:1941-1944`）：

```
1941 [  147.658332]: [I GPU::publish] A650UserClient.cpp:546 runInner() SetPriority foreground=1 background=3
1942 [  147.680887]: [I GPU::client]  A650UserClient.cpp:451 runInner() GetTimestamp -> ticks=0x5b60e292
1943 [  147.698779]: [I GPU::client]  A650UserClient.cpp:451 runInner() GetTimestamp -> ticks=0x5b660e1c
1944 [  147.718125]: [I GPU::life]    A650UserClient.cpp:278 noteClose() CLOSE how=clientClose pid=58 type=0x4147 this-pid-open#4 life=167.963ms calls=11 methods=[Unknown,Query,GetTimestamp,GetDeviceInfo,SetPriority]
```

**这一行 `life=167.963ms calls=11` 在 14 个工件里唯一命中 fl04**（`grep -n "167\.963"` 只有 `boot-fl04-.../msgbuf.txt:1944`），和截图里 `open#4` 的指纹完全一致；它后面紧跟的就是截图上那个 `open#5 / SAME TYPE`。
同一构建的紧邻行间隔可以量出"快照停在哪" [disk_fact]：本文件 `open#2` CLOSE→totals = 17.005 ms（147.144065→147.161070），`open#3` = 17.421 ms（147.343153→147.360574）。所以 `open#4` 的 `totals: opens=4 ...` 应在 **≈147.735** 出现——它不在文件里。
⇒ **`T0 ∈ [147.718125, ≈147.735)`**，即最后一轮快照发生在 `open#4` 关闭后 **不到 17 ms**。

> ⚠️ 与截图的一处**未解冲突**（不掩盖）：截图里前三次打点的 type 被抄成 `0x41476089` / `0x4147663f`，而 **14 个工件里都搜不到这两个值**；工件里的实际值是 `0x41476800` / `0x41476801` / `0x41476a3f`（例：`fl04/msgbuf.txt:1902,1913,1924`）。两种可能：抄录时字符被挤压读错，或截图来自一次**没有导出工件**的启动。无论哪种，"fl04 盘上内容停在 `open#4` 的 CLOSE 之后 17 ms 内、`open#5` 未落盘"这个盘上事实不变。

---

## 5. ④ panic 检索结果

### 5.1 词表扫描（14 个工件 × 24 个词）[disk_fact]

| 检索词 | 命中 |
|---|---|
| `panic(cpu`、`Invalid kernel stack pointer`、`Debugger called`、`Kernel trap` | **0/14 MISS** |
| `esr=`、`far=`、`lnk=`、`SError`（ARM64 异常寄存器转储特征） | **0/14 MISS** |
| `MACH Reboot`、`CPU halted`（`halt_all_cpus()` 的两条打印） | **0/14 MISS** |
| `boot_log] panic`、`panic flush`、`panic text (`（BootLog 自己的 panic 落盘标记） | **0/14 MISS** |
| `debugger entry op=`、`panic_msg=`、`[dagu] bt `（`dagu-panic-logging.patch` 的 panic 文本通道） | **0/14 MISS** |
| `please go to https`（panic 收尾提示） | **0/14 MISS** |
| `panic` | **1/工件，恒为同一行**（1-based）：`msgbuf.txt:68`(`fl04`) = `[ 52.411710]: dagu: panic capture buffer 65536 bytes` |
| `watchdog` | 1/工件，均为 `watchdogd` 进程名（`fl04:1783`、`decoupled:1785`），非超时 |
| `stall` | 4–8/工件，全部是 `install...`（如 `installcoordinationd`）子串误命中 |

**关于那唯一一条 `panic` 命中的性质（重要，别误读）**[code_fact]：`dagu: panic capture buffer 65536 bytes` 是 `UniXNU-dagu/patches/xnu/dagu-panic-logging.patch:54` 在 `debug_log_init()` 里打印的**启动期**语句，它同时**证明了带 panic 钩子的补丁确实编进了这批内核**（因为 `gPanicBase` 为 NULL 才会走这个分支，紧随其后的 `debug_log_init: Error!! gPanicBase is still not initialized` 也在 `msgbuf.txt:68,70`）。这不是 panic。

### 5.2 上下文（`panic` 唯一命中前后各 5 行，`boot-fl04/.../msgbuf.txt:62-74`）

```
62 [   52.409354]: Scheduler: Default of edge
63 [   52.409377]: Setting scheduler priority decay band limit 18
64 [   52.409394]: standard timeslicing quantum is 10000 us
65 [   52.409406]: standard background quantum is 2500 us
66 [   52.410953]: BANK subsystem is initialized
67 [   52.411047]: mig_table_max_displ = 54 mach_kobj_count = 372
68 [   52.411710]: dagu: panic capture buffer 65536 bytes          ← 唯一 "panic" 匹配
69 [   52.411725]: debug_log_init: Error!! gPanicBase is still not initialized
70 [   52.424219]: debug_log_init: Error!! gPanicBase is still not initialized
71 [   52.424298]: Registered coredump handler for kernel
72 [   52.425587]: iBoot version:
73 [   52.425597]: iBoot Stage 2 version:
74 [   52.435838]: Kernel kext log filter 0xff per kextlog boot arg.
```
这是开机 ~52 s 处的常规初始化序列，与 GPU/`open#5` 无关。

### 5.3 为什么"日志里没有 panic 字样"本身**不能**证明没 panic [code_fact]

`osfmk/kern/debug.c` 的 panic 文本走 `paniclog_append_noflush` / `consdebug_putc`（串口+paniclog 缓冲），**不进 `msgbuf`**。所以正确判据是 BootLog 自己的落盘标记，而不是字符串：

1. 钩子位置：`dagu-panic-logging.patch:112-113` 在 `panic_trap_to_debugger()` **最开头**调用 `boot_log_panic_flush()`；`:137` 与 `:153` 在写 panic 文本后调 `boot_log_panic_flush_text(2)`；`:15` 在 `SavePanicInfo()` 里（本板 `gPanicBase==NULL`）调 `boot_log_panic_flush_text(3)` 然后 `for(;;)`。
2. 落盘效果：`BootLog.cpp:287 live->state = 5`，`:349-350 state = 6; slots_written = phase`，并且 panic 文本会被拼进 msg 区（`:269` 的 `\n[boot_log] panic flush: round %u, uptime %us\n`、`:321` 的 `\n[boot_log] panic text (%u bytes):\n`）。
3. 前置条件不成立时才不落盘：`BootLog.cpp:257-262` 的早退条件只可能是 `boot_log_live==NULL`（UFS 未发布 → 本次启动前 ~30–65 s）或 `native_ufs_log_panic()` 返回 0；而 `NativeUfs.cpp:1873-1877` 的 `native_ufs_log_panic()` 只做 `gHostPanic = true; return gLogRegionBlocks != 0;`——本次启动已写了几百轮，`gLogRegionBlocks != 0` 必然成立。
⇒ `state` 仍是 `2` 且 msg 区没有那两条标记，**与"panic 走到了 `panic_trap_to_debugger`"不相容**（除非存储写在此刻整体失效）。

---

## 6. ⑤ `slots.txt` 与 `latest.txt`：为什么全是 0 字节（**不是崩溃证据**）

14/14 个工件 `slots.txt` = 0 字节，`latest.txt` = 0 字节。**这是源码决定的必然结果，不是异常。**

- 导出器逻辑 [code_fact]（`UniXNU-dagu/_work/tools/forensics/bootlog-tools/read-sheng-log.py:145-152`）：
  ```python
  count, written = h['slot_count'], h['slots_written']      # 0, 0
  first = max(0, written - count)                            # 0
  slots = []
  for n in range(first, written): ...                        # range(0,0) → 空
  (run/'slots.txt').write_text('\n'.join(slots))              # → ''
  (run/'latest.txt').write_text(slots[-1] if slots else '')   # → ''
  ```
  `slot_count=0` 且 `slots_written=0` ⇒ 循环 0 次 ⇒ 两个文件都写空串。
- 生产者逻辑 [code_fact]：`BootLog.cpp:125-127` 只**填字段**（`slot_first=257`、`slot_blocks=16`、`slot_count=0`），全文再没有任何一处写 slot 区；`:6-7` 的注释明说："Only the writer and the message stream are kept; **text slots, export and diagnostics are not in this minimal version**"。
- 盘上验证 [disk_fact]：`log.bin` 块 257..272 全零（§3.1），`export_*`/`diag_*` 全 0，所以也不存在 `export.bin`/`export/`。
- `latest.txt` 的语义是"最后一个 slot 的文本"（不是"最新一行 kmsg"），所以它空 = 没有 slot，**与最后一轮内容无关**。

**结论**：这两个文件的空内容对"`open#5` 之后是否崩溃"**零信息量**；真正承载信息的是 `header.state`、`rounds` 与 `msgbuf.txt` 的尾部。

---

## 7. ⑥ 屏幕最后一行（`...ANARCH Reboot`）

### 7.1 事实

- [disk_fact] **14 个工件的 msg 区里都不存在 `Reboot` / `reboot` 字样**（早期 grep 命中的 12 条全是 `/private/preboot/...` 路径里的 `preboot` 子串）。也不存在 `MACH Reboot`、`CPU halted`。
- [code_fact] 本内核里唯一能在尾态打出"…Reboot"的字符串是 **`MACH Reboot`**：`osfmk/arm64/machine_routines.c:804`，在
  ```c
  void halt_all_cpus(boolean_t reboot) { if (reboot) { printf("MACH Reboot\n"); PEHaltRestart(kPERestartCPU); } ... }
  ```
- [code_fact] **`MACH Reboot` 不能区分 panic 与正常重启**，两条路都会走到它：
  - 正常重启：`osfmk/kern/machine.c:252 halt_all_cpus(!(options & HOST_REBOOT_HALT))`；
  - panic：`osfmk/kern/debug.c:1344`（`kdp_machine_reboot_type()` 里 `PEHaltRestart(type)` 之后那句 `halt_all_cpus(TRUE)`），而 `panic()` 在不带 `panicDebugging` 时会调 `kdp_machine_reboot_type(kPEPanicRestartCPU, ...)`（`debug.c:1650-1652`）。
- [disk_fact] 它**不可能**出现在盘上：`printf("MACH Reboot")` 之后紧接着 `kPEHaltRestart`，中间没有 400 ms 让 writer 提交一轮。

### 7.2 判断

**未确认。** 证据不足以下结论，理由是可证的：

1. 屏幕那行的真实字节串没有被保存成任何工件（无串口捕获、无照片原件、无 msg 区命中）；`…ANARCH Reboot` 既不是本内核任何字符串的字面量，也无法与 `MACH Reboot` 建立可验证的映射。
2. 即使确认它是 `MACH Reboot`，按 §7.1 它同时属于"正常重启"和"panic 后重启"两条路径，**判别力为零**。
3. 有判别力的那一行（panic 正文 `panic(cpu N caller 0x...)` / `Debugger called: <...>`）在截图描述里位于 `open#5` 与末行之间——**需要该区间的原始文本**才能定性。

### 7.3 要定这件事最少还缺什么

1. **崩溃后立刻再导出一次该窗口**（`STATE` 会告诉我们 panic 是否落盘），或
2. **panic 屏/串口的原始照片或文本**（含 `open#5` 到末行之间的全部行），或
3. **`SavePanicInfo()` 之后的 panic 文本**——本板 `gPanicBase` 为 NULL，panic 文本只存在内核 64 KiB 缓冲 `dagu_panic_capture`（patch:50-55）里，只有在 `boot_log_panic_flush_text()` 成功时才落盘，所以没有它就是没有；或
4. **NOR panic log**：`msgbuf.txt` 显示本次启动注册了 `AppleARMNORPanicLog` / `AppleARMNORPanicLogDevice`（`fl04:487,495`），该设备的持久区是独立的另一条通道，本次工件未包含。

---

## 8. 结论：`open#5` 之后系统是否崩溃？

### 8.1 能严格证明的（[disk_fact] + [code_fact] ⇒ [inference]）

1. **`open#5` 这个事件本身不致命。** 6 个工件在 `pid=58 open#5` 之后还活了 **75 KB–559 KB / 616–3673 行 / 37–167 秒**；`fl03` 里同一个 `open#5`（`prevMethods` 列表逐字相同）正常跑了 **21.3 s、51 次调用**后 `clientClose` 干净关闭（`fl03/msgbuf.txt:1937` → `:2153 CLOSE ... this-pid-open#5 life=21343.653ms calls=51`）。`l3fix` 里 `open#5` 之后也正常完成了 4 次方法分派（§4.1a）。
2. **14/14 个启动都没有 panic 落盘。** `state=2`（不是 5/6）、`write_errors=0`、`slots_written=0`，且 msg 区无 `[boot_log] panic flush:` / `panic text (` / `[dagu] debugger entry op=`。按 §5.3 的钩子位置与前置条件，这**与"内核 panic 走到 `panic_trap_to_debugger`"不相容**。
3. **停机点在最后一轮提交之后不到一个扫描周期。** writer 每轮末尾写 `state`（`BootLog.cpp:234`），失败则下一轮会写 3；`state` 仍是 2 且内容比最后一轮更新过（截图上 `open#5` 证明 kprintf 仍在向 msgbuf 写），**却没有更新的轮次落盘** ⇒ **`boot_log` 线程在那之后没有再执行过任何一轮**。
   - `fl04`：`T0 ∈ [147.718125, ≈147.735)`，下一轮应落在 `T0+400 ms±写盘耗时` ⇒ 停机区间 **≈ 147.74 – 148.19 s**；而按 `fl03` 的同构时序（`open#4` CLOSE → `open#5` = 131.09 ms）推，`open#5` 大约打印在 **≈147.85 s**，即在 `T0` 之后。**⇒ 内核在 `open#5` 打印之后、`≈148.19 s` 之前失去前进能力。**
   - `l3fix`：`T0 ∈ [120.325341, 120.342939)`，停机区间 **≈ 120.34 – 120.75 s**，停在 `open#5` 客户端第 4 次方法（`in=8 out=64`，随后应嵌套 `GetDeviceInfo`）的分派内部。
4. **"最后一轮之后 `boot_log` 线程再没跑过任何一轮"与"导出前没有下一次启动覆盖该窗口"是两件独立的事，都已确认。** 每个 boot 都用同一个窗口（`first_lba=30641920`，14/14 相同），`boot_log_mark_boot()` 会在 UFS 发布后**立刻**写 `state=1, rounds=0, msg_bytes=0`（`BootLog.cpp:170-172`，`NativeUfs.cpp:3125-3130`）。14 个工件里**没有一个是 `state=1`**，所以导出时窗口里躺着的是**该次启动自己的最后状态**，不是被后续启动覆盖过的残留。

### 8.2 不能证明的（明确"未确认"）

| 命题 | 判定 | 依据 |
|---|---|---|
| `open#5` 之后发生的是 **XNU panic** | **未确认（且现有证据不支持"走了标准 panic 路径"）** | §5.3：钩子在 `panic_trap_to_debugger` 第一行，`native_ufs_log_panic()` 必然返回 1，`state` 会变 5/6；实际是 2 |
| `open#5` 之后是 **hang / 死锁**（线程不前进，无 panic） | **未确认但与证据一致** | 证据只覆盖到"writer 线程不再前进"；hang 与 panic-spin 在盘上不可区分 |
| `open#5` 之后是 **固件/看门狗硬复位**（不经 XNU debugger） | **未确认且无法排除** | 这类复位不调用 `boot_log_panic_flush()`，`state` 会保持 2——与观测一致 |
| 屏幕末行是 panic 输出被挤压 | **未确认** | §7.2 |
| 屏幕末行是正常 reboot 提示 | **未确认** | §7.2（`MACH Reboot` 两条路径共用） |
| GPU 客户端 `open#5` 是崩溃根因 | **未确认** | 反证：`fl03` 同一个 `open#5` 活了 21 s（§8.1-1）；`fl04` 的盘上内容停在 `open#4` 而非 `open#5` |

### 8.3 缺什么数据才能定（按性价比排序）

1. **崩溃后立刻再导一次 `gen/bootlog`**（同一窗口）——若 `state=5/6`，就抓到 panic 落盘；若仍是 2 且 `rounds` 未变，就把"panic vs 硬复位/hang"缩小到后两者。**这是最便宜的判别。**
2. **panic 屏/串口的原始照片**，必须包含 `open#5` 到末行之间的全部行（`panic(cpu N caller ...)`、`Debugger called: <...>`、`[dagu] bt ...`）。
3. **`dagu_panic_capture` 缓冲**：本板无 pram 区，panic 正文只在 `debug_log_init` 分配的那 64 KiB 里（`patch:50-55` 已由 `msgbuf.txt:67` 证实生效），非落盘不可取——可作为"要不要加一个 panic 早期落盘钩子"的改进项。
4. **NOR panic log**（`AppleARMNORPanicLogDevice`，`msgbuf.txt:495`）的独立导出通道。
5. 若怀疑 hang：加 **`dagu-watch=1`** 心跳（`BootLog.cpp:196-212`，每 5 s 打 `[dagu] beat t=.. rounds=..`）。**本次 14 个工件全部没有 `[dagu] beat` 行**（`grep "\[dagu\]"` = 0 命中），说明 `dagu-watch` 没有打开——这正是"无法区分安静内核与挂死内核"的原因，也是下一轮最容易补上的一个开关。

---

## 9. 解析中发现的源码 / 布局不一致与坑（重要发现）

> 结论先说：**`version=5`、`header_bytes=168`、字段顺序、`msg_first/msg_blocks/slot_first/slot_blocks` 与盘上实际布局完全一致，没有错位。** 我用两套独立实现（手算偏移的 `parse_bootlog.py` 与官方 `read-sheng-log.py` 的 `struct` 定义）交叉验证，并拿 `msgbuf.txt` 做了逐字节比对。下面是不一致但**不影响本文结论**的 5 条：

1. **`rounds`/`uptime_s` 的注释性误导**（`BootLog.cpp:5`）：头注释说 "message area at blocks 1..32"，但实际 `LogMsgBlocks = 256`（`:43`），盘上 `slot_first=257` 也证明是 256 块而不是 32 块。**注释是旧的，代码是对的。**
2. **`uptime_s` 不是内核 uptime，而是"writer 启动以来"的秒数**（`:192 const uint64_t start = log_ticks();` → `:203 h.uptime_s = (began - start) / f`）。所以 `fl04` 的 `uptime_s=82` **不等于**"这次启动只活了 82 s"——它的日志实际覆盖到 `t=147.718 s`（writer 在 t≈65.7 s 才被 `NativeUfs` 启动，`NativeUfs.cpp:3125`）。同理 `sk01/sk03` 的 `uptime_s=11` 对应 `t≈77.5/78.1 s`。**跨启动比较 `uptime_s`/`rounds` 无意义，只有"`rounds*0.4 ≈ uptime_s` 成立与否"有意义。**
3. **`slots_written` 字段被复用为 panic phase**（`:350 live->slots_written = (uint32_t)phase`），而 v2 布局里它是"已写 slot 数"。一旦 `boot_log_panic_flush_text()` 成功，导出器会拿 `slots_written=2/3` 去当 slot 数解码，`slot_count` 又是 0 ⇒ `read-sheng-log.py:150` 的 `n % count` 会 **ZeroDivisionError**（`range(max(0, written-count), written)` 在 `count=0, written>0` 时非空）。本次因 `slots_written=0` 侥幸不触发。**这是真格式缺陷，值得记一条。**
4. **`export_*` / `diag_*` 字段存在但永远为 0**（`BootLog.cpp:6-7` 自述"minimal version 不含 export/diagnostics"）。所以 `log.bin` 里 `[273..8190]` 全零、`header.txt` 的 `export_*` 全 0，导出器也不会产出 `export.bin`。不是错位，是能力缺失。
5. **各工件的 `__LINE__` 指纹互不相同，且没有一个与当前工作树完全相同**（说明日志来自不同构建，读代码时要按构建对齐）：

   | 构建族 | 代表工件 | `OPEN` | `OPEN #N` 横幅 | `CLOSE` | `totals:` | `clientClose #` |
   |---|---|---|---|---|---|---|
   | 单文件 `A650Accelerator.cpp` | l3 / l3fix / p1 / p1b / decoupled | `:153` | `:160` | `:375` | `:380` | `:236` |
   | 拆分后 `A650UserClient.cpp` 早期 | fl01 / fl03 / sk02 | `:86` | `:93` | `:272` | `:277` | `:195` |
   | 拆分后 `A650UserClient.cpp` 较晚 | **fl04** / sk02(部分) | `:86` | `:93` | **`:278`** | **`:283`** | `:195` |
   | 当前工作树 `UniXNU-dagu/package/Gpu/service/A650UserClient.cpp` | —（无工件对应） | `:84` | `:91` | `:274` | `:282` | `:195` |

   即：某个 `CLOSE` 在三族里分别是 375 / 272 / 278，而**当前树是 274**。**没有工件是当前树的产物**，行号映射误差 ±4 行。`runInner` 里 `Query ->`（现 `:324`）与 `GetTimestamp ->`（现 `:450`）也各有 2 行漂移。

---

## 10. 证据索引（一句话一条，可逐条复核）

| # | 判定 | 证据位置 |
|---|---|---|
| E1 | 14 个工件 header 全 `state=2`、`write_errors=0`、`slot_count=slots_written=0` | `gen/bootlog/*/untagged-*/header.txt`；`log.bin` 块 0 偏移 +84/+72/+56/+60 |
| E2 | msg 区 = `msgbuf.txt` 逐字节相同（14/14） | `log.bin[4096:4096+msg_bytes]` vs `msgbuf.txt`，sha256 相同 |
| E3 | `header_bytes=168`、`version=5`、字段顺序与源码吻合 | `BootLog.cpp:52-84,118-127`；`read-sheng-log.py:34-43` |
| E4 | `log.bin` 只有块 `[0..256]`、`[257..272]`（全零）、`[8191]` 非零 | `scan_regions.py`；块 8191 = UFSWTEST(seq=2)，见 `NativeUfs.cpp:2980-2990` |
| E5 | 截图指纹 `life=167.963ms calls=11` 唯一命中 fl04 | `boot-fl04-.../msgbuf.txt:1944` |
| E6 | fl04 `open#5` 未落盘；`totals` 应出现于 ≈147.735 而缺失 | `fl04/msgbuf.txt:147.144065→147.161070`、`147.343153→147.360574`、末行 `147.718125` |
| E7 | l3fix `open#5` 后仅 11 行，且同构下一行间隔 17.598 ms | `l3fix/msgbuf.txt:1947-1948` vs `:1986` |
| E8 | fl03 同一个 `open#5` 正常存活 21.3 s / 51 次调用 | `fl03/msgbuf.txt:1937`、`:2153` |
| E9 | panic 钩子在 `panic_trap_to_debugger` 首行，且前置条件必然满足 | `dagu-panic-logging.patch:112-113,137,153,15`；`BootLog.cpp:257-262,287,349-350`；`NativeUfs.cpp:1873-1877` |
| E10 | panic 文本不进 msgbuf，故只能靠 BootLog 标记判 panic | `osfmk/kern/debug.c:1447,1466,1652`（`paniclog_append_noflush`/`consdebug_putc`） |
| E11 | `slots.txt`/`latest.txt` 空 = `slot_count=0` 的必然结果 | `read-sheng-log.py:145-152`；`BootLog.cpp:125-127,6-7` |
| E12 | `MACH Reboot` 在 panic 与正常重启两条路都会打印 ⇒ 无判别力 | `arm64/machine_routines.c:801-806`；`kern/debug.c:1344,1650-1652`；`kern/machine.c:252` |
| E13 | 每个启动用同一窗口，`mark_boot` 立即写 `state=1`，故工件即该次启动末态 | `header first_lba=30641920`（14/14）；`BootLog.cpp:166-175`；`NativeUfs.cpp:3125-3130` |
| E14 | 14/14 无 `[dagu] beat` ⇒ `dagu-watch` 未开 ⇒ 无法区分安静内核与挂死 | `BootLog.cpp:196-212`；`grep "\[dagu\]"` = 0 |

---

## 附录 A：完整可复现片段（其余脚本在 /tmp/lf/，均已随本文贴出关键逻辑）

```python
# ---- 严格匹配 pid=58 的第 5 次 open（避免误吃 this-pid-open#50..#59）----
OPEN5 = re.compile(rb'pid=(\d+) .*this-pid-open#5 prevType=')
hits = [i for i, l in enumerate(lines)
        if OPEN5.search(l) and b" pid=58 " in l and b"initWithTask() OPEN" in l]
after_lines = len(lines) - 1 - hits[0]
after_bytes = (offs[-1] + len(lines[-1])) - offs[hits[0]]      # offs = 各行首字节偏移

# ---- panic 词表（14 个工件 × 24 个词，全部在 msgbuf.txt 全文上做字面子串匹配）----
TERMS = [b"panic(cpu", b"Invalid kernel stack pointer", b"Debugger called", b"Kernel trap",
         b"esr=", b"far=", b"lnk=", b"SError", b"MACH Reboot", b"CPU halted",
         b"boot_log] panic", b"panic flush", b"panic text", b"debugger entry op=",
         b"panic_msg=", b"[dagu] bt ", b"please go to https", b"Please go to https",
         b"panic", b"watchdog", b"WDOG", b"stall"]

# ---- 块占用扫描（证明 slot 区全零、块 8191 是 UFSWTEST）----
nz = [i for i in range(0, len(data), 4096) if any(data[i:i+4096])]
```

```bash
# 一键复核本文所有数字（在工作区根执行）
python3 /tmp/lf/report.py        # §2 / §4 三张表
python3 /tmp/lf/cmp_msg.py gen/bootlog/boot-fl04-20261204-0430/untagged-035911/log.bin \
                           gen/bootlog/boot-fl04-20261204-0430/untagged-035911/msgbuf.txt
python3 /tmp/lf/panic_scan.py    # §5 词表
python3 /tmp/lf/scan_regions.py  # §3.1 块占用
```
