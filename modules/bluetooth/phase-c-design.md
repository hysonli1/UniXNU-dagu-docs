# 蓝牙 Phase C 设计：内核常驻 SE6 传输 · 用户态蓝牙栈接入 · 真机配对

> 前置：Phase A（`bt.probe` → `outcome=ok stage=9`）与 Phase B（`outcome=ok stage=17`、3.2 Mbit/s、777 片 TLV + 24 片 NVM、BLE 实扫见真设备）
> 已在真机满分，见 [`status.md`](status.md):1-13、`:164-179`。Phase C 不再验证「控制器活得怎么样」，只做一件事：
> **把已经证明可用的 HCI 通道交给 iPadOS 自己的蓝牙栈**。证据级别沿用 `work-rules.md` §2 四档。
>
> 参考实现：`refs/other/SM8150_UniXNU-j716f-Denis0x00`（下文简写 `ref/`，SM8250-AC + 同款 QCA6390）。

---

## 1. iPadOS 17.7.11 (21H461) 蓝牙接入拓扑

### 1.1 分层与调用方向（自上而下）

```
系统设置/Settings ─┐
BluetoothUIService ─┴→ bluetoothd ──XPC──→ BlueTool（启动/固件/电源协商）
                          │                     │ sysctl kern.qbt_power_on
                          │                     ▼
                          └──── open /dev/… ──→ kern_control "com.apple.uart.sk.bluetooth"
                                                      │ Skywalk nexus（kernel pipe provider）
                                                      ▼
                                              内核 SE6 UART 传输（GENI/QUPv3 SE6）
                                                      │
                                                      ▼
                                               QCA6390（HCI over UART，3.2 Mbit/s）
```

关键事实：**HCI、配对、密钥、profile 全在 stock `bluetoothd` 里**，BlueTool 只是 XPC 引导适配器
（`ref/package/wireless/bt/BlueTool.c`:1-4）；`QcaBTType0.dylib` 只做 Type-0 能力发布（非 PAC 路径）
（`ref/package/wireless/bt/Type0.c`:1-4、`:86`、`:195`）。**所以 Phase C 唯一必须新写的内核件是传输层**，用户态一律复用 Apple 二进制。

### 1.2 四类新增件清单

| # | 层 | 新增件 | 落点 | 依据 |
|---|---|---|---|---|
| 1 | 内核 kext | `DaguBtSkTransport.c`（Skywalk kernel-pipe provider + `kern_ctl`）| `package/drivers/Bluetooth/transport/` → 新 archive `libDaguBtSk.a` | `ref/.../J716fBtTransport.c`:324-345、`:356`、`:618` |
| 2 | 内核 kext | `DaguBtSe6.c`（SE6 传输后端：RCG/波特率/中断/FIFO/TLV+NVM）| 同上（复用现有 `DaguBtProbe.cpp` 的寄存器层）| `package/drivers/Bluetooth/DaguBtProbe.cpp`:108、`:121`、`:578`、`:684` |
| 3 | 用户态 | `BlueTool` + `QcaBTType0.dylib` 落入 owner Data 并 union-mount 到 `/usr/libexec/bluetooth/`、`/System/Library/…` | 由 boot addon（`/private/var/bt`）+ `patches/xnu/dagu-bt-addon-mount.patch` 挂载 | `ref/package/wireless/bt/BlueTool.c`:79 |
| 4 | TrustCache / ADT | owner trust module 追加 3 条 CDHash（BlueTool、QcaBTType0、可选 patched bluetoothd）；boot-args `bt-addon=1`；ADT 补蓝牙节点 | `scripts/dagu/build-dagu-owner-trust.py`（现成 `--entry-constraint-category`）、`board.toml` | `scripts/dagu/build-dagu-owner-trust.py`:46-48、`:96-97`；`ref/board.toml`:145 |

`constraintCategory`：现网 GPU/MSL 补丁条目用 **7**（`scripts/dagu/userland/dagu-lockdown-pairtrust.py`:45-47、`:531`），默认条目为 0；
AMFI 按 category 选启动约束模板，**0 = 未分配**。Phase C 的 BlueTool/QcaBTType0 先沿用 7，
若 BlueTool 在 launch 阶段被拒（日志 `AMFI: launch constraint`），再逐 CDHash 单独调 category 实测，不改共享默认值。

### 1.3 kern_control / Skywalk 契约（必须逐字对齐，否则 bluetoothd 连不上）

| 项 | 值 | 出处 |
|---|---|---|
| ctl 名 | `com.apple.uart.sk.bluetooth` | `J716fBtTransport.c`:618（`:344` 同一字符串注册 provider）|
| nexus 类型 | `NEXUS_TYPE_KERNEL_PIPE` + `NEXUS_PORT_KERNEL_PIPE_CLIENT` | `:325`、`:369` |
| provider 实例名 | `com.apple.kpipe.uart.bluetooth` | `:356` |
| 默认速率 | 3,200,000（termios `ispeed=ospeed`）| `:25`、`:76` |
| 状态查询 | `kern.qbt_boot` / `kern.qbt_firmware` / `kern.qbt_power_on` | `:555`、`:557`、`:590` |
| 目标侧新增 | `kern.bt_hci`（**dagu 命名**：`bt.hci` 控制台命令读它，见 C-1 验收）| 本设计新增 |

> 说明：`bt.hci` 是**我们自己**的状态入口（Phase A/B 已有 `bt.status`/`bt.probe` 家族，`package/drivers/Bluetooth/DaguBtProbe.cpp`:207、`:121`），
> 不冒充 Apple sysctl；`kern.qbt_*` 三个则必须保留原名——BlueTool 会 `sysctlbyname("kern.qbt_power_on")`（`BlueTool.c`:25）。
### 1.4 数据面契约（照抄即可，不要"优化"）

| 项 | 值 | 出处 |
|---|---|---|
| kern_ctl FIFO | 8 KiB（`BT_SK_FIFO`），上电/断开清零 | `J716fBtTransport.c`:23、`:79-96` |
| Skywalk 槽位 | 由 bluetoothd 传入的 `spec[3]`：`SLOT_BUF_SIZE / TX_SLOTS / RX_SLOTS`，**不写死** | `:314-329` |
| 发送路径 | `sync_tx` 从 FIFO 取 → 后端 `tx_take` → 返回剩余字节数 | `:219-259` |
| 接收路径 | 后端 ISR 收字节 → `qbt_transport_receive` → FIFO → `bt_sk_notify` 唤醒用户态 ring | `:98-137` |
| 唤醒 | 后端 `wake()` 只做 `bt_kick`，**禁止在 ISR 里直接回调用户态** | `:27-29`、`:11-13`（`J716fBtTransport.h`）|

两条铁律：① 环上永远不做内存分配（pbufpool 由 nexus 提供，`:265`）；② 所有跨线程状态由 `bt_sk_lock` 保护（`:39-40`），
中断上下文只置位 + `kern_channel_notify`。
---

## 2. dagu 专属适配点（与 j716f 的差异收敛到 4 处）

**相同（可直接复用，零重写）**：SE6 `0x998000`、SPI **607**、GPIO **16=CTS/17=RTS/18=TX/19=RX**（func 1）、
QUPv3 wrap0、RCG `0x17730`、`HCI_Reset` 时序、TLV 分片 243 B/片。

| # | 差异点 | j716f | dagu | 现状 | 处理 |
|---|---|---|---|---|---|
| D1 | 供电 | 同款 7 轨 | **5 轨 RPMh**（`smpa4/smpa6/smpa5/smpc8/ldoa16`），经 AOP 命令库 + RSC drv-2 Active TCS 1 | **已通**（`status.md`:60、`:96`；`phase-b-design.md`:52）| 不改，Phase C 直接沿用 |
| D2 | 固件 | 外部 `/vendor/firmware_mnt` | `htbtfw20.tlv`(188,628 B) / `htnv20.bin`(5,733 B) **已嵌入内核镜像** | **已嵌入**（`status.md`:175-179）| 传输层不再读盘，直接引用生成数组 |
| D3 | BD_ADDR | NVM tag 2 或 `0xFC14` 二选一 | **NVM 只改内存副本**（`patched=2/50`，tag 2 保留），地址从 tag 2 读出 | **已通**（`status.md`:164-166）| 持久化 = 写回 owner Data 的 `bt-nvm.bin`（构建期合成，不打真机 NVM）|
| D4 | 中断 | 轮询 + UART 就绪位 | **SE6 SPI 607 真中断**（`armcpu_spi_attach`，参考 WiFi 用 MSI SPI 141）| **未接**（Phase A/B 是轮询）| C-1 唯一必须新写的硬件动作 |

D4 是本阶段唯一的「未知硬件」：中断号 607（IntID 639）注册后必须在 TLV 下载 / `HCI_Reset` / 3 s 扫描三段各跑一次，
和轮询路径对拍字节数与耗时，**不允许只跑通一段就宣称中断可用**。

---

### 2.5 复用矩阵（决定"写多少"）

| 参考文件 | 处置 | 理由 |
|---|---|---|
| `ref/package/wireless/J716fBtTransport.c`（~660 行）| **照抄改名**，只换 ops 后端 | 纯 Apple API/nexus 样板，与 SoC 无关 |
| `ref/package/wireless/J716fBtTransport.h` | 照抄 | ops 契约即 C-1 的模块边界 |
| `ref/package/wireless/bt/BlueTool.c`（89 行）| **直接二进制使用**，源码只做行为参考 | 用户态适配器，不重编 |
| `ref/package/wireless/bt/Type0.c`（217 行）| 源码保留为证据；dagu 用 IPSW 原 dylib | Type-0 表随 iOS 版本变，重编风险高于收益 |
| `package/drivers/Bluetooth/DaguBtProbe.cpp` | **改**：抽出寄存器层为 `bt_regs_*`，探针与传输层共用 | 避免第二份 RCG/GPIO/TCS 代码 |
| `ref/scripts/patch-j716f-bluetoothd.py` | **待核**（未读全文）| 仅当 C-3 确需 patch `bluetoothd` 时才评估 |

---

## 3. 单变量分步路线（每步只改一个变量，失败可回退）

### C-1 内核常驻 SE6 HCI 传输

**目标**：把 Phase B 的「一次性 `bt.phaseb`」变成「开机即待命」的传输层，`bt.hci` 可查状态；
`bluetoothd` 尚未介入，**不点亮 GUI**。

新增（全部在 dagu 侧，`UniXNU/` 零改动）：

| 文件 | 内容 |
|---|---|
| `package/drivers/Bluetooth/transport/DaguBtSkTransport.c/.h` | Skywalk provider + `kern_ctl`（照 `J716fBtTransport.c` 的 8 个 nexus 回调：`pre_connect/connected/pre_disconnect/disconnected/ring_init/ring_fini/sync_tx/sync_rx`，`:165-310`）|
| `package/drivers/Bluetooth/transport/DaguBtSe6.c` | 后端 ops：`wake/power/receive/tx_pending/tx_take`（`J716fBtTransport.h`:11-21 的接口即契约），内部调 `DaguBtProbe.cpp` 已有寄存器层 |
| `package/drivers/Bluetooth/transport/DaguBtHciState.h` | `bt.hci` 状态块：`state/baud/tx_frames/rx_frames/irq_count/poll_fallback` |
| `scripts/dagu/dagu-bt-sk.py` | 编 `build/dagu-bt-sk/libDaguBtSk.a`（一个 TU 两个入口，照 `dagu/bluetooth.py` 模式）|
| `board.toml` + `configs/dagu_defconfig` | 登记脚本；`-force_load` 追加 archive（现网 11 个 archive 的同一行，`dagu_defconfig`:73）|

`board.toml:67-74` 现有「一个 TU、两个 plain-C 入口 + 弱导入」的写法就是本仓内核模块的标准形状，新 archive 照抄即可。

**验收（缺一不可）**：
1. `bt.hci` 报 `state=ready baud=3200000 irq=607`，`irq_count>0`；
2. 三段对拍：TLV 777 片、NVM 24 片、`HCI_Reset` 各跑一次，`irq_count` 增长且 `poll_fallback=0`；
3. 断电重启 3 次，`tx_frames==rx_frames+已知无应答数`，无 FIFO 溢出；
4. `ioreg -l | grep uart.sk.bluetooth` 能看到 provider 与实例（用户态尚未连，`connected=0` 属正常）。

**回退**：`board.toml` 的 `bt-sk` 开关置 0，archive 不 force_load → 回退到 Phase B 的按需 `bt.phaseb`，其余不变。

### C-2 BlueTool / QcaBTType0.dylib union-mount + TrustCache + ADT

**目标**：系统设置 → 蓝牙开关可打开、能列出周边设备（**不配对**）。

1. **二进制入 owner Data**：`/private/var/bt/{BlueTool, QcaBTType0.dylib, bluetoothd(可选)}`，随 boot addon 打包（不进 git，`proprietary-files.txt` 记来源与 sha256）。
2. **union-mount**：新增 `patches/xnu/dagu-bt-addon-mount.patch`，形状照 `patches/xnu/dagu-audio-addon-mount.patch`:19-33——
   `native_gpu_addon_mount(...)` 一个挂载点 + 一个「必须保留可见」的 stock 路径（音频那边靠它保住 `BTAudioHALPlugin.driver`，`:21`），
   挂载点 = `/usr/libexec/bluetooth`，保留项 = stock `bluetoothd`；boot-arg `bt-addon=1` 与 `audio-addon=1`、`gpu-addon=1` 并列。
3. **TrustCache**：`scripts/dagu/build-dagu-owner-trust.py` 追加 3 条 CDHash（`:96-97` 的 entry 打包格式：`hashType=2, flags=0, category, 0`），类别见 §1.2。
4. **ADT**：`board.toml` 补蓝牙节点（uart 实例、`bt-en` GPIO 21、`sw-ctrl` GPIO 124、`interrupts=<607>`），
   与 j716f 的 `j716f-bt=1` boot-arg 开关同构（`ref/board.toml`:145）；dagu 用 `dagu-bt=1`，**默认 0**，C-2 验收时打开。

**验收**：`launchctl print system/com.apple.bluetoothd` 为 running；`system_profiler SPBluetoothDataType` 返回控制器名 + MAC（MAC 必须等于 NVM tag 2 读出的值）；设置里开关可切、列表出现 ≥1 台周边设备；`log show --predicate 'process=="bluetoothd"'` 无 `AMFI`/`sandbox` 拒绝。

**回退**：boot-arg 去掉 `bt-addon=1` 即回 C-1（内核传输仍在，只是没有用户态客户端）。

### C-3 真机配对与外设/音频

**目标**：配对 + 连接 + HFP/A2DP 出声。

- 配对走 stock `bluetoothd`；若 `QcaBTType0` 的 Type-0 能力发布与 dagu 的 `lmp_subver` 不匹配（Phase B 已跃升到 BT 5.2，`phase-b-design.md`:27），
  先只装 BlueTool、把 `QcaBTType0` 关掉做 A/B，确认失败归属。
- 音频链路依赖 `BTAudioHALPlugin.driver` **仍在 HAL 目录可见**——`patches/xnu/dagu-audio-addon-mount.patch`:21 的保留项就是为这一步留的，**C-3 前不要动 HAL 挂载**。
- **验收**：`bt.status` 的 link 状态与设置界面一致；A2DP 播放 10 min 无断流；`log` 中无 `HCI timeout`。

---

## 4. 风险与边界

| # | 风险 | 触发条件 | 处置 |
|---|---|---|---|
| R1 | **AMFI launch constraint** | BlueTool/QcaBTType0 CDHash 不在 trust module，或 category 选错 | 先确认 archive/bootimg 里真的是新 bundle（sha256 比对）；再逐 CDHash 调 `constraintCategory`（`:46-48`），**不改默认 0** |
| R2 | **sandbox / entitlements** | 二进制放错域（owner Data vs cryptex）| 只走 owner Data + union-mount；不用 `codesign --force` 重签 Apple 二进制 |
| R3 | **XNU 零修改铁律** | 想「顺手」改 `bsd/kern/*` | 一律走 `patches/xnu/*.patch` + `series` 登记；`git -C ../UniXNU status` 必须为空。板级补丁只做挂载/状态导出，**不改 HCI 语义** |
| R4 | 中断共享 | SPI 607 被 GENI 轮询路径同时消费 | C-1 里 `poll_fallback` 计数必须为 0 才允许进 C-2；否则退回轮询 |
| R5 | 固件重复下载 | bluetoothd 与我们的传输层各自拉 TLV | 传输层只做「上电 + 就绪」，**下载权归 BlueTool**；`kern.qbt_boot` 报已下载时 BlueTool 跳过 |
| R6 | 私有 API 面 | `xpc_connection_create_mach_service` 在公开 SDK 隐藏（`BlueTool.c`:12-13）| 用 `__asm__` 别名方式，不引入私有头 |

**明确不做**：不写 HCI 之上的任何 profile 代码；不替换 `bluetoothd` 主体（除 C-3 的 A/B 实验）；不动 WiFi 的 PCIe/RPMh 路径。

---

## 5. 开工顺序与门禁

1. C-1 代码（`DaguBtSkTransport.c` + `DaguBtSe6.c`）→ host 单测（`package/drivers/Bluetooth/tests/`，现 774→目标 ≥850 checks）；
2. `board.toml`/`defconfig` 登记 → 只重建 payload+bootimg（改 ADT/内核参数必须重跑 `unixnu defconfig`）；
3. 真机 C-1 四项验收全绿 → 才允许写 `patches/xnu/dagu-bt-addon-mount.patch`；
4. C-2 需要**新二进制**（BlueTool/QcaBTType0 从 IPSW 取，`proprietary-files.txt` 记 sha256）——取不到则 C-2 停在这一步，不硬编码路径猜。

### 5.1 C-1 中断接线的 6 个动作（顺序不可换）

1. `armcpu_spi_attach(607, false, dagu_bt_isr, ctx, …)`——边沿触发，返回非 0 即判 `irq-unavailable`，**不静默退化**；
2. ISR 内只读 GENI `SE_GENI_M_IRQ_STATUS` / `S_IRQ_STATUS`，写 `IRQ_CLEAR`；
3. 收字节进 `DaguBtSe6` 的 RX 环（容量 ≥ 4 KiB，Phase B 已证 3.2 Mbit/s 下不溢出）；
4. `dagu_bt_kick()` → `qbt_transport_receive()` → `bt_sk_notify()`；
5. TX 侧：`sync_tx` 取走字节后写 `SE_GENI_M_CMD0`，**不轮询完成位**，完成走 `M_IRQ`；
6. `bt.hci` 同时打印 `irq_count` 与 `poll_fallback`，二者必须一增一零。

> 与 WiFi 的差别：WiFi 走 MSI（SPI 141）挂在 PCIe，蓝牙是**独立 SPI 607**，无 MSI 掩码/EOI 协商，别照搬 WiFi 的中断清除序列。

### 5.2 阶段门禁（任一不过即停）

| 门 | 判据 | 不过怎么办 |
|---|---|---|
| G1 | C-1 四项验收全绿 | 回退 `bt-sk=0`，不改 C-2 |
| G2 | `bluetoothd` 起来且无 AMFI/sandbox 拒绝 | 只调 trust category，不动挂载 |
| G3 | 设置里列出 ≥1 设备 | 关 `QcaBTType0` 做 A/B |
| G4 | 配对成功且 link 稳定 10 min | 记录 `HCI timeout` 日志再定 C-3 |
