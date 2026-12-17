# Wi-Fi Phase C 设计：MHI 冷启动 → QMI 固件装载 → WLAN 活跃扫描

> 状态：设计（未上机）。Phase A（12 ms L0，`17cb:1101`）与 Phase B（私有 stage-1 bank `0x1c01`、
> `s2cr=0x348`、`smr=0x80001c01`、`gfsr=0`、PARF 回写 `0x01000100`、BAR0 1 MiB @ `0x61000004`、
> `reglen=0x100`/`bhioff=0x100`/`bhieoff=0x224`/`ee=0`）已在真机 `v67` 打通。
> 本文覆盖固件冷启动（C-1）、QMI 握手与三份固件装载（C-2）、CE/HTC/WMI 活跃扫描（C-3），
> 以及 Phase D 的系统侧接口边界。写入范围：本文 + 后续 `package/drivers/Wifi/`（代码）；**不改**
> `board.toml` / `configs/dagu_defconfig` / `UniXNU/`。

---

## 0. 一句话

Phase B 让 endpoint **能**发 DMA；Phase C 让它**开始**发 DMA 并跑起一整条固件栈。
所以 Phase C 的骨架不是"下载固件"，而是**三次交接**，每次交接前后各有一道必须能读回的证据：

```
C-1  [PBL] --BHI SBL 512 KiB--> [SBL] --BHIe 9×512 KiB--> [AMSS/MISSION]      ← 寄存器级，无协议栈
C-2  MHI Ch20/21 + QRTR + QMI WLFW: IND_REGISTER → HOST_CAP → REQUEST/RESPOND_MEM
     → CAP → BDF(regdb) → BDF(bd_l81a.elf) → M3_INFO(m3.bin) → [MISSION]        ← 报文级，无 WMI
C-3  CE ring + HTC + WMI READY → scan → 真实 SSID/RSSI                          ← 协议栈级
```

**三条红线（比 Phase B 更容易踩）**：

1. `BUS_MASTER` 只能在 **本轮** SMR/S2CR 读回通过之后置位；"上一轮配过"不算数（每次启动 SMMU 都是新的）。
2. BHIe 的 9 段**必须在同一张恒等表里**，且 `amss20.bin` 的字节不许在主机侧重组/解析——SBL 自己解 ELF
   （`amss20.bin` 是 `ELF 32-bit ARM EXEC`，`e_phnum=0x12`、`e_entry=0x016bfe00`）。主机只做 memcpy + clean。
3. QMI 的 `REQUEST_MEM_IND` 要多少给多少、**地址必须 <4 GiB**；少给 1 KiB 固件就停在 `FW_MEM_READY` 之前，
   而现象只是"没事件"，极难归因。

---

## 1. 事实基线与置信度

| # | 事实 | 值 | 出处 | 置信 |
|---|---|---|---|---|
| F1 | 同 SoC + 同芯片（QCA6390 v2.0，`17cb:1101`）在 j716f 上跑通 C-1/C-2 全链 | `wcn.wifi.fw` rc=0，`bhi=0x80005eed`、`bhie=0x80005eee`、`ev=5`、`ee=0x2`、`st=0x2`、452 ms | `porting.toml:552`；`J716fWcnProbe.cpp:1829-2048` | ✅ 硬件实证 |
| F2 | 同链 C-2：WFW 服务 `7:1`、REQUEST_MEM `6016 KiB + 864 KiB`、bdwlan 10 chunk、m3 266,684 B 全 err=0、`FW_INIT_DONE` 105 ms | — | `porting.toml:554`；`J716fWcnProbe.cpp:2735-3035` | ✅ 硬件实证 |
| F3 | MHI 冷启动状态机（PBL→SBL→M0→BHIe→MISSION）在纯 C 里实现过一遍，可与 MMIO 解耦 | `J716fMhiBoot.c:12-182` | 同上 | ✅ |
| F4 | BHI SBL 取的是 `amss20.bin` **前 512 KiB**（`sbl_size` 只是上限，超过镜像长度则取镜像长度） | `J716fWcnProbe.cpp:1953-1955`（`seg[0].pa, kWifiSegSize`）；`mhi_boot.c:597-601`（`size = sbl_size; if (size > firmware->size) size = firmware->size`） | `kWifiSegSize=512*1024`（`J716fWcnProbe.cpp:1558`） | ✅ |
| F5 | BHIe 向量表 = 每段 `{u64 dma_addr, u64 size}`，连续放在一块 DMA 里，`BHIE_TXVECADDR/SIZE` 指向它 | `mhi_boot.c:452-508`（`segments = ceil(size/seg_len)+1`，最后一项是表自身）、`:518-545`、`:301-353` | — | ✅ |
| F6 | 本板原厂内核把 **`bd_l81a.elf` 当 BDF（type=1/ELF）**、**`regdb.bin` 当 BDF（type=4/REGDB）** 下载，走同一条 `WLFW_BDF_DOWNLOAD_REQ` | `cnss2/qmi.c:624`（`HARDWARE_PLATFORM_DAGU → ELF_BDF_FILE_NAME_L81A`）、`:52`；`cnss2/main.h:286-289`（`CNSS_BDF_BIN, ELF, … REGDB=4, DUMMY=255`）；`cnss2/main.c:391-410`（先 REGDB 后 bdf_type） | — | ✅ **本机型专属实证** |
| F7 | BDF 分块 = `QMI_WLFW_MAX_DATA_SIZE_V01 = 6144`，`seg_id++`，最后一块置 `end` | `wlan_firmware_service_v01.h:110`；`cnss2/qmi.c:748-800` | 与 j716f 的 `J716F_QMI_BDF_MAX_CHUNK 6144` 一致（`J716fMhiQrtr.h:150`） | ✅ |
| F8 | WLFW 报文号 | `IND_REGISTER 0x0020 / FW_READY_IND 0x0021 / WLAN_MODE_REQ 0x0022 / CAP 0x0024 / BDF_DOWNLOAD 0x0025 / HOST_CAP 0x0034 / REQUEST_MEM_IND 0x0035 / RESPOND_MEM 0x0036 / FW_MEM_READY_IND 0x0037 / FW_INIT_DONE_IND 0x0038 / M3_INFO 0x003C`；服务 id `0x45` | `wlan_firmware_service_v01.h:10-110`；`J716fMhiQrtr.h:132-146` | ✅ |
| F9 | `WLAN_MODE_REQ` 的 MISSION 值 = **0**（`enum cnss_driver_mode` 首项） | `include/net/cnss2.h:174-183` | — | ✅ |
| F10 | M3 走"主机给内存 + 只发 `{addr,size}`"，固件自取 | `cnss2/qmi.c:829-890`；`J716fWcnProbe.cpp:2960-2972`（arena `+0x700000`） | — | ✅ |
| F11 | C-2 需要 ≥32 MiB 的 DVMA arena；j716f 实际按 64 MiB 预留 | `J716fWcnProbe.cpp:2770-2773`（`arenaBytes < 0x2000000 ⇒ -12`）；`porting.toml:495`（64 MiB） | **我们的 Phase B arena 只有 8 MiB** | ⚠️ 硬冲突（§3.1） |
| F12 | MHI 上下文数组布局（128 ch × 44 B、2 个 ER(32/256 元素 ×16 B)、CMD ring 8×16 B）与 CCABAP/ECABAP/CRCBAP 偏移 | `J716fWcnProbe.cpp:1747-1796` | — | ✅ |
| F13 | QCA6390 芯片内部寄存器要经 BAR0 的 **512 KiB 窗口**访问（`0x310C = 0x40000000|win`，数据落在 `0x80000 + (off & 0x7FFFF)`） | `J716fWcnProbe.cpp:1621-1644` | — | ✅ |
| F14 | SBL→AMSS 转换时芯片会复位自己的 PCIe core，`cfg[0x10]`/`cfg[0x04]` 会掉 | `J716fWcnProbe.cpp:1962-1972`；Phase B 已写进恢复钩子（`phase-b-design.md` §5） | — | ✅ |
| F15 | 我们的 4 份固件 | `amss20.bin` 4,352,144 B / `m3.bin` 266,684 B / `bd_l81a.elf` 57,868 B / `regdb.bin` 19,348 B（SHA-256 见 §5.1） | `package/drivers/Wifi/firmware/`（gitignored，`proprietary-files.txt` 登记） | ✅ |
| F16 | 本仓已有"厂商固件 → 内核镜像"的先例：`a650_gmu.bin`/`a650_zap.elf` 以生成式 C 数组编进 archive，并钉 size+sha256 | `scripts/dagu/dagu-gpu-a650-gmu.py:47-50`、`dagu-gpu-kernel.py:141-165` | — | ✅ |
| F17 | j716f 的 C-3 不是手写 WMI，而是把活设备交给移植后的 Linux ath11k（110 个对象） | `ath11k/sources-ath11k.txt:1-111`；`ath11k/nw_wifi_ath11k.c:1-30`（起 cfg80211/mac80211/ath11k_pci/mhi/qrtr） | — | ✅ |
| F18 | j716f 通过自己的 `request_firmware` 垫片把 **编进内核的 blob** 当文件供给 ath11k（`amss.bin`/`m3.bin`/`board.bin`/`wlan_mac.bin`） | `J716fWifiStack.cpp:325-357` | 决定了 §3 的载体选择 | ✅ |
| F19 | `regdb.bin` 不是 ELF（首 dword `0x000485DD`），`m3.bin` 的 `e_machine=0x03 (EM_386)` | `xxd` 实测 | 主机侧**一律不解析**，逐字节搬运 | ✅ |

---

## 2. 分步里程碑（严守单变量止损）

每一步只允许新增**一个**变量；上一步没留下"可读回的证据"就不许进下一步。
失败一律走 §2.6 的回滚，**不重试、不换参数原地重来**（除 §2.6 列出的两个明确例外）。

### 2.1 C-1 总表

| 步 | 新变量（只此一个） | 动作 | 通过判据（全部为读回值） | 失败码 |
|---|---|---|---|---|
| C1-0 | 芯片内部窗口访问 | §2.2 的 `qcaPowerUp` + `qcaWindowRead/Write` | `0x1E081B0==0x111`；`0x3008` 脉冲后 `MHICTRL.RESET` 自清；`BHI_VER` 两个 word 都不是全 F | `-41` |
| C1-1 | **endpoint 成为 bus master** | `cfg[0x04] |= BUS_MASTER`（**本轮** SMR/S2CR/BDF-SID 已读回） | `cfg[0x04]&6==6`；同时 `sGFSR==0`、`CB72.FSR==0`、`CB72.FAR==0` | `-42` |
| C1-2 | BHI 门铃 | `BHI_STATUS=0` → `IMGADDR_HI/LO`=`seg[0].pa`、`IMGSIZE=512 KiB`、`IMGTXDB=seq` | `BHI_STATUS>>30 == 2(SUCCESS)`，seq 回读等于写入；`0xFFFFFFFF` 视为"链路掉了"继续等到超时（不是失败） | `-43` |
| C1-3 | MHI 上下文数组 | 等 `MHISTATUS.READY==1` → 写 CCABAP/ECABAP/CRCBAP + ER0/ER1 + CMD ring → `MHICTRL[15:8]=2(M0)` | `MHICTRL` 的 STATE 字段读回 2；ER0 的 WP 按"RP-1 元素"写回后 `ERDB` 读回一致 | `-44` |
| C1-4 | BHIe 向量表 | `BHIE_TXVECADDR_HI/LO`=表 PA、`TXVECSIZE`=9×16、`TXVECDB`=seq | `BHIE_TXVECSTATUS` 的 `[29:0]==seq` 且 `[31:30]==2` | `-45` |
| C1-5 | 无（纯观察） | 等 `EXECENV==2` | `BHI_EXECENV==2` 且 `MHISTATUS[15:8]` 非 0xFF；`gfsr==0` | `-46` |

**每步之后必须复读的三项**（免费、且是唯一能把"固件没起来"和"我们 DMA 错了"分开的证据）：
`sGFSR(0x15000048)`、`CB72+0x58 FSR`、`CB72+0x60 FAR`。

### 2.2 C1-0：芯片内部复位（`J716fWcnProbe.cpp:1658-1713` 逐条对照）

Phase B 只到"MHI 首读"，芯片侧的 `PCIE_SOC_GLOBAL_RESET` 与 L1SS 覆盖还没做，这是 C-1 的第 0 步：

| 顺序 | 寄存器（内部地址，经窗口） | 值 | 出处 |
|---|---|---|---|
| 1 | `0x1E081B0` | 写 `0x111` 并回读（最多 5 次，`0xFFFFFFFF` 时先睡 5 ms） | `:1660-1665` |
| 2 | `0x1E402BC`（GCC_PCIE_HOT_RST） | `|= 0x10`，睡 5 ms | `:1667-1671` |
| 3 | `0x1E08228` | 写 `0xFFFFFFFF`（INT_ALL_CLEAR） | `:1673` |
| 4 | `0x1F8031C`（WLAON_QFPROM_PWR_CTRL） | `&= ~4` | `:1674-1675` |
| 5 | L1SS fix（QCA6390 v2.0）：`0x1E0C0AC=0x10`、`0x1E0C628=0x02`、`0x1E0C62C=0x52`、`0x1E0C634=0xFF` | 带掩码重试 10×2 ms | `:1678-1681`、`:1646-1656` |
| 6 | `BHIOFF` 回读 → 若 `0x100 ≤ v < 0x1000`：`BHIe+{0x3C,0x44,0x70,0x78}` 清 0 | 用**活值**而非常数 | `:1684-1691`（注释即写 "0x224 on QCA6390"） |
| 7 | 读 `0x1F80500`、`0x1F80504`；睡 10 ms；`0x1F80504=0`；睡 10 ms；读 `0x1F8060C` | Q6_COOKIE / WARM_SW_ENTRY / reset cause（读清） | `:1693-1698` |
| 8 | `0x3008`（PCIE_SOC_GLOBAL_RESET）脉冲 bit0：置 → 读 → 睡 10 ms → 清 → 读 → 睡 10 ms | — | `:1700-1707` |
| 9 | `0x310C = 0x40000000 | win` 恢复窗口，再 `MHICTRL = RESET(bit1)`，睡 10 ms | 清掉 global reset 留下的 SYSERR | `:1709-1713` |

判据：`0x1E081B0` 读回 `0x111`、`MHICTRL.RESET` 自清、`BHI_VER` 两 word 都非全 F。
**不做这一步就传 SBL**：`BHI_STATUS` 大概率停在 `3(ERROR)`，而 `ERRCODE` 的含义指向芯片内部状态，
会把人引到 SMMU/PCIe 的错方向。

### 2.3 C1-1：BUS_MASTER（唯一允许"开门"的地方）

```c
// 前置（本轮，不可跨轮复用）：Phase B 的六项读回全绿
//   S2CR(slot) == 0x348 ; SMR(slot) == 0x80001c01 ; gfsr == 0
//   PARF+0x2000+4*0x15 == 0x01000100 ; cfg[0x10] == 0x61000004
cmd = cfg[0x04] & 0xFFFF;
cfg[0x04] = cmd | MEM_SPACE | BUS_MASTER;      // 注意：j716f 是 0x6 一次写（:1518），我们分两次
readback;  // 必须 == 写入值
```
- j716f 一次写 `0x6` 是它能接受的顺序，因为它的 SMMU bypass 在**同一函数里先于**它完成
  （`J716fWcnProbe.cpp:1871-1885`）。我们照抄"分两步"，是为了让 `berr=-42` 只可能等于"总线主控开了"。
- 置位后立刻读 `CB72.FSR/FAR` 与 `sGFSR`：非 0 ⇒ **说明 arena 的恒等映射漏了页**，立即回滚。
  （Phase B 的 B-2 形态就是为这一刻准备的：越界会变成 context fault 而不是 global fault。）

### 2.4 C1-2/C1-4：SBL 与 BHIe

复用 Phase B 的 `16 × 512 KiB` 分段 arena，**形状完全不变**：

```
numSegs = ceil(4,352,144 / 524,288) = 9        // 第 9 段 = 157,840 B，其余补 0
seg[i] ← amss20.bin[i*512 KiB .. ]             // memcpy + cleanInv 到一致性点
table[j] = { seg[j].pa, size_j }               // 9 × 16 B = 144 B，放在 arena 的 table 页
```

- `sbl_addr/len` = `seg[0].pa / 512 KiB`（F4）。`sbl_size` 是**上限**；若 `BHI_ERRCODE != 0`，
  唯一允许的调参是把它改成 1 MiB / 2 MiB 再试一次（`mhi_boot.c:597-601` 的语义），其余不动。
- BHI 写入顺序按内核实现补一条 j716f 漏掉的：**先 `BHI_STATUS = 0`**（`mhi_boot.c:380`），
  再写 IMGADDR/IMGSIZE/TXDB。j716f 不写也能过，但我们没有理由省这一句。
- BHIe 的 `TXVECSIZE` = `entries × 16`（j716f：`entries * sizeof(J716fMhiBhieEntry)`，`J716fWcnProbe.cpp:1954`）。
  内核实现里表本身是独立分配、表项数正好 = 段数（`mhi_boot.c:452-508,518-545`），与 j716f 一致 ⇒ 不需要自指项。
- seq：BHI 用 `seq`，BHIe 用 `seq+1`（`J716fMhiBoot.c:83-88`），`0x5eed/0x5eee` 是 j716f 的实测回读值（F1），
  我们沿用同一对起始值即可让日志可直接对照。
- 失败即 `MHICTRL.RESET` 脉冲后回滚（**不要**在 `BHI_STATUS=ERROR` 状态下继续 BHIe）。

### 2.5 C1-3：MHI 上下文（写入即"承诺"）

| 项 | 值 | 出处 |
|---|---|---|
| 布局 | 128 × 44 B（channel ctx）→ 2 × 44 B（ER ctx）→ 44 B（CMD ctx）→ 4 KiB 对齐后放各环 | `J716fWcnProbe.cpp:1747-1760` |
| ER0（控制） | 32 元素 × 16 B，`irq moderation = 0`，`type = 1(VALID)`，`MSI vector = 1` | `:1763-1772` |
| ER1（数据） | 256 元素 × 16 B，`irq moderation = 1 ms`，`MSI vector = 2` | 同上 |
| CMD ring | 8 × 16 B | `:1775-1778` |
| BAR0 写 | `0x58=CCABAP`、`0x60=ECABAP`、`0x68=CRCBAP`、`0x80/0x88`=CTRL base/limit、`0x98/0xA0`=DATA base/limit、`0x10[23:16]=NER=2` | `:1786-1792` |
| ERDB | `0x20` 取值，逐 ER 写 `WP = base+len-16` | `:1794-1800` |
| M0 | `MHICTRL = (v & ~0xFF00 & ~RESET) | (2 << 8)` | `J716fMhiBoot.c:153-160` |

**顺序不可交换**：`READY` → 写上下文 → `M0`；j716f 的状态机就是 `WaitReady → NeedContexts → (M0) → WaitSbl`
（`J716fMhiBoot.c:123-135,153-160`），与内核 MHI 的 `reset→ready` 转换语义一致。
写完上下文必须 `cleanInv` 整块 32 KiB（`J716fWcnProbe.cpp:1749`）——这是 MHI 唯一读我们写的内存的地方。

### 2.6 回滚与仅有的两个重试例外

```
1) ENDPOINT 侧：PERST# low → 1 ms → WLAN_EN low（复用 Phase A 的复位路径）
2) BUS_MASTER 清位 → MEM_SPACE 清位 → BAR0 cfg 复原（0x10/0x14 存值回写）
3) 拆流路由：SMR(slot)=0 → S2CR(slot)=0 → TLBIALLNSNH + GSYNC
4) unmap 所有窗口；arena 保留到下次（重建表比重分配便宜）
```
> 顺序是 **先降 PERST# 再拆 SMMU**？**不**——Phase B §8.1 的结论在这里同样成立：**先拆流路由，再降 PERST#**。
> 反序会让 endpoint 在"路由已拆"的窗口里继续 master。

仅有两个例外：
- **例外 A（PCIe core 自复位恢复）**：当 `MHISTATUS == 0xFFFFFFFF` 且 `cfg[0x00]` 仍等于 `0x110117CB` 时，
  按 `J716fWcnProbe.cpp:1962-1972` 重写 `cfg[0x10]/[0x14]/[0x04]`，每 40 次轮询最多一次。
  这不是重试，是**承认 F14 的事实**：芯片在 SBL 转换时会把自己的 PCIe core 复位。
- **例外 B（`sbl_size`）**：见 §2.4，仅一次。

---

## 3. C-2：QMI 握手 + 三份固件

### 3.1 前置：arena 必须长大（F11）

| 需求 | 字节 | 说明 |
|---|---|---|
| BHIe 9 段 | 4.5 MiB | C-1 已用 |
| QMI `REQUEST_MEM` DDR | 6,160,384（6016 KiB） | 固件说了算，见 F2 |
| QMI `REQUEST_MEM` CALDB | 884,736（864 KiB） | 同上 |
| `m3.bin` | 266,684 | 放 `arena+0x700000` |
| IPCR 环与缓冲 | 0x61000 | ul/dl ring 各 1 KiB + 32×8 KiB dl + 16×8 KiB ul |
| 余量 | ≥ 8 MiB | 固件可能按 mac 数要更多 region |

⇒ **arena v2 = 64 MiB**（j716f 的实证值），布局照抄（`J716fWcnProbe.cpp:1602-1618,2593-2613`）：

```
0x0000000  16 × 512 KiB 段（C-1 用 9 段；其余留给以后的 BHIe 变体/回滚）
0x0500000  meta：table 4 KiB / ctx 32 KiB (+0x10000) / MSI sink 4 KiB (+0x20000)
0x0600000  IPCR：ul ring 0x0 / dl ring 0x1000 / dl bufs 0x10000 (32×8K) / ul bufs 0x50000 (16×8K)
0x0700000  m3.bin（266,684 B）
0x0800000  Q6 heap 起点 … 0x4000000 终点（56 MiB）
```

Phase B 的分配器形状（1×8 MiB → 16×512 KiB）要扩成 **1×64 MiB → 1×32 MiB → 128×512 KiB**，
且 64 MiB 请求在 6 GiB 机器上大概率失败 ⇒ **分段是常态路径，不是兜底**。
页表侧只需把 `DAGU_WIFI_PT_POOL_TABLES` 从 `1+3×16` 按段数重算，恒等映射逐段建（Phase B §4.5 已经这么设计）。

### 3.2 报文序列（每个箭头一次事务，全部用 j716f 的顺序，用 cnss2 补它没有的两条）

| # | 方向 | 报文 | 关键字段 | 判据 / 备注 |
|---|---|---|---|---|
| 1 | H→D | MHI `START_CHAN(18)` on **Ch20(UL)**、**Ch21(DL)** | cmd TRE `dword1 = chid<<24 | 18<<16` | 两个都必得 `CC_SUCCESS(1)`（`J716fMhiQrtr.h:32,49-53`；`J716fWcnProbe.cpp:2645-2671`） |
| 2 | H→D | QRTR `HELLO`（src node 1 → bcast） | — | 对端回 HELLO 要回礼（`:2800-2818`） |
| 3 | D→H | QRTR `NEW_SERVER` service **0x45** | node/port/instance | 拿到 port 才开始发 QMI（`:2895-2903`） |
| 4 | H→D | QMI `IND_REGISTER_REQ 0x0020` | — | resp `result==0` |
| 5 | H→D | QMI `HOST_CAP_REQ 0x0034` | `m3_support = (m3 存在)` | resp `result==0` |
| 6 | D→H | QMI **IND** `REQUEST_MEM_IND 0x0035` | 若干 `{size,type,cfg_count}` | 解析出段表；`J716F_QMI_MAX_MEM_SEGS 16` |
| 7 | H→D | QMI `RESPOND_MEM_REQ 0x0036` | 每段 `{addr,size,type,restore=0}` | 地址来自 arena Q6 heap，**≥1 MiB 段按 1 MiB 对齐**（`:2722-2734`） |
| 8 | D→H | QMI **IND** `FW_MEM_READY_IND 0x0037` | — | 到这里固件已接管那些内存 |
| 9 | H→D | QMI `CAP_REQ 0x0024` | — | **判据：`fw_version == 0x1016846E`**（与本板 Android dmesg 一致）；`chip_family/board_id/soc_id/num_macs` 全部记账 |
| 10 | H→D | QMI `BDF_DOWNLOAD_REQ 0x0025`，`bdf_type=4(REGDB)` | `regdb.bin` 19,348 B → 4 块（6144×3 + 916，末块 `end=1`） | resp `result==0`（F6/F7；**j716f 没有这条，来自 cnss2**） |
| 11 | H→D | QMI `BDF_DOWNLOAD_REQ 0x0025`，`bdf_type=1(ELF)` | `bd_l81a.elf` 57,868 B → 10 块（6144×9 + 2572） | resp `result==0`（F2：j716f 实测 10 chunk err=0） |
| 12 | H→D | QMI `M3_INFO_REQ 0x003C` | `{addr = arena+0x700000, size = 266,684}` | resp `result==0` |
| 13 | D→H | QMI **IND** `FW_INIT_DONE_IND 0x0038` | — | C-2 的主判据 |
| 14 | H→D | QMI `WLAN_MODE_REQ 0x0022`，`mode=0(MISSION)` | — | 见下 |

**两个必须写进代码而不是写进注释的分歧点**：

1. `total_size`：cnss2 每块都填**剩余长度**（`cnss2/qmi.c:749`），j716f 填**文件总长**
   （`J716fWcnProbe.cpp:2836-2840`）。QCA6390 上 j716f 的写法已实证 ⇒ 采用文件总长，
   把"剩余长度"做成一个只在 `resp.result != 0` 时才用的第二变体（单变量）。
2. `WLAN_MODE_REQ`：cnss2 在 `FW_READY_IND` 之后发（`cnss2/main.c:449-470`），
   j716f 全程没发（它把设备交给移植的 ath11k，由 ath11k 在 probe 末尾发）。
   ⇒ **C-2 的成功判据取 `FW_INIT_DONE`，`MISSION` 的 ack 记为"加分项"**，不作为进门条件；
   若后续 C-3 走自研 WMI，则 MISSION 变成必需，届时它是 C-3 的第一个单变量。

### 3.3 时间预算与轮询参数

| 项 | 值 | 出处 |
|---|---|---|
| 总驱动窗口 | 2000 tick × 5 ms = 10 s | `J716fWcnProbe.cpp:2810` |
| 单阶段停滞 | 2000 tick = 10 s 判超时 | 同上 `:1995-1999` |
| `START_CHAN` 等待 | 400 × 5 ms = 2 s | `:2663-2671` |
| 实测耗时 | C-1 452 ms、C-2 105 ms | F1/F2 |

⇒ 我们设 **C-1 5 s / C-2 15 s** 上限（同芯片实测的 10×），超时只报"卡在第几步"，不重试。

---

## 4. C-3：CE/HTC/WMI 活跃扫描（诚实版）

C-3 真正的入口不是"再写几个寄存器"，而是**一条完整的 CE/HTC/WMI 协议栈**。仓库里没有 ath11k 源码
（`refs/dagu/Xiaomi_Kernel_OpenSource/drivers/net/wireless/ath/` 只有 ath10k，`refs/other/.../package/wireless/ath11k/`
只有 j716f 的 110 对象清单与垫片），所以 C-3 的第一步是**补基线**，不是写代码。

| 子步 | 目标 | 单变量 | 判据 |
|---|---|---|---|
| C3-0 | 基线就位 | 无（只读）：把 Linux v7.0.14 `ath11k`（`sources-ath11k.txt:1-111` 的 110 对象）或 j716f 的移植版拉成只读参考树 | 能回答"QCA6390 的 CE 基址/管脚编号/WMI 版本"三个问题 |
| C3-1 | **先证明不需要 CE 也能看到固件活着** | 无：只读 QMI 事件 + 窗口读 `HAL`/`RTC` | 收到 `MSA_READY_IND 0x002B` 或 `FW_READY_IND 0x0021` 的**周期心跳**；`gfsr==0` |
| C3-2 | CE ring 建立 | MHI Ch0..(CE 数-1) 的 START_CHAN | 每个 CE 的 `CC_SUCCESS` + 首个 TX 完成事件 |
| C3-3 | HTC 握手 | `HTC_MSG_SETUP_COMPLETE_EXCHANGE` | 收到 `READY` 消息 |
| C3-4 | WMI | `WMI_INIT_CMDID` → `WMI_READY_EVENTID` | `WMI_READY` 的 `fw_version` 与 C-2 的 CAP 值一致 |
| C3-5 | 扫描 | `WMI_SCAN_REQ(mode=manual)`、2.4 G ch1/6/11 + 5 G ch36/44/149/157 | 收到 ≥1 条 `WMI_SCAN_EVENTID` + ≥1 条 bss 信息（SSID + RSSI） |
| C3-6 | 落到系统面 | 把 SSID/RSSI 填进 `WifiScan.h` 的 `sheng_wifi_scan_multiple` 布局 | 见 §6 |

> **建议（与 j716f 对齐）**：C3-2 之后不要再手写。j716f 的结论是"把活设备交给移植后的 ath11k"（F17），
> 它连 `request_firmware` 都用自己编进内核的 blob 供给（F18）。我们照这条走，C3-2..C3-5 的工作量
> 从"实现一个 802.11 栈"降级成"把 110 个对象编进来 + 写 5 个垫片"。
> 自研 WMI 只在"移植 ath11k 的许可证/构建代价不可接受"时才做，且那时 C3-1 的判据必须先行成立。

---

## 5. 固件载体：明确建议（`.incbin` 进内核镜像）

### 5.1 三个候选（都评估过，附拒绝理由）

| 方案 | 做法 | 空间成本 | 构建成本 | 判定 |
|---|---|---|---|---|
| **A. `.incbin` 进内核 archive**（F16 的本仓 `a650_*` 先例 + F18 的 j716f blob→文件垫片） | 生成 `firmware.S`：`.section __DATA_CONST,__const` + `.incbin <abs path>` + `_size` 标签；由 `dagu-wifi.py` 编成 `.o` 并入 `libDaguWifi.a` | `kernel.macho` 122.0 MiB → **126.5 MiB**（+4.48 MiB，+3.7%）；`boot.img` 162.1 MiB → **~166.6 MiB**（两处体积基线原载 `_work/knowledge/build-chain-2026-11-30.md:22,26`，该文 2026-12-17 已删除） | 一次 `clang -c`，**<1 s**，无文本膨胀 | ✅ **推荐** |
| B. 放进 payload FAT 卷 | `payload/Payloads/kernel.macho.wififw` | payload 卷上限 `size_mib=160`（`board.toml:117`），内容检查在 `UniXNU/scripts/unixnu/payload.py:278-281`；抬上限要改 `board.toml` 且 `boot.img` 同样长 4.5 MiB | 需要 `unixnu build payload` 支持新成员 ⇒ **改 `UniXNU/`，违反零修改铁律** | ❌ |
| C. 放 owner Data 卷（走 addon） | 复用 `gpu-addon` 归档，把固件作为成员落到 `/private/var/ngpu/...` | 内核不长大 | 要改归档打包 + 新增"内核读文件"（`vn_rdwr` + vfs context）+ 时序依赖 Data 挂载晚于 Phase A | ⚠️ 仅作 A 失败时的退路（A 的失败条件只有一条：`boot_a` 装不下 166.6 MiB） |

**为什么 A 而不是 B**：B 的 4.5 MiB 与 A 一模一样地长在 `boot.img` 上（payload 是 boot.img 的主要成员），
但 B 额外要求改官方构建器；A 只动我们自己的 `scripts/dagu/dagu-wifi.py`。

**A 的具体形状**（照抄两处已验证的做法）：

```asm
/* 由 scripts/dagu/dagu-wifi.py 生成；不要手改 */
        .section __DATA_CONST,__const
        .globl _dagu_wifi_fw_amss
        .p2align 12
_dagu_wifi_fw_amss:
        .incbin "/abs/path/package/drivers/Wifi/firmware/amss20.bin"
        .globl _dagu_wifi_fw_amss_size
        .p2align 2
_dagu_wifi_fw_amss_size:
        .long 4352144
        /* m3 / bdf / regdb 同上 */
```
- 文件缺失时写 `.space 16` + `size = 0`（j716f 的 CI 桩做法，`scripts/build-j716f-display-keystore.py:1253-1274`），
  这样干净树/CI 仍可链接，而 `wifi.phasec` 会明确报"固件未编入"。
- 生成脚本必须**钉 size + SHA-256**（本仓 `dagu-gpu-a650-gmu.py:47-50` 的做法），不符就构建失败：
  `amss20.bin` `dd8d8355b368af77fefd25f7b8d5b66476a042427f98365242973f438577262e`、
  `m3.bin` `936a00c4eb759caa321af63946cb2541bafee19f9066ca1af5dbf94e164ba61b`、
  `bd_l81a.elf` `fc3100d41d81cf7ffc0cfe8cf80e3a4db2666fa433c75ab51c15df30da69896f`、
  `regdb.bin` `501b25c39f9a5962fc21eb40cee47ab607fa7034cc5349a85a148738b316c102`。
- **为什么不用生成式 C 数组**：4.5 MiB 编成 `0x..,` 文本是 ~27 MB 源码，clang 要真解析它；
  `.incbin` 是汇编器直接 `read()`，两者产物的 `__const` 段内容一致，但前者白送 20-30 s 构建时间。
  （本仓 `DaguA650ZapFirmware.cpp` 走 C 数组是因为 13,964 B 太小，两种做法没差别。）
- 二进制入库：`package/drivers/Wifi/firmware/` 已在 `.gitignore:27` 且登记在 `proprietary-files.txt`，
  `.S` 里的绝对路径由脚本生成 ⇒ **固件字节不进展出树**，符合 AGENTS.md §6。

### 5.2 空间/构建时间结论

| 项 | 现在 | 之后 | 备注 |
|---|---|---|---|
| `kernel.macho` | 122.0 MiB | ~126.5 MiB | +3.7%；XNU prelink 对 +4.5 MiB 段无感 |
| `payload.img`（FAT） | 160 MiB（上限 `size_mib=160`） | 不变 | 内核变长但仍在 160 MiB 内（还需核 `payload.py` 的内容和） |
| `boot.img` | 162.1 MiB（`169,926,656 B` 归档） | ~166.6 MiB | **唯一硬约束**：`boot_a` 分区容量未取证（见 §8-U1） |
| 构建时间 | — | +<1 s（汇编 pass） | 与 `.incbin` 无关的部分零变化 |

---

## 6. 中断：先轮询，后 GIC SPI 800..831

| 阶段 | MSI 目标 | 理由 |
|---|---|---|
| **C-1** | 保持 Phase B 的 **4 KiB sink 页**（`Message Address = sink PA`、`MME=2`、`Data=0`） | BHI/BHIe 的完成靠 `BHI_STATUS` / `BHIE_TXVECSTATUS` **读回**，根本不需要中断；MHI ER 的 RP 在我们的上下文里，轮询 `mhiPopEvent` 就是 j716f 的实证路径（`J716fWcnProbe.cpp:2622-2643`） |
| **C-2** | 同上 | IPCR Ch20/21 的收包完全靠轮询 ER1（`:2843-2880`），j716f 全程零中断跑完 C-2 |
| **C-3** | 切 `Message Address = 0x17A10040`、`Data = 向量号`，注册 GIC | CE 完成与 WMI 事件是**高频**的，轮询会把 CPU 吃掉；且此时才有"必须响应"的真实理由 |

- 门铃控制器与 SPI 号：`pcie0_msi@17a10040`，DT `interrupts = <0 0x300 1 … 0x31F 1>` ⇒ GIC INTID **800..831**
  （`phase-b-design.md` §6.1；DT 中断号 + 32 = INTID，故 `0x300(768) → 0x320(800)`，与 GPU 的 DT 300 → INTID 332 同一换算）。
- 接线方式沿用本板 GPU 的实证：`armcpu_spi_attach(INTID, edge, …)`，attach 期间 masked，
  自检通过后再 `unmask`（`_work/index.md` M4-C 段）。MSI 是**边沿**（DT type 1）⇒ `edge = true`。
- **不能跳过的前置**（Phase B 已写进 `phase-b-design.md` §6.2）：`pcie0_msi` 的 32 条 SPI 在没注册 handler 之前
  必须保持未映射/未使能，杜绝"设备发了边沿、GIC 挂着没人清"。
- 交叉验证手段（免中断即可做）：把一个已知向量"手动写门铃"——读 sink 首 dword 是否变化，
  确认 `Data = 向量号` 的语义，再决定 SPI = `800 + data`。

---

## 7. 代码落点、单测、验证门

| 东西 | 落点 | 说明 |
|---|---|---|
| C-1/C-2 的常量（BHI/BHIe 偏移、MHICFG、ctx 布局、窗口寄存器、QMI 报文号、BDF type、chunk 6144、MISSION=0） | `package/drivers/Wifi/DaguWifiBoard.h`（新 `Phase C` 两节） | 与现有 `MHI/BHI` 节同风格；`DAGU_WIFI_BHIEOFF_QCA6390` 已有，不重复定义 |
| 决策层（纯函数，host 可测） | `package/drivers/Wifi/DaguWifiPhaseC.h` | BHI/BHIe 状态判定、`EE→阶段`映射、BHIe 表构造（`{pa,size}` 数组）、QMI TLV 编解码、REQ_MEM 段表分片、BDF 分块切片（回归到 `regdb` 4 块 / `bd_l81a` 10 块） |
| 序列层 | `package/drivers/Wifi/DaguWifiPhaseC.cpp`（新 TU） | 复用 `DaguWifiHal`（Phase B 已扩 `cleanInv`）；**日志必须走 DebugUtil v2**，禁裸 `kprintf` |
| 固件载体 | `scripts/dagu/dagu-wifi.py` 增：生成 `build/dagu-wifi/DaguWifiFirmware.S` + 编译 + 归档；`SOURCES` 加 `DaguWifiPhaseC.cpp` | 现有门禁保留：`__mod_init_func`=0、无 `__GLOBAL__sub_I_*`、入口符号 `T`、不 import `_kprintf/_IOLog` |
| 控制台 | `wifi.phasec help|status|1|2|3`（经 `DaguWifiPhaseA` 的 handler 转发） | `1` = C-1、`2` = C-1+C-2、`3` = C-3；缺省不跑，`dagu-wifi` 缺省 0 |
| host 单测 | `package/drivers/Wifi/tests/wifi_host_tests.cpp` | 见下 |

单测最小集（每条都对应一次真机失配）：
1. BHIe 表：4,352,144 B → **9 段**，末段 **157,840 B**；不足 512 KiB 的段补零逻辑。
2. BHI/BHIe 状态机：`0xFFFFFFFF`（链路掉）≠ 失败；`ERROR(3)` 才读 `ERRCODE`；`seq` 不匹配要等。
3. 上下文编码：ER0 32 元素 / ER1 256 元素 / CMD 8 元素；`MHICFG.NER=2` 的读改写不碰 `NCH`。
4. QMI：`REQUEST_MEM_IND` 多段解析（上限 16）、`RESPOND_MEM_REQ` 编码、`seg_id` 递增与 `end` 置位。
5. BDF 切片：`regdb`(19,348) → 4 块末块 916 B；`bd_l81a`(57,868) → 10 块末块 2,572 B。
6. `CAP` 解析：`fw_version == 0x1016846E` 视为通过，不等只警告（可能是不同的原厂包）。
7. 回滚顺序：`unroute → unbar → PERST#`（顺序错要能被断言抓住）。

真机验证门（一次只加一个）：`wifi.phasec 1` → 打印
`ee=0x2 bhi=0x80005eed bhie=0x80005eee st=0x2 gfsr=0x0 ev=<n> ms=<t>` 六项齐了，才允许 `wifi.phasec 2`。

---

## 8. 未决（按会咬人的顺序）

| # | 未决 | 怎么解 | 阻塞谁 |
|---|---|---|---|
| U1 | `boot_a` 分区容量是否 ≥ 166.6 MiB（当前归档 162.05 MiB） | 只读：设备 GPT dump（仓库内无该数据；`_work/knowledge/hardware.md` 未记录）。**在拿到这条之前，§5 的 A 方案带一个前提** | §5 A 方案 |
| U2 | `BHIe` 是否需要把"表自身"也作为一项 | j716f 的表只有 9 项且实证成功（F5）⇒ 先按 9 项；失败时唯一加项是"补自指项" | C-1 |
| U3 | `regdb.bin` 与 `bd_l81a.elf` 的**先后** | 按 cnss2（REGDB 先，`main.c:394-398`）；若 CAP 后第一次 BDF 就 `resp!=0`，换成"先 ELF 后 REGDB"（单变量） | C-2 |
| U4 | `total_size` 语义（文件总长 vs 剩余长度） | §3.2 分歧点 1；先按 j716f（文件总长） | C-2 |
| U5 | `WLAN_MODE_REQ(MISSION)` 是否必需 | 先不依赖它（§3.2 分歧点 2）；C-3 若走自研 WMI 才变成必需 | C-3 |
| U6 | `board_id` 是否真为 `0xFF`（cnss2 选 `bd_l81a.elf` 的前提是 `board_id == 0xFF`，`cnss2/qmi.c:576,619-624`） | C-2 的 CAP 回读会直接给出；我们反正按文件名取，不依赖它 | C-2（弱） |
| U7 | GIC SPI 800..831 的 `Data`↔SPI 精确映射 | §6 的门铃交叉验证 | C-3 |
| U8 | `m3.bin` 的 `e_machine=0x03(EM_386)` 是原厂打包事实还是抽取错位 | 与 Android `dmesg` 的 m3 加载记录对照；主机不解析 ⇒ 不阻塞 | 无 |

---

## 9. Phase D 预览：系统侧接口边界（只记边界，不设计）

j716f 的做法把边界钉得很清楚，我们 Phase D 直接继承这三条：

1. **没有 IO80211 family kext 可链接**：j716f 在 `J716fWifiNet.cpp:1080-1085` **自己声明**了
   `IO80211Controller` / `IO80211Interface` / `IONetworkStack` 三个空壳类（`OSDeclareDefaultStructors` +
   `OSDefineMetaClassAndStructors`），靠 `ifnet_allocate_extended` 建 `en0`（`:1160-1205`）、
   再把 `IOInterfaceName`/`IOInterfaceType=IFT_ETHER`/`IO80211InterfaceRole=Infrastructure`/`IOMACAddress`
   挂进 IORegistry（`:1140-1150`）。**这就是"系统侧认可一块 Wi-Fi 网卡"的最小充分集**。
2. **`airportd` 走 Apple80211 ioctl，不走 IOKit 方法**：`SIOCSA80211 0x802869c8` /
   `SIOCGA80211 0xc02869c9`（`J716fWifiNet.cpp:57-58`，`:1022-1037`）。扫描能力的两个关键位：
   `APPLE80211_CAP 22`（命名扫描，缺它命名扫描立刻 -3903）与 `46`（scan-done 事件），
   扫描请求体 `0x14e8` 字节、SSID 表在 `0xc`（每项 40 B，最多 9 名 + 1 个通配）、`0x200` 是 scan type
   （`WifiScan.h:1-25`）。⇒ **C-3 的 SSID/RSSI 最终要落进这个布局**，所以 C-3 的输出结构从第一天就该
   按 `sheng_wifi_scan_multiple` 的字段命名，而不是自造一套后再翻译。
3. **Skywalk/netagent 是另一层**：`nw_control.h`（`org.unixnu.wifi.control`，magic `0x3143574e`，
   40 B 头，`NW_CONTROL_MAX_MESSAGE 65536`）与 `nw_abi.h`（板级 vs 模块的纯 C 边界：`now_ms/sleep_ms/poll/
   dma_alloc/dma_map/dma_sync`）；`nw_control_endpoint.h` 明确"回调与指针绝不跨用户态"。
   ⇒ 我们若复用这些头，Phase D 的接口就是"给 `nw_abi.h` 的 8 个函数指针填实现"，而不是重新发明传输层。

C-3 与 D 之间**唯一必须提前确定**的事：MAC 地址来源。j716f 把 MAC 同时写进
`/chosen/mac-address-wifi0` 与 `/arm-io/wlan/local-mac-address`（`J716fWifiStack.cpp:303-323`），
并用伪造的 `wlan_mac.bin`（`address=xxxxxxxxxxxx\n` 文本，`:325-338`）满足 ath11k 的文件需求。
我们的 `board.toml` 目前没有 WiFi MAC 键 — 这是 Phase D 的第一个输入，不是 Phase C 的。

---

### 附：本文引用的行号

- 参考实现（j716f，同 SoC + 同芯片）：
  `package/wireless/J716fMhiBoot.c:12-31,46-54,56-80,111-151,153-160,170-182`；
  `J716fMhiBoot.h:13-42,44-74`；`J716fMhiQrtr.h:11-26,32-39,49-59,89,132-152`；
  `J716fWcnProbe.cpp:1558-1559,1582-1619,1621-1644,1646-1656,1658-1713,1715-1739,1747-1800,1819-1826,1829-2048,2517-2521,2556-2620,2622-2643,2645-2671,2672-2734,2735-3035`；
  `J716fWifiNet.cpp:57-58,1022-1037,1080-1085,1128-1160,1160-1205`；`J716fWifiStack.cpp:303-357`；
  `WifiScan.h:1-25`；`nw_abi.h:1-20`；`nw_control.h:1-16`；`nw_control_endpoint.h:1-12`；
  `ath11k/sources-ath11k.txt:1-111`；`ath11k/nw_wifi_ath11k.c:1-30`；
  `porting.toml:495,552,554`
- 厂商内核（dagu Xiaomi 树，只读）：
  `drivers/bus/mhi/core/mhi_boot.c:301-353,356-430,452-508,518-545,547-700`；
  `drivers/net/wireless/cnss2/qmi.c:52,61,67,576,619-624,697-800,829-890`；
  `drivers/net/wireless/cnss2/main.c:391-410,449-470`；`drivers/net/wireless/cnss2/main.h:286-289`；
  `drivers/soc/qcom/wlan_firmware_service_v01.h:10-110`；`include/net/cnss2.h:174-183`
- 本仓既有：`package/drivers/Wifi/DaguWifiBoard.h:652-757`、`package/drivers/Wifi/DaguWifiPhaseB.h:39-47,76-90`、
  `package/drivers/Wifi/DaguWifiPhaseB.cpp:1074-1110,1689`、`_work/modules/wifi/phase-b-design.md §4.5/§5/§6.2/§8`、
  `scripts/dagu/dagu-wifi.py:1-60`、`scripts/dagu/dagu-gpu-a650-gmu.py:47-50`、`scripts/dagu/dagu-gpu-kernel.py:141-165`、
  `board.toml:114-117`、`.gitignore:27`（原 `_work/knowledge/build-chain-2026-11-30.md` 已于 2026-12-17 删除）、
  `_work/index.md`（M4-C 段：`armcpu_spi_attach`）、`UniXNU/scripts/unixnu/payload.py:92-114,278-281`、
  `scripts/build-j716f-display-keystore.py`（在参考仓）：`:1253-1274,1544-1545`
