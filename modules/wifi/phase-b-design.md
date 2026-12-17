# Wi-Fi Phase B 设计：stream `0x1c01` 私有 stage-1 bank · BAR0 · MSI · MHI 首读

> 状态：设计（未上机）。Phase A 已能在 dagu 上把 PCIe0 训到 L0 并读回 `0x110117CB`
> （`package/drivers/Wifi/DaguWifiPhaseA.cpp`，host 374 checks 全绿）。
> 本文只覆盖 Phase B 的第一步：**让 QCA6390 能安全地开始 DMA**——SMMU 流路由 + BAR0 + MSI + MHI 寄存器首读。
> 固件下载（BHI SBL / BHIe AMSS）、MHI 通道上下文、QRTR 属 Phase C，不在本文。
> 写入范围：`package/drivers/Wifi/`（代码）与本文（设计）；**不改** `board.toml` / `configs/dagu_defconfig` / 板级 glue。

---

## 0. 一句话

Phase B 的唯一危险动作是"让 endpoint 成为 bus master"。整机 20 s 复位不是 SMMU 写错一个位，
而是**在流没有合法 stage-1 路由的情况下让 endpoint 发 DMA**。所以 Phase B 的骨架是：

```
读回 SMMU 现状 → 写 PARF BDF→SID（0x0100 → 0x01）→ 选一个私有 bank → 装 stage-1 恒等表
→ 接 S2CR/SMR（0x1c01）→ BAR0 分配 + MEM_SPACE（此时只能读 MHI，还不能 DMA）→ MHI 首读
→ [Phase C] BUS_MASTER + 固件下载
```

**顺序不可交换**；`BUS_MASTER` 是最后一道闸，不是第一步。

---

## 1. 事实基线与置信度

| # | 事实 | 值 | 来源 | 置信 |
|---|---|---|---|---|
| F1 | 同 SoC（SM8250-AC）+ 同芯片（QCA6390 `17cb:1101`）在 j716f 上跑通全栈 | — | `refs/other/SM8150_UniXNU-j716f-Denis0x00/package/wireless/`（`J716fWcnProbe.cpp` 3283 行 + `J716fMhiBoot.{c,h}`） | ✅ |
| F2 | 本 SoC 家族 `S2CR.TYPE = BYPASS(1)` 读回是 **FAULT(2)**，直通只能用"翻译型 CB + `SCTLR.M=0`" | — | 项目记忆 `dagu/fact`（同族 tb371fc 实机参数）；`J716fSmmuBypass.h:5-7` 同一结论 | ✅ |
| F3 | stream `0x1c01` **严禁 SMMU bypass**，否则 ~20 s 整机复位；必须建私有 stage-1 bank | — | 用户红线原话：「硬红线：Phase B 起 stream 0x1c01 严禁 SMMU bypass（20s 整机复位），须建私有 stage-1 bank」 | ✅（现象） |
| F4 | SMMU 未匹配流 → abort → 总线堵死 → 整机重启，同型事故已在 GPU CP 上发生过 | — | `dagu/lesson`：`CP_SQE_CNTL=1` 首次取微码时 SMR 缺 GPU 流 → abort → 挂死 | ✅ |
| F5 | apps-smmu 能力位（XBL 自打印：`idr0=4C017E57 idr1=6000004A idr2=00005111`，87 SMR / 74 CB） | 见 §2.2 解码 | `.cache/device-dump-20261201` 的 `xbl_a.img` 字符串 | ⚠️ 未在 apps-smmu 运行时读回（`_work/modules/gpu/evidence/reverse/2026-12-01-secure-images.md:11` 明确"很可能是 APPS"） |
| F6 | 同板 GPU SMMU 运行时读回（对照样本，非 apps-smmu） | `SCR0=0x00260406 ID0=0x4c017e06 ID1=0x20000005 ID2=0x00005511` | 同上 `:44-48` | ✅（GPU 窗口 `0x3da0000`） |
| F7 | stage-1 CB 可用编码（S1-only 同族实机跑通） | `CBAR=0x1f300`、`TTBCR2=0x38011`、`TTBCR=0x80802020`、`MAIR0=0xff44`、`SCTLR=0x1167`、叶子 `pa\|0xE03` | `package/drivers/Adreno650/smmu/A650Smmu.cpp:392-445`；`A650SmmuPageTable.h:30-80`；`dagu/fact`(tb371fc) | ✅ |
| F8 | MHI/BHI 偏移 | `REGLEN 0x00`、`MHIVER 0x08`、`MHICFG 0x10`、`CHDBOFF 0x18`、`ERDBOFF 0x20`、`BHIOFF 0x28`、`BHIEOFF 0x2C`、`MHICTRL 0x38`、`MHISTATUS 0x48`；BHI 块 `VER_MINOR 0x00 / VER_MAJOR 0x04 / IMGADDR 0x08 / EXECENV 0x28 / STATUS 0x2C / ERRCODE 0x30` | `refs/dagu/Xiaomi_Kernel_OpenSource/drivers/bus/mhi/core/mhi_internal.h:13-63,169-190` | ✅ |
| F9 | QCA6390 `BHIEOFF = 0x224` | — | `J716fWcnProbe.cpp:1682`（"live BHIEOFF (0x224 on QCA6390)"） | ⚠️ 待 dagu 实测确认 |

解码 F5（`drivers/iommu/arm-smmu-regs.h:62-100` 位域）：

```
ID0 = 0x4C017E57  → S1TS(bit30)=1   S2TS(bit29)=0   EXIDS(bit8)=0   NUMSMRG[7:0]=0x57=87
ID1 = 0x6000004A  → NUMPAGENDXB[30:28]=6 → numpages=2<<6=128   NUMCB[7:0]=0x4A=74   NUMS2CB[23:16]=0   PAGESIZE(bit31)=0 → 4 KiB
ID2 = 0x00005111  → IAS=1→36 位   OAS=1→36 位   UBS=1→36 位   PTFS_4K(bit12)=1
```

即 **S1-only、无 stage-2 CB**（与 F6 的 GPU 样本一致），`EXIDS=0` ⇒ `SMR.VALID` 置位、
`S2CR.EXIDVALID` **不置位**。这直接决定 §4 的编码。
XBL 映射 `0xD0000` ≈ (128+74)×4096=0xCA000 向上取到 64 KiB 边界，与 74 个 bank 自洽。

---

## 2. 窗口与流身份

### 2.1 物理窗口（全部来自 `.cache/device-dump-20261201/fdt.dts`）

| 用途 | 地址 | 大小 | 出处 |
|---|---|---|---|
| apps-smmu 基址 | `0x15000000` | `0x100000`（TCU `0x15182000`） | `fdt.dts:11848-11850` |
| PCIe0 PARF | `0x01C00000` | `0x3000` | `fdt.dts:10799`（`DaguWifiBoard.h:47-60` 已收录） |
| PCIe0 DBI / ELBI / iATU / CFG | `0x60000000 / 0x60000F20 / 0x60001000 / 0x60100000` | `0xf1d / 0xa8 / 0x1000 / 0x100000` | `fdt.dts:10799` |
| PCIe0 MEM（prefetchable） | `0x60300000` | `0x03D00000`（到 `0x63FFFFFF`） | `fdt.dts:10805` |
| MSI 控制器 | `0x17A10040` | `0x0`（写地址即触发） | `fdt.dts:10880-10887` |
| PCIe TBU | `0x151A1000`，status `0x15182238` | stream 区间 `0x1c00 + 0x400` | `fdt.dts:11963-11967` |

**BAR0 候选必须落在 `0x60300000..0x63FFFFFF` 内**（MEM 窗口），见 §5。

### 2.2 stream 身份：`0x1c01` 从哪来

```dts
qcom,smmu-sid-base = <0x1c00>;                                  // fdt.dts:10836
iommu-map = <0x00 0x47 0x1c00 0x01   0x100 0x47 0x1c01 0x01>;   // fdt.dts:10837
```

两条映射：RID `0x00`（RC 自己）→ SID `0x1c00`；RID `0x100`（bus1/dev0/fn0）→ SID `0x1c01`。
厂商实现不是"硬件自动＝RID"，而是 **PARF 里的 BDF→SID 哈希表**：

- 表基址 `PARF + 0x2000`（`pci-msm.c:75` 的 `PCIE20_PARF_BDF_TO_SID_TABLE_N`）；
- 索引 = `crc8(bdf_be16)`，共 256 项 × 4 B；条目编码 **`BDF<<16 | pcie_sid<<8 | NEXT`**（`pci-msm.c:4912`）；
- `pcie_sid = smmu_sid - smmu_sid_base`（`pci-msm.c:4148-4153`）⇒ BDF `0x0100` 的
  `pcie_sid = 0x01`，条目值 `0x01000100`；
- 该表按 `iommu-map` 生成，**不是** `qcom,bdf-to-sid` 专属路径（dagu DT 无该属性，`fdt.dts` 全文无 `bdf` 字样）。

⇒ Phase B 必须自己保证这条映射存在（写表时 endpoint 还在 PERST# 里，是安全窗口）。**写表方式已由 `v64` 真机翻案：**

- **旧设计（"只写自己那一项"）作废**：它假设上电时表要么干净、要么装着别人写好的合法条目，据此判
  "槽非空 ⇒ 固件已建好 / 冲突链 ⇒ 停止"。`v64` 实测：上电后 **256 槽全是随机残值**（首读 hash `0x15`
  就是 `0xe531ec07` 这类东西），既不是空槽也不是合法条目，`NEXT` 链根本无从解读；任何"merge 进现状"
  的做法写下去都读不回 `0x01000100`（`berr=-24`）。
- **改为参考实现的顺序**（`pci-msm.c:4851-4861` 的 `msm_pcie_config_sid()`，注释原文就是 "Registers need
  to be zero out first"；同 SoC + 同 EP 的 `J716fWcnProbe.cpp:1413-1418` 完全一致）：
  1. 先读 `PARF+0x2000+4*0x15` 存日志 —— 这是"上电残值"的唯一证据，丢掉就再也看不到；
  2. **清零全 256 槽**（`256 × 4 B`），顺带统计清零前非零槽数、清零后复查一遍
     （`tnz=1 tnz_after=0` = 擦干净了、自己那项没写进去；`tnz_after=1` = 写根本没生效，两种病分开报）；
  3. **条件清** `PARF_BDF_TO_SID_CFG` bit0（bypass 位）——只在它真的置位时才写：该寄存器其余位在本平台
     没有文档，多余的读-改-写会把总线回来的值原样写回去；
  4. 写 `PARF+0x2000+4*0x15` = **`0x01000100`**（`BDF<<16 | pcie_sid=0x01 <<8 | NEXT=0`）；
  5. 读回比对，不等则 `berr=-24` 退出（不重试、不改第二项）。
- 索引仍是 `crc8_msb(be16(bdf), poly=0x07)`（`pci-msm.c:167` 的 `MSM_PCIE_CRC8_POLYNOMIAL = BIT2|BIT1|BIT0`，
  `:7179` 的 `crc8_populate_msb`，init 0）⇒ BDF `0x0100` 落到 **hash `0x15`**。
- **整表清零为什么不越界**：这张表在 PCIe0 自己的 PARF（`0x01C02000`），索引只覆盖**本 RC** 的 requester ID，
  碰不到别的总线；而且 RC 自身的 BDF `0x0000` 编码出来正好是 `0x00000000`，与"空槽"同值 ⇒ 不存在
  "把自己清零后自己没了"的问题。表是 scratch SRAM、上电无人复位，这正是它能带着残值上桌的原因。
  也正因如此，判据只能是 **hash `0x15` 读回等于 `0x01000100`**，而不是"表非全零"。
（`PARF+0x234 SID_OFFSET`、`PARF+0x24C BDF_TRANSLATE_CFG` 在厂商 dwc 驱动里只有宏、没有使用者，
语义未确认；Phase B 只读记录，不据此下结论。）

---

## 3. 红线：为什么 "bypass" 等于 20 s 整机复位

三条证据串成一条链，缺一条都不该动手：

1. **BYPASS 编码不可用**：本 SoC 家族 `S2CR.TYPE=1` 写下去读回 `TYPE=2 (FAULT)`（F2）。
   也就是说"先 bypass 试试"实际得到的是"流处在 FAULT"——比不写更糟：它看起来配置过了。
2. **未匹配流会 abort 整条总线**：GPU 的 `CP_SQE_CNTL` 事故就是这个形状（F4）——SMR 缺一条流，
   CP 首次取微码 → abort → completion 永不返回 → AXI 从口堵死 → 整机重启。
3. **本板 Wi-Fi 的红线是实测结论**（F3）：20 s 后整机复位。

所以 Phase B 的判据不是"我把流设成直通了"，而是"**这条流从它第一次能发 DMA 的那一刻起，
就有一个合法的、可解释的、可归因的 stage-1 上下文**"。这就是"私有 stage-1 bank"：

- **私有**：不与他人共享（不像 `J716fSmmuBypass.h:5` 那样所有 bypass 流挤最后一个 bank）；
  建/拆 Wi-Fi 不会动到 UFS/USB 已经在用的 bank。
- **stage-1**：`CBAR.TYPE=1 (S1_TRANS_S2_BYPASS)`（本 IP 无 stage-2，F5/F6），真正做翻译的是 stage-1 页表。
- **两条实现等级**（同一 CB、同一路由，只差 `SCTLR.M`）：
  - **B-1 直通**：`SCTLR.M=0`（stage-1 关闭）。等价于 j716f 的用法，但用的是翻译型 CB，
    不是 `S2CR.TYPE=BYPASS` 编码 ⇒ 避开红线。
  - **B-2 恒等翻译**（Phase B 的目标形态）：`SCTLR.M=1` + 恒等表，只映射我们真正要交给设备的
    那几段内存。越界 DMA 变成 **context fault**（`CBn.FSR`/`FAR` 可读、`CBFRSYNRA` 带 SID），
    而不是升格成 global fault / 总线 abort。

---

## 4. 私有 stage-1 bank：逐寄存器设计

### 4.1 寄存器地图（base `0x15000000`，GR1 = base+0x1000，CBn = base+0x80000+n×0x1000）

`numpages=128`（ID1[30:28]=6）⇒ `cb_base = 0x15000000 + 128×4096 = 0x15080000`；
CB 数 74 ⇒ 最后一个 bank 结束于 `0x150CA000`，全部落在 1 MiB 窗口内。

| 寄存器 | 偏移 | 备注 |
|---|---|---|
| `sCR0` | GR0+0x00 | **只读，不写**（见 §8.2 禁止清单） |
| `sACR` | GR0+0x10 | 只关注 bit26 `CACHE_LOCK` |
| `ID0/ID1/ID2` | GR0+0x20/0x24/0x28 | 能力位，只读 |
| `sGFSR` / `sGFSYNR0/1/2` | GR0+0x48 / 0x50/0x54/0x58 | global fault 记录，末读一次 |
| `TLBIVMID` / `TLBIALLNSNH` / `TLBIALLH` | GR0+0x64 / 0x68 / 0x6C | 直接寄存器，不走 CMDQ |
| `sTLBGSYNC` / `sTLBGSTATUS` | GR0+0x70 / 0x74 | bit0 `GSACTIVE` |
| `SMR(n)` | GR0+0x800+4n | |
| `S2CR(n)` | GR0+0xC00+4n | |
| `CBAR(n)` / `CBFRSYNRA(n)` / `CBA2R(n)` | GR1+0x0/0x400/0x800 +4n | |
| `CBn.SCTLR / ACTLR` | CBn+0x00 / 0x04 | |
| `CBn.TTBCR2 / TTBR0(64) / TTBR1(64) / TTBCR` | CBn+0x10 / 0x20 / 0x28 / 0x30 | |
| `CBn.S1_MAIR0 / MAIR1` | CBn+0x38 / 0x3C | |
| `CBn.FSR / FAR / FSYNR0` | CBn+0x58 / 0x60 / 0x68 | FSR 是 W1C |
| `CBn.S1_TLBIALL / TLBSYNC / TLBSTATUS` | CBn+0x618 / 0x7F0 / 0x7F4 | |

全部出自 `drivers/iommu/arm-smmu-regs.h:27-160`；同板 GPU 已验证同一批偏移（`A650Smmu.cpp:252,392-445`）。

### 4.2 首读（写任何位之前，按此顺序采集并逐条判定）

| # | 读 | 判据 | 期望 |
|---|---|---|---|
| 1 | `GR0+0x00 sCR0` | 记录；`CLIENTPD(bit0)=0`（SMMU 在服务） | `0x00260406` 同族形态（F6，apps 上待实测） |
| 2 | `GR0+0x10 sACR` | `bit26 CACHE_LOCK`：为 1 则先清再写 SMR；清不掉 → **停止**（写 SMR 会被静默忽略，`smmu-programming.md §3.2`） | 0 |
| 3 | `GR0+0x20/24/28` | `S1TS=1`、`S2TS=0`、`EXIDS=0`、`NUMPAGENDXB=6`、`NUMCB≥2`、`PTFS_4K=1`、IAS/OAS=36 | F5 四值 |
| 4 | `SMR[0..NUMCB-1]` + `S2CR[0..NUMCB-1]` | 记录每条的 `VALID/SID`、`TYPE/CBNDX`：得到"哪些 bank 已被引用"与"第一个空闲 SMR 槽" | 74 条全扫 |
| 5 | `GR0+0x48 sGFSR` | 非零说明已有 global fault（可能是上一次 Wi-Fi 尝试留下的，见 `DAGU-SMMU` 诊断） | 0 |

> 首读是**纯读**：不写任何寄存器，不建表，不碰 CB。若第 1/3 条与期望矛盾，直接
> "SMMU 不可用"退出（此时 endpoint 仍在 PERST# 里，代价为零）。

### 4.3 选 bank

```
busy(n) = ∃slot: S2CR[slot].CBNDX == n          // ① 被路由引用（不看 SMR.VALID）
        ∨ SCTLR(n).M == 1                        // ② 翻译已开
        ∨ TTBR0(n)[47:12] != 0                   // ③ 表基址非零（[63:48] 是 ASID，可合法非零）
        ∨ CBAR(n).VMID != 0                      // ④ 有人按 stage-2 选过它
        ∨ CBAR(n).TYPE ∈ {2,3}                   // ⑤ stage-2 intent（复位/XBL 交不出来）
        ∨ n == NUMCB-1                           // ⑥ 尾 bank 保留（UFS 共享 bypass bank）
bank = max{ n < NUMCB-1 : ¬busy(n) }             // 从尾部往下取，正常落在 CB 72
```

- **旧判据已被真机推翻**（`v64`–`v66`）：原设计用 `SCTLR(n)==0 ∧ CBAR(n)==0` 找"没人碰过"的 bank。
  实测本板 74 个 bank 上电时**没有一个读全零**——未被使用的 bank 读回 `CBAR=0x00010000`
  （XBL 留下的 bypass 形态：`TYPE=1`、其余字段 0），`SCTLR` 读回 `0x1e79471a`（非零复位值），
  `TTBR0` 也可能带 ASID。所以"等于 0"是**永不成立**的判据，只能换成上面的归属信号。
- **CB 73（`NUMCB-1`）是保留位，不是候选**：那是 j716f `J716fSmmuBypass.h:45` 用的"共享 bypass bank"，
  本板 **UFS/显示共享的 bypass bank 就是它**（上面那对 `CBAR=0x00010000` / `SCTLR=0x1e79471a` 正是它的形态）。
  旧的选择器把它当"空闲"收走，等于让 Wi-Fi 私有 bank 与共享 bypass bank 撞在同一个号上 ⇒ 现在显式排除，
  Wi-Fi 私有 bank 落在 **`CB 72`**（`v64` 起实测稳定）。§8.2 "固定取 `NUMCB-1` 当共享 bypass bank"
  的禁令仍然成立：这里是**排除**它，不是占用它。
- **① 按 SMR/S2CR 成对判引用**：Linux 装路由是先写 S2CR 再置 `SMR.VALID`，"S2CR 已指向该 bank 而 SMR 还
  invalid"是正常中间态；只看 `SMR.VALID` 会把这种 bank 当空闲。
- **③ 只看表基址 `[47:12]`**：`[63:48]` 是 ASID（B-1 形态下合法地非零），`[11:6]/[5:0]` 是 CnP/SBZ，
  这两段都不该参与"是否有人在翻译"的判断。
- 不做就绪性协商（`bank_ready` 那套，`J716fSmmuBypass.h:47-60`）——私有 bank 的前提就是它不该被别人写成
  bypass 形态，而"未被引用 + 没开 M + 没有表基址 + 无 stage-2 痕迹"已经是干净的充分判据。
- `candidates` 为空 → 停止（不覆盖任何在用 bank）。`berr=-25` 时日志带尾部 3 个 bank 的
  `CBAR/SCTLR/TTBR0/busy` 原值 ⇒ 一次失败就能判因，不用第二次启动。

### 4.4 CB 映像（写入顺序固定，与 `A650Smmu.cpp:392-445` 逐条一致）

```c
// 1) 表内容先进内存并 cleaned（walk 是 Normal-NC 外共享，见下）
// 2) CB 映像：
CBn+0x10 = 0x00038011;          // TTBCR2: AS=1(bit4), PS=1 → 36 位输出
CBn+0x30 = 0x80802020;          // TTBCR : TG0=4K, T0SZ=32(4 GiB VA), SH0=outer, IRGN0=ORGN0=NC, EPD1=1
                                //   注意 T0SZ 不写死：按 §4.5 的 arena 物理地址取 32 或 28（36-bit 回退时该字为 0x8080201c）
CBn+0x20/0x24 = TTBR0 = (ASID<<48) | root_pa;
CBn+0x28/0x2c = (ASID<<16) / (ASID>>16);   // TTBR1: 不翻译，只放 ASID（镜像 j716f 写法）
CBn+0x38 = 0x0000FF44;          // MAIR0: Attr0=0x44 Normal-NC, Attr1=0xFF Normal-WB-RA-WA
CBn+0x3c = 0;
CBn+0x58 = 0xFFFFFFFF;          // FSR: W1C 粘滞位，先清（不清会读到上一次的"故障"）
CBn+0x00 = 0x00001167;          // SCTLR: M|TRE|AFE|CFRE|CFIE|HUPCF|ASIDPNE，CFCFG=0（不 stall）
barrier
ACTLR(0x04) &= ~(1<<1);         // 清 CPRE（MMU-500 errata 841119/826419）；必须在 SCTLR.M=1 之后
barrier; readback;
CBn+0x618 = 0;                  // CB 局部 TLBIALL
poll CBn+0x7F4 bit0 == 0;       // TLBSTATUS.SACTIVE
```

`ASID` 取一个本文档固定的小整数（建议 `2`；`1` 已被 GPU 用掉，见 `dagu/fact` tb371fc），
只用于日志区分，不与 GPU 的 ASID 语义纠缠（不同 SMMU）。

### 4.5 stage-1 表（B-2 形态）：只映射该映射的

- **几何随 arena 的物理地址走（`v66` 翻案）**：本机 6 GiB 内存 ⇒ 分配器回来的 arena 常落在 4 GiB 之上
  （实测 `0x00013a759000`）。恒等映射（device VA == PA）没法把 >4 GiB 的地址塞进 `T0SZ=32` 的 4 GiB VA 空间，
  所以 `CBn.TTBCR` 不再写死：
  - arena 末地址 ≤ `0x1_0000_0000` ⇒ `T0SZ=32`（4 GiB VA，L1 索引 `VA[31:30]`，4 项），`TTBCR=0x80802020`；
  - 否则 ⇒ `T0SZ=28`（36-bit VA，L1 索引 `VA[35:30]`，64 项），`TTBCR=0x8080201c`（只改 `[5:0]`，其余位不变）。
  36-bit 是 `IDR2.IAS/OAS` 本来就允许的宽度（§1 F5 解码）⇒ 这是用满 IP 能力，不是超范围使用。
- **页表池逐页分配**：不再要求"一整块连续页表"，每张 4 KiB 表单独一次
  `IOBufferMemoryDescriptor::inTaskWithPhysicalMask`。上限 `DAGU_WIFI_PT_POOL_TABLES = 1 + 3×16 = 49` 页
  （1 张 root + 每段最多 1 张 L2 + 2 张 L3；上限由 arena 段数推导，不写死）。在 6 GiB 机器上"连续几十页"
  正是最容易失败的请求，逐页分配把"表放不下"从失败变成常态可满足。
- **arena 先要 8 MiB 连续，失败退 16×512 KiB**：`1 × 8 MiB`（`DAGU_WIFI_DMA_BYTES`）是首选形状；失败则回退
  `16 × 512 KiB` 分段（`DAGU_WIFI_ARENA_SEG_COUNT`，每段 = 一个 BHI 固件段），恒等映射逐段建，
  `T0SZ` 按**所有段的最大末地址**决定。`berr=-26` 的真实原因就在这里：掩码只决定"块能住在哪"，
  6 GiB 机器可能**根本凑不出 8 MiB 连续**。
- **掩码先窄后宽**：首次尝试 `DAGU_WIFI_DMA_MASK_4GIB`（`0xFFFFF000`），拿不到把第 0 段放宽到
  `DAGU_WIFI_DMA_MASK_36BIT`（`0xFFFFFFF000`）；HAL 回来的物理地址**再验一次**是否落在掩码内、
  `getPhysicalSegment` 的长度是否覆盖请求（防"分配器忽略掩码"变成一张声称够得着的映射）。
  一行日志说清：`arena=0x…/0x… segs=<n> t0sz=<n> alloc=<which> atries=<n>`。
- 格式：AArch64 VMSA 4 KiB，3 级；L1 描述符 = 1 GiB block，L2 = 2 MiB block，L3 = 4 KiB page。
  叶子标志 `pa | 0xE03`（`valid|page|AF|SH=outer|AttrIndx=0`；AP 字段沿用 j716f/A650 实机取值；
  `A650SmmuPageTable.h:30-80` + tb371fc 实机）。
- **映射集合（白名单，其余一律不映射）**：
  1. arena（上面那 1 段或 16 段；`cleanInv` 到一致性点之后才交给设备）；
  2. Phase C 的固件常驻段就在同一 arena 内切（`amss20.bin` 512 KiB/段），不另开映射。
- **不映射**：BAR0、PCIe CFG、DBI、PARF（那些是 CPU→设备方向，不经过 SMMU 的 stage-1 输入口），
  以及任何 DDR 其它区域。越界即 context fault，`FSR/FAR` 可读、`CBFRSYNRA` 给出 SID `0x1c01`
  （`arm-smmu-regs.h:146-148`）。
- 复用 `package/drivers/Adreno650/smmu/A650SmmuPageTable.{h,cpp}` 的叶子/表构造（同板已验证），
  新增一个 "identity map this PA range（带 T0SZ）" 的入口，而不是另写一套页表代码。

### 4.6 流路由（SMR / S2CR）

| 寄存器 | 值 | 依据 |
|---|---|---|
| `S2CR(slot)` | `(TYPE=0 <<16) \| (SHCFG_NSH=3 <<8) \| bank` | `arm-smmu-regs.h:123-135`；`EXIDS=0` ⇒ 不置 bit10 |
| `SMR(slot)` | `0x80000000 \| 0x1C01`（mask=0，精确匹配） | `arm-smmu-regs.h:110-117` |

- **先写 S2CR，再写 SMR**（`J716fSmmuBypass.h:78-80`）：SMR.VALID 一置位，这条流立刻按 S2CR 生效；
  反序会让 SID 短暂命中一个 cbndx=0 的错误上下文。
- 两条都写后**逐条读回**（`S2CR==bank`、`SMR==0x80001C01`），不等则退回（清 SMR → 清 S2CR）。
- 之后：`GR0+0x68 (TLBIALLNSNH) = 0`，poll `GR0+0x74 bit0 == 0`。
  用直接寄存器而不是命令队列——**本 SMMU 的 CMDQ 归固件所有**，从 XNU 往队列里塞 CMD_SYNC
  可能把 UFS 的翻译一起卡住（禁止清单 §8.2）。
- 若 SMR 读回为 0（GPU 上遇到过同一现象，`smmu-programming.md §12` 记为未定性）：
  按 §8.3 的兜底——halt `anoc_1_pcie_tbu@151a1000`（`TBU+0x0 bit16`，ack `TBU+0x20 bit1`，
  `smmu-programming.md §6`）→ 重写 → 读回 → unhalt。**halt 之后必须 unhalt**，否则 PCIe 段整体不翻译。

---

## 5. BAR0：`0x61000004` / 16 MiB

lead 给定的分配是 `BAR0 = 0x61000004`、16 MiB。按 PCI BAR 编码解读（`bit2=1` ⇒ 64-bit memory BAR，
`bit3=0` ⇒ 非预取）：

| 项 | 值 |
|---|---|
| 基址 | `0x61000000`（16 MiB 自然对齐：`0x61000000 / 0x01000000 = 0x61`） |
| 窗口 | `0x61000000 .. 0x61FFFFFF`，落在 MEM 窗口 `0x60300000 + 0x03D00000`（`fdt.dts:10805`）内 |
| 写回 config `0x10` | `0x61000004`（基址 + 原有低 4 位标志）；若 sizing 显示是 32-bit BAR，则写 `0x61000000 \| flags` |
| config `0x14` | `0`（64-bit BAR 的高半；32-bit 时不写） |
| 实测 `barSize` | **`0x00100000`（1 MiB）**——`v67`/`v68` sizing 读回；16 MiB 是**预留**，§7 的越界判据一律用这个数 |

**步骤（顺序即安全性）**：

1. `size_probe`：暂存 config `0x10/0x14`，写 `0xFFFFFFFF` 读回 mask，恢复原值，算 `barSize = ~(mask & ~0xF) + 1`
   —— 与 `J716fWcnProbe.cpp:1504-1516` 同一手法。`barSize` 决定实际可解码窗口；
   16 MiB 是**预留**（预留 ≥ 实际实现即合法）。
2. 写 `0x10/0x14`，读回必须等于写入值。
3. **只置 `COMMAND.MEM_SPACE(bit1)`**，此时 CPU 已能读 BAR0，设备**仍不能 DMA**。
4. iATU outbound region 1（memory 型）：`LOWER_BASE=0x61000000`、`UPPER_BASE=0`、
   `LOWER_LIMIT=0x61FFFFFF`、`UPPER_LIMIT=0`、`LOWER_TARGET=0x61000000`、`CR1=0`、`CR2=ENABLE`，
   读回 `CR2.bit31`（`J716fWcnProbe.cpp:1497-1512`；`DaguWifiBoard.h:355-377` 已有偏移常量）。
5. DBI `MEM_BASE_LIMIT(0x20)` 更新为 `(limit & 0xFFF00000) | ((base >> 16) & 0xFFF0)`
   （`J716fWcnProbe.cpp:1515-1517`），使 RC 的 memory window 覆盖 BAR0。
6. 映射 16 MiB（write-combine，`kIOMapWriteCombineCache`，与 GPU 的 GMU 窗口同一选择）。
7. `COMMAND.BUS_MASTER(bit2)` **留到 Phase C**，且必须在 §4 的 SMR/S2CR 读回通过之后。
   j716f 是一次写 `0x6`（`J716fWcnProbe.cpp:1518`）——这正是红线禁止的顺序。

**恢复钩子**：QCA6390 在 SBL→AMSS 转换时会自己复位 PCIe core，BAR0/COMMAND 会掉回 0
（`J716fWcnProbe.cpp:1962-1972` 的 recovery）。Phase B 结束时（以及 Phase C 每个阶段边界）
都要复核 `cfg[0x10]==0x61000004` 与 `cfg[0x04]&6==6`，不符则按上面 2/3/7 重写。

---

## 6. MSI

### 6.1 事实

```dts
pcie0_msi: qcom,pcie0_msi@17a10040 {
    compatible = "qcom,pci-msi"; msi-controller;
    reg = <0x17a10040 0x00>;                       // 写这个地址即触发
    interrupt-parent = <0x01>;                     // GIC
    interrupts = <0x00 0x300 0x01 ... 0x00 0x31f 0x01>;   // 32 条 SPI 768..799，边沿
};                                                  // fdt.dts:10880-10887
```

- 32 个向量 ⇒ DT SPI `0x300..0x31F`（= 768..799，GIC INTID 800..831）。
- 厂商语义：MSI 消息 `address = 门铃地址（0x17A10040）`，`data = 向量号`
  （`pci-msm-msi.c:196-201` 组 `address_lo/hi`，`:200` 用 `irqd_to_hwirq(parent_data)` 作 data；
  `:359` 的门铃地址来自 DT/平台数据）。
- `pcie0` 的 `msi-parent = <0x167>` 正指向该控制器（`fdt.dts:10809`）。

### 6.2 Phase B 的 MSI 决定

Phase B **不把 MSI 指向门铃**，而是指向自己的 4 KiB sink 页（`J716fWcnProbe.cpp:1715-1739`）：

| 动作 | 值 |
|---|---|
| 遍历 capability（从 config `0x34` 开始，`guard<48`） | 找 id `0x05`（MSI）、`0x10`（PCIe） |
| MSI `Message Address` | sink 页 PA → `cap+4`（低 32 位）；64-bit cap 则 `cap+8` 写高半 |
| MSI `Message Data` | `0` → `cap+0xC`（64-bit cap）/ `cap+8`（32-bit cap） |
| `Message Control` | `MME=2`（4 向量，MHI 向量 0..2 够用）+ `MSI Enable(bit0)`；`(w & 0xFFFF) \| ((((w>>16) & ~0x70) \| 0x20 \| 1) << 16)` |
| PCIe `Link Control`（cap+`0x10`） | `lc &= ~3`（关 ASPM L0s/L1，MHI 下载期间必须） |

理由：XNU 侧目前没有 "MSI → GIC SPI" 的绑定，也没有能接收 0x300..0x31F 的 handler。
把 MSI 打到一处普通内存，`mhi` 侧照样能确认"向量真的发出去了"（poll sink 首个 dword），
而不会出现"中断进来了但没人认领"的新故障面。**Phase C** 才把 `address=0x17A10040 / data=向量`
接上，届时需要：注册该 SPI 的 handler + 明确 `CBFRSYNRA` 之外的错误路径。
这一条写进 Phase C 的进门条件，不写进 Phase B。

**`v68` 收尾（sink 页从哪来）**：这 4 KiB 不再单独 `IOBufferMemoryDescriptor` 分配，而是从 §4.5 已经建好 stage-1
恒等映射的 arena 里切一片出来。两个约束一次满足：

- **零分配失败**：6 GiB 机器上再要一块独立 4 KiB 不必然成功；从已到手的 arena 里切则永不失败，也不新增失败分支。
- **SMMU stage-1 覆盖**：MSI 的 `Message Address` 写的是**物理地址**，而完成这笔写的是 endpoint 在 stream `0x1c01` 上发出的
  DMA——它同样要过私有 stage-1。arena 那片本来就在表里，sink 跟着被覆盖；独立分配则必须**额外**加一条映射，
  漏了就是"MSI 打出去、SMMU abort"这类没人认领的故障面。

同时**确认但不动**GIC 侧：`pcie0_msi` 的 32 条 SPI 在 Phase B 里保持未映射（不 enable、
不 ack），避免出现"设备发了边沿中断、GIC 挂着没人清"的挂死。

---

## 7. MHI 寄存器首读判据

BAR0 映射后、`BUS_MASTER` 之前，只读这一段（全部为 BAR0 相对偏移，F8）：

| 偏移 | 名字 | 判据（上界 = **映射到的 `barsz`**，不是 `MHIREGLEN`） | 期望（QCA6390，`v67`/`v68` 实测） |
|---|---|---|---|
| `0x00` | `MHIREGLEN` | `0x100 ≤ v ≤ 0x200000`、4 B 对齐；且 `v ≤ barsz`（**MHI 块自身长度**，不是 BAR 长度） | **`0x100`** |
| `0x08` | `MHIVER` | 记录；不参与判定（本树无解码表） | — |
| `0x10` | `MHICFG` | `NCH[7:0] ≤ 128`、`NER[23:16] ≤ 8`、`NHWCH[15:8] ≤ NCH` | **`0x00800080`**：`NCH=128`、`NHWCH=0`、`NER=0`、`NHWER=0` |
| `0x18` | `CHDBOFF` | `< barsz` 且 4 B 对齐（排在 MHI 块**之后**，不在 `MHIREGLEN` 之内） | **`0x300`** |
| `0x20` | `ERDBOFF` | 同上 | **`0x700`** |
| `0x28` | `BHIOFF` | `0x100 ≤ v`、`v + 0x34 ≤ barsz`、`v & 3 == 0` | **`0x100`**（紧跟 `MHIREGLEN`，与它相等是**构造如此**） |
| `0x2C` | `BHIEOFF` | `0x100 ≤ v`、`v + 0x7C ≤ barsz`、`v & 3 == 0` | **`0x224`**（F9） |
| `0x38` | `MHICTRL` | 记录（`RESET(bit1)` 应为 0） | 0 |
| `0x48` | `MHISTATUS` | **不为 `0xFFFFFFFF`**（否则链路已死，`J716fWcnProbe.cpp:1962`）；`MHISTATE[15:8]` 记录 | PBL: `READY=0`、`MHISTATE=0` |
| `BHIOFF+0x00` | `BHI_VER_MINOR` | 不参与判定，记录 | `bv=0x00020001` ⇒ **minor 2** |
| `BHIOFF+0x04` | `BHI_VER_MAJOR` | `≠ 0xFFFFFFFF` 且 `≤ 0xFF`；两个 version 都非全 F 才算"BHI 活着" | **major 1**（首读价值就在这里：区分"BAR0 空洞"与"MHI 已死"） |
| `BHIOFF+0x28` | `BHI_EXECENV` | 记录 EE：`0`=PBL、`1`=SBL、`2`=AMSS（`J716fMhiBoot.h:52-61`） | **0（PBL）** |
| `BHIOFF+0x2C` | `BHI_STATUS` | `>>30`：`0`=RESET、`2`=SUCCESS、`3`=ERROR；PBL 首读应为 0 | 0 |
| `BHIOFF+0x30` | `BHI_ERRCODE` | `BHI_STATUS==ERROR(3)` 时才读 | — |

> **上界是"映射到的 BAR 长度"，不是 `MHIREGLEN`**（`v67` 真机翻案；本文旧版把两者混为一谈）。
> `MHIREGLEN`（`0x00`）只描述 MHI 寄存器块**自身**的长度，QCA6390 报 `0x100`；通道/事件环与 BHI 块全都排在这块
> **之后**、同一个 BAR0 之内。所以 `BHIOFF=0x100` 与 `REGLEN` 相等是**正常**的，`BHIEOFF=0x224` 更是直接越过 `REGLEN`。
> 旧判据把"还在 `MHIREGLEN` 里"当上界 ⇒ `v67 bstg=8 berr=-31`：layout 早退发生在 BHI 块被读之前，
> 于是 `bv=0x00000000 ee=0`，看上去像"BAR0 空洞"，其实是判据自己把芯片的正确布局拒了。
> 正确姿势（两份参考实现一致）：`REGLEN` 只用来确认"这是一个真的块"，每个派生偏移按**映射字节数**判断
> `offset + 该子块长度 ≤ barsz`——`J716fWcnProbe.cpp:1529` 用 `mapBytes - 0x40`，厂商内核用 `mhi_cntrl->len`
> （= `pci_resource_len`，`mhi_qcom.c:127`；`mhi_pm.c:969-1000`、`mhi_init.c:1784` 同义）。
> 这也是"不越界摸到 BAR0 后面的空洞"的真正保障：一枚偏移只有在 `offset + 子块 ≤ 映射字节数` 时才可信。

**首读协议**（写成代码就是 `DaguWifiPhaseA.cpp` 的同款 hal 风格）：

1. 纯读、固定顺序、逐条落 `DaguWifiPhaseBResult`（不接受"读到一半就判失败"）。
2. 任一判据失败：**不写 MHI 任何寄存器**，按 §8.1 回滚。跳过 `REGLEN` 直接读 `BHIOFF` 是
   最容易犯的错——`BHIOFF` 可能是垃圾值，越界读会摸到 BAR0 后面的空洞。
3. 全部通过才允许进入 Phase C 的第一步（`MHICTRL.RESET` 脉冲，`J716fWcnProbe.cpp:1710`）。
4. 判定式与容器形式与 `J716fMhiBoot.c:12-31` 对齐（`reglen`/`bhi`/`bhie` 三条范围检查 +
   4 B 对齐），因为那是已经在同芯片上跑通的实现；我们只是把"读"与"写"拆开。

### 7.1 `v67`/`v68` 真机实测（`wifi.b` 的 `bstg` / `bmhi` / `bctx` 行）

| 字段 | 实测 | 说明 |
|---|---|---|
| `bar0` | `0x61000004` | `bit2=1` ⇒ 64-bit memory BAR（§5） |
| `barsz` | `0x00100000`（**1 MiB**） | sizing 读回；**所有越界判据都用这个数**，16 MiB 仍是合法预留 |
| `reglen` | `0x100` | 只说明 MHI 块长度 |
| `bhioff` | `0x100` | = `reglen`，正常 |
| `bhieoff` | `0x224` | F9 坐实，同时证明"越过 `reglen` 仍合法" |
| `chdboff` | `0x300` | 通道门铃环 |
| `erdboff` | `0x700` | 事件环 |
| `mhicfg` | `0x00800080` | 位域（`mhi_internal.h:13-63`）：`NCH=128`、`NHWCH=0`、`NER=0`、`NHWER=0`——PBL 阶段事件环尚未分配 |
| `bv` | `0x00020001` | `(MINOR<<16) \| MAJOR` ⇒ **min 2 / maj 1**；非全 F ⇒ BHI 活着 |
| `ee` | `0` | **PBL** ⇒ "首读"前提成立（没有别人偷偷加载过固件） |
| `gfsr` | `0` | 退出后复核仍为 0（无 global fault） |
| `sctlr` | `0x00000167` | 私有 bank 映像后回读；写入 `0x1167`，回读丢了 `ASIDPNE(bit12)`，已计入 `tol` |
| `ttbcr2` | `0x00038071` | 回读；写入 `0x00038011`，回读多出 `TBI0/TBI1(bit6:5)`（int-008），已计入 `tol` |
| `tol` | `0x00001060` | **被容忍的回读差异并集**：`0x1000`=`SCTLR.ASIDPNE`、`0x60`=`TTBCR2.TBI`；它不是 TLB 参数 |

---

## 8. 顺序、回滚、禁止清单

### 8.1 失败即回滚（每一步都要能回到"bootloader 刚交给我们"的状态）

```
unroute:  SMR(slot)=0 → S2CR(slot)=0 → TLBIALLNSNH + GSYNC
unbar:    cfg[0x10]=0, cfg[0x14]=0, cfg[0x04] &= ~(MEM_SPACE|BUS_MASTER)
unatu:    ATU region1 CR2=0
unpin:    PERST# low → 1 ms → WLAN_EN low（Phase A 的复位路径原样复用）
unmap:    所有窗口
```

关键点：**先拆流路由，再降 PERST#**。反序会让 endpoint 在"路由已拆"的窗口里继续 master，
正好是 §3 那条链的形状。

### 8.2 禁止清单（与 UFS 共存的第一原则）

| 禁止 | 原因 |
|---|---|
| 写 `GR0+0x00 sCR0` | SMMU 正在为 UFS 服务（`CLIENTPD=0`）；动它等于全局停机 |
| 写命令队列（`CMDQ_BASE/CONS/PROD`） | 归固件所有；塞 CMD_SYNC 可能卡住 UFS 的翻译 |
| 改写已有 `SMR/S2CR` 条目 | UFS/USB 在用；只填**空白**槽 |
| 覆盖处于 `busy` 的 bank（§4.3 的六项归属信号任一命中） | 同上；**`CBAR/SCTLR` 非零在本 IP 是上电常态**（`0x00010000` / `0x1e79471a`），不是"脏"的标志 |
| 把 BDF→SID 表当成可以"只补自己那一项"的对象 | `v64` 实测上电 256 槽全是残值，必须整表清零后写自己那项（§2.2 的五步顺序），且只许动本 RC 的 PARF |
| 固定取 `NUMCB-1` 当共享 bypass bank | 红线本体（§3） |
| 用 `S2CR.TYPE=BYPASS` | 本 IP 读回 FAULT（F2） |
| 先置 `BUS_MASTER` 再配 SMMU | 20 s 复位（F3） |
| halt `anoc_1_pcie_tbu` 后忘记 unhalt | PCIe 段整体停止翻译 |
| 把 MSI 指到 `0x17A10040` 却没人处理 SPI | 边沿中断悬空（§6.2） |

### 8.3 兜底：SMR 读回 0

GPU 上遇到过"清 `CACHE_LOCK` 后写 SMR 仍读回 0"（`smmu-programming.md §12`，未定性）。
Phase B 的处理：halt `anoc_1_pcie_tbu@151a1000`（`TBU+0x0 bit16`，ack `TBU+0x20 bit1`，
超时 100 ms）→ 重写 SMR → 读回 → unhalt → 再读回。
仍失败则判定"SMMU 不可写"，退出（endpoint 未 master，安全）。

---

## 9. 代码落点与验证

| 东西 | 落点 | 说明 |
|---|---|---|
| Phase B 常量（SMMU 窗口/偏移、CB 值、SID、BAR0、MSI cap、MHI 偏移） | `package/drivers/Wifi/DaguWifiBoard.h` | 与现有 Phase A 常量同风格；`SMMU` 与 `MHI` 分两节 |
| 决策层（bank 选取、SMR/S2CR 编码、MHI 首读判定） | `package/drivers/Wifi/DaguWifiCore.h` | 纯函数，无 MMIO，host 可测 |
| 序列层 | `package/drivers/Wifi/DaguWifiPhaseB.cpp`（新 TU）+ hal 扩 `map/read/write` 之外的 `cleanInv` | `DaguWifiHal` 现有 6 个函数指针不够，需加 `flush` |
| 构建 | `scripts/dagu/dagu-wifi.py`（已建，`build/dagu-wifi/libDaguWifi.a`）→ `SOURCES` 加 `DaguWifiPhaseB.cpp` | 现有门禁：`__mod_init_func`=0、无 `__GLOBAL__sub_I_*`、三个入口符号为 `T`、不 import `_kprintf/_IOLog` |
| host 测试 | `package/drivers/Wifi/tests/wifi_host_tests.cpp` | 加：bank 选取（全零/被引用/越界）、SMR/S2CR 编码、MHI 首读判据表（含 `0xFFFFFFFF` 全失败路径）、BAR0 sizing 的 64/32 位分支、回滚顺序 |
| 板上首验 | `dagu-wifi=1` + `wifi.probe` → `wifi.b` | 一次只加一个门：先 B-1（SCTLR.M=0 直通）确认 MHI 首读值，再切 B-2（恒等表） |

Phase B 的"成功"定义要写死成可判定的：**`wifi.b` 打印出 `REGLEN/BHI_VER/EXECENV=0(PBL)/SMR/S2CR 读回/BDF→SID 读回` 六项，
且 `sGFSR==0`、`GFSR` 在退出后仍为 0**。这六项齐了才允许进 Phase C。

---

## 10. 未决（按重要性）

| # | 未决 | 怎么解 |
|---|---|---|
| 1 | apps-smmu 的 IDR 三值、`NUMCB=74`、`sACR.CACHE_LOCK`、`sCR0` 现值全是 XBL 字符串/同族样本，**未在本板 runtime 读回** | Phase B 首读（§4.2），一次 dump 全部坐实 |
| 2 | `BHIOFF` 实测值、`BHI_VER` 正常范围 | **已坐实**（`v67`/`v68`，§7.1）：`bhioff=0x100`、`bhieoff=0x224`、`bv=0x00020001`（min 2 / maj 1） |
| 3 | SMR 写回 0 的真因（GPU 上未定性） | §8.3 兜底先绕，现象按 `SMR 读回` 字段上报 |
| 4 | BAR0 实际实现大小 | **已坐实**（`v67`/`v68`，§7.1）：`barsz=0x00100000`（1 MiB）；16 MiB 只是预留 |
| 5 | `0x61000004` 的 `bit2` 是否真为 64-bit BAR | sizing 读回 mask 的 `bit2` |
| 6 | PCIe TBU halt 是否必需、halt 期间 UFS 是否受影响 | §8.3 只在兜底路径用；app 段与 UFS 段不同 TBU，风险低但需实测确认 |
| 7 | MSI 门铃语义（`data` 是否就是向量号、SPI 是否 = `0x300 + 向量`） | Phase C 前用 sink 页 + 手动写门铃交叉验证 |

---

### 附：本文引用的行号

- 参考实现：`refs/other/SM8150_UniXNU-j716f-Denis0x00/package/wireless/J716fWcnProbe.cpp:1497-1531,1553-1560,1682-1690,1710,1715-1739,1868-1885,1924-1936,1942-1946,1962-1975`；
  `package/input/J716fSmmuBypass.h:5-7,30-45,67-85`；`package/wireless/J716fMhiBoot.h:13-30,52-61`；`J716fMhiBoot.c:12-31,95-150`
- 本板 DT：`.cache/device-dump-20261201/fdt.dts:10797-10853,10855-10877,10880-10887,11848-11851,11963-11967`
- 厂商内核：`refs/dagu/Xiaomi_Kernel_OpenSource/drivers/iommu/arm-smmu-regs.h:27-160`；
  `drivers/bus/mhi/core/mhi_internal.h:13-63,169-190`；
  `drivers/pci/controller/pci-msm.c:75,4148-4153,4853-4915`；`drivers/pci/controller/pci-msm-msi.c:196-201,359-361`
- 本仓既有：`package/drivers/Wifi/DaguWifiBoard.h`、`package/drivers/Wifi/DaguWifiPhaseA.{h,cpp}`、`package/drivers/Wifi/DaguWifiCore.h`；
  `package/drivers/Adreno650/smmu/A650Smmu.cpp:392-445`、`A650SmmuPageTable.h:30-80`；
  `_work/modules/gpu/hardware/smmu-programming.md §2/§3.2/§6/§12`、`smmu-initcontext.md §VMID/CBAR/CBA2R`；
  `_work/modules/gpu/evidence/reverse/2026-12-01-secure-images.md:11,44-48`
