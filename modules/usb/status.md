# `dagu` USB 子系统状态（CDC 控制台 + 原生 usbmux 设备链路）

> 状态：**M3 USB Phase 2 的 L1 已达成（2026-12-09，`v50` 真机实测）**——macOS 通过原生 usbmux 把 dagu 当 iPadOS 设备使用：`pymobiledevice3 usbmux list` 能列出设备、`lockdown info` 可读、`syslog live` 实时设备日志、`afc` 双向文件通道、`crash ls` 崩溃报告通道全部跑通，且 **256 KiB / 1 MiB 双向传输逐字节一致**，**不再需要进 TWRP**。
> **口径说明**：本文的「L1」指 M3 的第一层交付目标（主机识别 + 基础通道），**不是** [`bringup-playbook.md`](../../knowledge/bringup-playbook.md) §6 验收阶梯里的 L1（构建与产物校验）。
> **唯一事实源**：代码 `package/drivers/Usb/`（`libUsb.a`；`DaguUsbCdc.cpp`、`DaguUsbMux.{h,cpp}`、`DaguUsbHostMarker.{h,cpp}`、`DaguUsbWire.h`、`DaguUsbHw.h`、`DaguUsbCommands.h`）、构建 `package/drivers/Usb/build.mk` + `scripts/dagu/module.mk`（原 `scripts/dagu/dagu-usb.py` 已删除）、用户态脚本 `scripts/dagu/userland/{dagu-lockdown-pairtrust,dagu-diag-userland}.py`、XNU 补丁 `patches/xnu/usb-console/`（`dagu-procdiag-export.patch`、`dagu-filecat-export.patch`）+ `patches/xnu/series`、构建封装 `_work/tools/build/build-boot.sh`（自动加载 `build/hooks/hooks-build.env`）。本文件只记录**架构、通关因果链、验收证据与遗留项**，不重复代码细节。
> **2026-12-17 架构同步（最新真值）**：① 模块已迁入四层 `package/{core,soc,drivers}` 布局，USB 驱动目录 `package/UsbDagu/` → **`package/drivers/Usb/`**，静态库 `libUsbDagu.a` → **`libUsb.a`**（`package/drivers/Usb/build.mk:6-7`）；② 用户态构建/配对脚本收口到 **`scripts/dagu/userland/`**（`dagu-lockdown-pairtrust.py`、`dagu-diag-userland.py` 等），SysHook **Phase 3 瘦身完成**——`dagu-syshook-mount.patch` 是唯一挂载钩子，具体 Hook 由 `package/core/SysHook/hooks/ipados-17.7.11-21H461/*.toml` 声明、`scripts/dagu/compose-hooks.py` 单趟编排（产出 `build/hooks/{<profile>-addon.bin,hooks-trust.json,hooks-build.env}`，`build-boot.sh` 自动加载）；③ 诊断类 XNU 补丁迁至 **`patches/xnu/usb-console/`**，`dagu-lockdown-trace.patch` / `dagu-death-report.patch` / `dagu-lockdown-pairtrust-mount.patch` / `dagu-data-mount-wait.patch` **已退役删除**（详见 §3 表）。
> 证据级别沿用 `work-rules.md` §2 四档：`已实测` / `已读取` / `待验证` / `已排除`。本文所有地址、哈希、行号均于 2026-12-09 23:4x 重新核实（v50 收口）。
> **v50 修掉 v49 的两个硬缺陷**：① TCP `seq`/`ack` 由 16 位升为 RFC 793 32 位，根除跨 65,535 B 回绕卡死 30 s（§5.1）；② 构建补传 Audio HAL CDHash，owner TC 回到双哈希（§7.1）。

---

## 1. 架构（已实测）

### 1.1 一个 DWC3 控制器，两种身份

`dagu-usb-id` 与 `dagu-usb` 正交：前者只决定**主机在线上看到什么**，后者决定控制台是否启动（`DaguUsbCdc.cpp:300-322`）。

| 身份 | VID/PID | 配置描述符 | 用途 |
|---|---|---|---|
| `legacy` | `0x1209/0x0001` | 67 B，2 接口（CDC 控制 + CDC 数据） | 历史行为，救砖/低层排障 |
| `apple`（**现行**，`board.toml:119`） | `0x05AC/0x8600` | 98 B，**3 接口 + IAD**（CDC 控制 0 + CDC 数据 1 + vendor 2） | 主机 usbmuxd 认作 Apple 复合设备 |

- `board.toml:118-119` 现为 `dagu-usb=1` + `dagu-usb-id=apple`；`legacy` 分支代码路径保留，可随时回退。
- 端点映射（`DaguUsbWire.h:172-206`，与 DWC3 物理端点同表）：`0x01→dep2`（CDC OUT）、`0x81→dep3`（CDC IN）、`0x82→dep5`（interrupt 16 B）、`0x03→dep6`（vendor OUT）、`0x83→dep7`（vendor IN）。
- 复合设备必须是 IAD（`bDeviceClass/SubClass/Protocol = 0xEF/0x02/0x01` + 8 B IAD），否则 macOS 不把 interface 2 交给 usbmuxd（`DaguUsbWire.h:160-171`）。
- 控制台（CDC-ACM）与 usbmux（vendor）**共用同一个 event ring、DMA 块与中断**；`usb.mux` 会话表 4 槽（`DaguUsbMux.h:87` 的 `DAGU_MUX_MAX_SESSIONS`）。

> 任务口头说的「双接口复合设备」指**两个 function**（CDC + Vendor）；描述符层面是 3 个 interface，以 `DaguUsbWire.h` 为准。

### 1.2 数据通路

```text
macOS usbmuxd / pymobiledevice3
        │  vendor bulk OUT 0x03 (dep6)  /  bulk IN 0x83 (dep7)
        ▼
DaguUsbMux.h   纯逻辑编解码（无 IOKit/USB/socket，host 单测钉死）
  proto 0 版本协商（20 B 帧，features=8）
  proto 2 plist 消息（**不**进 TCP 状态机）
  proto 6 真 TCP 段（32-bit seq/ack、16-bit window、checksum 置零）
        │  DaguMuxAction
        ▼
内核 TCP socket connect(127.0.0.1:<host dport>)   常态 62078 = lockdownd
        ▲
        └── 应答段回到 dep7（与 CDC bulk IN 共用 ZLP 规则）
```

- 设备永远是 TCP 被动侧：宿主先发 SYN，设备先 `connect(127.0.0.1:62078)` 再回 SYN-ACK（`DaguUsbMux.h:32-45`）。
- 帧格式：v1 8 B 头（proto/length）；v2 16 B 头 = proto/length/magic/`tx_seq`/`rx_seq`。宿主发 `0xFEEDFACE`，设备发 `0xFACEFACE`，解析两值都收（`DaguUsbMux.h:69-74`）。
- 有意简化：无重传队列（重复/乱序段丢弃并重发当前 ACK）、窗口固定 `0x0200`、checksum 置零（实测宿主不校验，但真实求和已实现备查）。

---

## 2. 六层通关因果链（每层一条提交 + 一条判据）

> 「卡点」全部由真机日志/lockdownd 反汇编定位；下表按自上而下顺序，前一层不过后一层看不到。
>
> 提交口径：v19–v49 的 21 笔已在 2026-12-09 squash 为**单笔提交 `ca71b5b`**（`19 files changed, +10042 −496`），v50 的 TCP 32-bit seq 修复也在该提交内。表中 `（vNN）` 是该能力**首次真机通过**的阶段标记，不是独立提交。

| # | 层 | 卡点（实测现象） | 解法 | 提交 / 镜像 |
|---|---|---|---|---|
| 1 | 服务 | lockdownd 在 `create_cesm_context()` 里要 FairPlay，设备没有 | ADT root `model = "iPad7,1iFPGA"` 命中苹果自带跳过分支（`MachineHack` 偏好为空 + `ProductType` 含 `iFPGA`） | `ca71b5b`（v38）；`board.toml:199-206` |
| 2 | 协议 | 宿主对设备出站帧静默丢包 | 按 `AppleUSBDeviceMux` 反汇编修正四处：`tx_seq` 从 0、`rx_seq` 初值 `0xFFFF`、数据段只发 ACK（`0x10`，SYN-ACK 才 `0x12`）、magic 写 `0xFACEFACE`、length 含头 | `ca71b5b`（v43） |
| 3 | 系统 | lockdownd 判定「USB or proxy host no longer connected」 | 发布两类 IOKit 服务：`AppleUSBDeviceMux`（只开门控，无属性）+ `IOUSBDeviceInterface`（`USBDeviceFunction="AppleUSBMux"`、`IsActive=true`）。匹配语义经 XNU 源码核实：`IOServiceMatching(name)` 是**精确类名**查表，故对象本身必须是该类的实例 | `ca71b5b`（v44/v45）；`DaguUsbHostMarker.{h,cpp}` |
| 4 | 安全（一） | 信任弹窗要 SpringBoard 的 `com.apple.springboard.CFUserNotification` 权限 + audit token，lockdownd 两样都没有 → 永远 `UserDeniedPairing` | patch `ask_user_to_trust`（VA `0x100016278`）：`sub sp,sp,#0xa0` → `mov x0,#0; ret`，并把补丁件 **union-mount 到 `/usr/libexec`**，让 `launchd` 走原路径也拿到补丁件 | `ca71b5b`（v47/v48）；`patches/xnu/dagu-lockdown-pairtrust-mount.patch` |
| 5 | 安全（二） | 补丁件从 owner Data 执行被 AMFI 拦：`Launch Constraint Violation (enforcing) c[8]p[1]` | owner TrustCache 条目 `constraintCategory`（`TrustCacheEntry2_t` byte 22）`0→7`；`/usr/libexec` 里 273 个可执行文件在苹果静态缓存中都有非零 category（stock lockdownd 是 1），0 等于未分配 | `ca71b5b`（v49）；`scripts/dagu/build-dagu-owner-trust.py` + `build-boot.sh` `GPU_TC_CATEGORY` |
| 6 | 主机 | `idevicepair`/`ideviceinfo` 不能用：Apple usbmuxd 的 `SavePairRecord`/`ReadPairRecord` **要求 `PairRecordPath`**，而 libusbmuxd 2.1.1 只发 `PairRecordID` + `PairRecordData` → `Could not get pair record path from message`（Save/Read 双双失败，与设备无关） | 改用 `pymobiledevice3` 11.71.0（自带 pairing-records 缓存，直接对 62078 配对并本地存储）；因设备 `WiFiAddress` 返回 NULL，需两处本地 `None` 过滤补丁（见 §6） | 主机侧，无仓内提交 |

补充事实（`已实测`，来自 `DaguUsbHostMarker.h` 头注释与 `ca71b5b` 提交说明）：

- lockdownd 的判定字节是 `DAT_10019b2e8` bit0；门控构建于 `0x100023594/0x1000235e8`，消费于 `0x100026a40-0x100026a48`（`IOServiceMatching("AppleUSBDeviceMux")`，scan mode 1）。
- v46 的 `usb.muxhost resync` 向门控实例投递 `0xe3ff8111`（断开）/ `0xe3ff8110`（连接）general-interest 消息，推进 lockdownd 的连接代际（`gConnGen`）；另一条路是 `usb.kill <pid>` 重启 lockdownd 清 bss。两者只用于排障，正常路径不需要。
- v47 实测：替换 `daemons/com.apple.mobile.lockdown.plist` 的 `ProgramArguments[0]` **无效**——launchd 开机就缓存作业定义，`usb.kill` 后新 pid 仍跑原二进制；验收以 `/usr/libexec/lockdownd` 的字节为准。该 plist 仍留在 addon 里（无害，将来 launchd 时机变化时可能生效）。

---

## 3. USB 侧 5 条 XNU 补丁（`patches/xnu/series`；现状：2 条在 `patches/xnu/usb-console/`，3 条已退役）

| 补丁 | 行数 | 改动面 | 作用 | 现状 |
|---|---|---|---|---|
| `dagu-lockdown-pairtrust-mount.patch` | 40 | `kern_exec.c` | 把 owner Data 的 `/private/var/ngpu/lockdown` union-mount 到 `/usr/libexec`（自门控：源目录存在才挂，缺失即 ENOENT 返回） | **已退役（2026-12-17）**：union-mount 收口进 `patches/xnu/dagu-syshook-mount.patch` + `package/core/SysHook/hooks/ipados-17.7.11-21H461/lockdown-pairtrust.toml`，旧补丁删除 |
| `dagu-lockdown-trace.patch` | 186 | `uipc_syscalls.c` | `bind/listen/accept` 入口各一行 `kprintf`，门控只打 AF_INET 62078 或 AF_UNIX 含 `lockdown` 的 socket | **已退役删除（2026-12-17）**：v32/v33 期排障探针，SysHook Phase 3 瘦身时裁剪 |
| `dagu-death-report.patch` | 48 | `kern_exit.c`、`kern_sig.c` | `psignal`/`exit_with_reason` 打印死因（`[dagu] sig/exit pid comm status sig`），限 launchd 子进程与 6 种致命信号 | **已退役删除（2026-12-17）**：同上，排障探针裁剪 |
| `dagu-procdiag-export.patch` | 454 | `proc_info.c` | `DAGU_PROCDIAG_VERSION=5`：`usb.procs/usb.fd/usb.thr/usb.mem` 的内核只读出口（`dagu_proc_*`） | 诊断基建，保留（M4 排障仍在用）；文件在 `patches/xnu/usb-console/dagu-procdiag-export.patch` |
| `dagu-filecat-export.patch` | 109 | `vfs_syscalls.c` | `usb.cat` 的内核只读文件口（`FREAD\|O_NOFOLLOW`，单次 ≤8192 B） | 诊断基建，保留；文件在 `patches/xnu/usb-console/dagu-filecat-export.patch` |

> `series` 里另有 `dagu-build-driverkit-headers`、`security-init`、`sparse-index`、`sheng-platform-power`、`zzz-boot-progress`、display/log/ufs/gpu/audio 等既有条目，非 M3 新增。

---

## 4. `usb.*` 诊断命令清单（`DaguUsbCdc.cpp:5455-5486` 的 help 文本）

| 组 | 命令 | 用途 |
|---|---|---|
| 身份/描述符 | `usb.desc` | 当前身份、配置/接口/端点描述符 |
| 供应商接口 | `usb.vendor [raw\|log\|ver <n>\|send <hex>]` | dep7 收发快照、手动版本帧、echo 通路 |
| mux | `usb.mux`（会话表 4 槽）、`usb.mux conn`（真实建连一次）、`usb.mux rxtest`、`usb.mux trace <on\|off>`、`usb.muxauto <on\|off>` | 协议层排障（`MUX: outhdr/inhdr`、计数器） |
| 配对门控 | `usb.hostmarker` | 打印 `published/matched/active/mux_function/class_instances/mux_marker_instances/interface_instances` 与每个匹配项属性 |
| 配对重试 | `usb.muxhost resync`、`usb.kill <pid> [sig] [confirm]` | 推进连接代际 / 重启 lockdownd（`usb.kill` 默认只预演，需 `confirm`） |
| 本机服务 | `usb.probe`、`usb.tcpstat`、`usb.accepttest` | 62078/AF_UNIX 三次尝试、内核 TCP 计数、accept 增量与 unix 回放判定 |
| 进程取证 | `usb.procs [filter]`、`usb.fd <pid>`、`usb.thr <pid> [raw]`、`usb.mem <pid> <addr> [len]`、`usb.mach <pid>` | pid/ppid/status、fd 与 socket 解码、线程 pc/lr/sp、进程内存、Mach 消息头 |
| 文件 | `usb.cat <path> [maxlen] [offset]` | 内核只读读文件（验收补丁件字节的关键命令） |
| 控制器 | `usb.smmu`、`usb.teardown confirm`、`usb.reinit confirm`、`usb.selftest [ms] confirm`、`usb.echo` | SMMU 现场、拆/重建、自检 |

> ⚠️ 文档漂移：`usb.hostmarker`、`usb.kill`、`usb.muxhost` 三个命令**未写进 help/features 列表**（只在分发里实现）。登记为待清理项（本次不改代码）。

---

## 5. v50 验收（2026-12-09，`已实测`；现行）

**镜像**：`gen/img/boot-v50-usb-tcpseq32-20261209.img`（`169,926,656 B`，SHA-256 `699b7f7c134cfa9d6ec75c8fcce59ac1999a851ce854dd88b470e13688aaecac`，与 `out/…/boot/boot.img` 一致；仓内无 `gen/`）。
**同包产物**：`kernel/kernel.macho`（`129,191,936 B`，`30990adb2b568f454b4b7c9b5dd69eb397d305b984c185c29806c0b67c6fdde3`）、`payload/payload.img`（`167,772,160 B`，`03d9428fa868139c7af4a37a23d10d03019d01fca4eebaf751403aa7ea9693c8`）、addon 与 v49 同 SHA（`2764e6cc…`，`9,683,200 B`）、owner trust bundle **`62,252 B`**（`f48e80040b34817ebf8e15fa5362cce06e7f5168d3f627f5d432c7458bf22de1`，同时含 Audio HAL 与 patched lockdownd 两条，见 §7.1）。

### 5.1 本版唯一的代码变量：TCP `seq`/`ack` 升 32 位

- **缺陷**：`DaguUsbMux.{h,cpp}` 与 `DaguUsbCdc.cpp` 把设备侧 TCP 状态机的 `seq`/`ack`/`ourIsn`/`ourSeq`/`hostIsn`/`hostSeq` 以及 `daguMuxQueueRefusal` 都用 `UINT16` 存。序号跨过 65,535 B 即回绕 ⇒ 单方向超过 64 KiB 的传输（256 KiB / 1 MiB `afc push`/`pull`、大 `crash` 目录）会卡死约 30 s 后被宿主放弃。
- **修复**：上述字段全部升为 RFC 793 的 `UINT32`；**mux v2 帧头里的 `txSeq`/`rxSeq` 仍是 16 位**（线上格式不变，只有 TCP 逻辑序号加宽）。现行为 32 位的位置：`DaguUsbMux.h:209`（段内 `seq`）、`:229`（`dagu_tcp_build`）、`:271`（连接态 `seq`）、`:288-291`（`ourIsn`/`ourSeq`/`hostIsn`/`hostSeq`）。
- **回归**：`usbmux_test.cpp` 新增 3 个用例——`test_seq32_device_to_host`（128 × 1024 B 跨 64 KiB）、`test_seq32_host_to_device`（host→device 跨入 `hostSeq=0x00010000`）、`test_seq32_wrap`（高位 ISN `0xFFFFFF80` 双向 2^32 回绕）；host 单测从 585 涨到 **2,230 checks**。

### 5.2 主机侧 / build 门禁

| 检查 | 命令 | 实测结果 |
|---|---|---|
| Host 单测 | `bash package/drivers/Usb/tests/run-host-tests.sh` | **`PASS: 2230 checks`**（ASan/UBSan，`-Werror`；含 20 B 版本帧 / 36 B SYN 两份真实抓包 + 32 位序号回绕） |
| 补丁件/addon | `python3 scripts/dagu/userland/dagu-lockdown-pairtrust.py --check` | `lockdownd CDHash 09ef339b9318174cebe36acfb7afe8ab03e761cc (1823680 bytes, page size 4096)`；addon carries `lockdown/lockdownd` + launchd plist |
| TC 类别 + 双 CDHash | 同上加 `--bundle ../UniXNU/build/adreno-metal-plugin/owner-trust.bundle` | `module 0 entry 09ef339b…61cc (hashType 2, flags 0, constraintCategory 7)`；bundle 内同时含 Audio HAL `0f0d74cf…f767c3` |

### 5.3 真机判据（v50 全量重跑）

| 能力 | 实测证据 |
|---|---|
| 补丁件生效 | `usb.cat /usr/libexec/lockdownd 16 90744` → hex `00 00 80 d2 c0 03 5f d6`（= `mov x0,#0; ret`）；`lockdownd` `pid=72` 全程稳定 |
| 设备识别 | `usbmux list` 列出设备；`lockdown info` **1.44 s** → `Activated` / `21H461` / `J120AP` |
| 文件通道 256 KiB | `afc push` **4.12 s** / `pull` **1.35 s** / `rm` **0.90 s**，回读 **SHA-256 与源逐字节一致** |
| 文件通道 1 MiB | `afc push` **13.28 s** / `pull` **2.24 s** / `rm` **1.03 s**，回读 **SHA-256 与源逐字节一致** |
| 崩溃报告 | `crash ls` ×2：**8.34 s / 8.04 s**，两次均干净返回 **407 条真实崩溃目录项** |
| 实时 syslog | `syslog live` 4 s → **1,317 行**设备 userspace 日志（无 RTC，时间戳为 1970，属预期） |
| 进程取证 | `processes ps` **1.08 s**（`13,889 B` 输出） |
| 音频在环 | `audio.ping` **11 ms**（`alive=1`）——usbmux 上线不影响 M2 音频 |
| 终检计数 | `usb.mux`：`tx_frames=4014 rx_frames=4032 bad=0 tx_dropped=0 orphan_data=0 table_full=0 timeouts=0 idle_outs=0`；`usb.tcpstat` `rcvbadsum=0`（无坏校验和、无超时、无丢帧） |

> 结论：v50 是 M3 的**最终验收版本**——六层因果链全部闭环，且此前只在「小传输」下成立的结论，现在在 256 KiB / 1 MiB 双向、407 项目录、1,317 行 syslog 的负载下仍逐字节一致、零坏帧。

### 5.4 v49 首通对照（历史，保留因果链）

**镜像**：`gen/img/boot-v49-usb-cc7-20261209.img`（`169,926,656 B`，SHA-256 `44499b955d8f80e7dbfe6981891f2c7958f845bdb313f1dad06312ed6ed02e0f`）。v49 相对 v48 是**单变量实验**：`kernel.macho` 与 addon 逐字节未变，整包只差 TC 条目 `constraintCategory` 的 1 个字节。

- v49 首通判据：`usb.cat` 读到 `mov x0,#0; ret`（补丁件生效）、`lockdownd` 不再被 AMFI 拦（`pid=72` 稳定）、`usbmux list` / `lockdown info`（`Activated`/`21H461`/`J120AP`）、`syslog live`、`afc ls /`、`crash ls` 通道全部可用。
- v49 的 host 单测是 **585 checks**（v50 为 2,230，多出的是 32 位序号用例）；`usb.hostmarker` 门控证据来自 v45、`usb.cat` 字节证据最早来自 v48——两者机制在 v49/v50 均未改动，结论继续成立（v50 已重跑 `usb.cat`）。
- v49 遗留到 v50 的两个硬缺陷：① 单方向 >64 KiB 传输因 16 位序号回绕卡死约 30 s；② 构建只传了 patched `lockdownd` 的 CDHash，漏了 Audio HAL（§7.1）。

> 身份小瑕疵（不阻塞）：usbmux 列出的 `DeviceClass=iPod`、`ProductType=iPod5,1` 是当前 ADT/配对记录下的表面值；`HardwareModel` 已是 `J120AP`。是否需要把 `ProductType` 也伪装成 iPad，留待评估。

---

## 6. 遗留项（均不阻塞 L1）

1. **设备 `WiFiAddress` 返回 NULL**：`libMobileGestalt sysconfig.c:571: Failed to find key WMac` → `MGCopyAnswer(kMGQWifiAddress) returned NULL` → `set_response_error: MissingValue`。`pymobiledevice3` 把这个 `None` 塞进 plist 会崩，才有下面两处 venv 补丁。**根治方向**：让 lockdownd/MobileGestalt 返回一个合成 MAC（ADT 或补丁），之后两处补丁可删。
2. **`pmd3-venv` 两处本地补丁（不在任何 git 仓内）**：重建 venv 必须重打，精确位置与改法见 §7.3。
3. **主机 `idevice*`（libimobiledevice）不可用**：Apple usbmuxd 要求 `PairRecordPath`，libusbmuxd 2.1.1 不发 ⇒ 与设备无关；统一用 `pymobiledevice3`。
4. **信任弹窗仍未真正打通**：现在靠二进制 patch 让 lockdownd 直接返回「同意」；「SpringBoard 凭据正规化」可留到后续（`CFUserNotification` 需要 entitlement + audit token）。
5. ~~**可评估裁剪**~~ **已完成（2026-12-17）**：`dagu-lockdown-trace.patch`（186 行）、`dagu-death-report.patch`（48 行）是 v32/v33 期排障探针，SysHook Phase 3 瘦身时已随 `dagu-lockdown-pairtrust-mount.patch`、`dagu-data-mount-wait.patch` 一并删除；`lockdtrace` / `[dagu] sig` 行不再存在，排障改用 `usb.procs/usb.fd/usb.thr/usb.mem` 与 `usb.cat`。
6. **`board.toml:114-117` 注释过时**：仍写「default legacy / apple would switch」，但同段 `:119` 已钉 `dagu-usb-id=apple`。本次按要求**不改** `board.toml`，登记待清理。
7. **`usb.help` 漏三条命令**（`usb.hostmarker`、`usb.kill`、`usb.muxhost`），见 §4 注。
8. **`gen/` 不在仓内**：v50 / v49 镜像只在工作区，复现需按 §7.1 重建；产物哈希以本文与 `assets.md` 为准。
9. **`patches/xnu/series` 注释里的行数与 `wc -l` 总数不一致**（历史口径；2026-12-17 后 USB 只余 `patches/xnu/usb-console/` 两条，本条的 5 条统计仅作追溯）（此前把 `+++ b/…`/`--- a/…` 头行算进了变更数）：`dagu-lockdown-trace` 注释 117 / 文件 186 / 变更 **117**；`dagu-procdiag-export` 393/454/**392**；`dagu-filecat-export` 77/109/**76**；`dagu-lockdown-pairtrust-mount` 30/40/**24**；`dagu-death-report` 48/48/**26**。引用时以文件为准，待统一口径。

---

## 7. 复现

### 7.1 构建 v50 同构镜像

```sh
cd <UniXNU-dagu>
# 1) 生成补丁 lockdownd + launchd plist + addon（需要 044-76040-038.dmg）
python3 scripts/dagu/userland/dagu-lockdown-pairtrust.py --dmg .cache/firmware/target-volumes/044-76040-038.dmg
#    打印 GPU_ADDON=…、GPU_EXTRA_CDHASH=…、GPU_TC_CATEGORY=…

# 2) 打包：TC 必须同时收 Audio HAL 与 patched lockdownd 两个 CDHash（v49 只传了后者）
MAKEFLAGS='BUILD_DSYM=0' \
GPU_ADDON=build/dagu-plugin/dagu-gpu-audio-lockdown-addon.bin \
GPU_EXTRA_CDHASH="0f0d74cf204ab23707bb289681111ef372f767c3 09ef339b9318174cebe36acfb7afe8ab03e761cc" \
GPU_TC_CATEGORY=09ef339b9318174cebe36acfb7afe8ab03e761cc:7 \
  _work/tools/build/build-all.sh kernel-boot

# 3) 门禁 + 归档
python3 scripts/dagu/userland/dagu-lockdown-pairtrust.py --check \
  --bundle ../UniXNU/build/adreno-metal-plugin/owner-trust.bundle
shasum -a 256 out/*/dagu/boot/boot.img   # 期望 699b7f7c…
```

> `build-boot.sh` 把 `GPU_EXTRA_CDHASH` 与 `GPU_TC_CATEGORY` 都按**空格**分词后逐项传 `--extra-cdhash` / `--entry-constraint-category`（`:96-106`），所以多个 CDHash 必须整体加引号。
> **v49 的教训**：v49 构建只传了 patched `lockdownd` 的 `09ef339b…`，**漏传 Audio HAL 的 `0f0d74cf…`**；v50 已补齐双哈希（owner trust bundle `62,228 B` → `62,252 B`，恰多一条 24 B TC 条目）。

### 7.2 主机验证

```sh
P=/Users/lihaisong/Desktop/work/unixnu/tools/pmd3-venv/bin/pymobiledevice3
$P usbmux list
$P lockdown info
$P syslog live            # Ctrl-C 结束
$P afc ls /
$P crash ls
```

### 7.3 `pmd3-venv` 重建与两处补丁（**必须重打**）

- venv：`/Users/lihaisong/Desktop/work/unixnu/tools/pmd3-venv`（Python **3.12.10**，`pymobiledevice3` **11.71.0**，仓外、无版本控制）。
- 安装：`python3 -m venv pmd3-venv && pmd3-venv/bin/pip install -i https://pypi.tuna.tsinghua.edu.cn/simple pymobiledevice3`。

**补丁 A — `lib/python3.12/site-packages/pymobiledevice3/service_connection.py`，`build_plist()` 内（当前在 `:66-78`）**

- 原码（`:65` 附近）：`payload = plistlib.dumps(cast(Any, d), fmt=fmt)`
- 改法：在它前面插入递归过滤 `None` 的 `_strip_none()`，再 `d = _strip_none(d)`；被丢弃的键打到 stderr（`[dsh-patch] dropping None value: <path>`）。当前实现见该文件 `:66-78`。
- 作用：`Pair` 请求里 `WiFiMACAddress=None` 时不再 `plistlib` 抛异常。

**补丁 B — 同目录 `lockdown.py`，`save_pair_record()` 内（当前在 `:1172-1188`）**

- 原码（`:1184` 附近）：`pair_record_file.write_bytes(plistlib.dumps(self.pair_record))`
- 改法：两行替换为
  ```python
  _clean = {k: v for k, v in self.pair_record.items() if v is not None}
  pair_record_file.write_bytes(plistlib.dumps(_clean))
  ```
- 作用：把设备返回的 `None` 字段（`WiFiAddress`）从落盘配对记录里剔除。
- 注意：`:1309-1320` 的派生类 `save_pair_record()` 仍会把原始 `pair_record` 发给 usbmuxd 的 `SavePairRecord`（`:1317` 末过滤）；macOS 上该路径因 `PairRecordPath` 缺失/含 `None` 必然失败并让 `lockdown pair` 命令以 traceback 结束——但本地记录已在 `super().save_pair_record()` 里写完（实测 22:31 落盘 9,253 B），随后 `lockdown info`/`syslog live`/`afc`/`crash` 均正常，故不影响使用。

**根治后**（设备端给出合成 `WiFiAddress`）两处补丁均可删除，venv 直接 `pip install --force-reinstall pymobiledevice3` 恢复原状。

---

## 8. 证据索引

- 设备仓 `ca71b5b`：**单笔提交 / 19 个文件 / +10042 −496**，合并原 v19–v49 的 21 笔（已 squash，旧哈希不再可达）与 v50 的 TCP 32-bit seq 修复（`git show --shortstat ca71b5b`；基线 `81cd218`）。
- 阶段标记（同一提交内的能力里程碑，保留以便追溯分层因果链）：v38 iFPGA → v43 帧格式 → v44/v45 IOKit 门控 → v46 复位 → v47/v48 trust patch + union-mount → v49 TC `cc=7` → v50 32 位 TCP 序号。
- `_work` 侧：`f31e0cf`（`build-boot.sh` 透传 `GPU_TC_CATEGORY`）；本文档即 M3 收口回写。
- 真机证据：`v50` 验收（§5.3 全量重跑）+ `v49` 首通（§5.4）。镜像 SHA-256、host 单测（2,230 checks）、`scripts/dagu/userland/dagu-lockdown-pairtrust.py --check` 与 bundle（`constraintCategory=7`、双 CDHash）均于 2026-12-09 23:4x 由本文作者重跑核实。
