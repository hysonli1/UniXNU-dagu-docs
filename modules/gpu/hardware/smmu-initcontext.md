# SMMU InitContext 静态设计（2026-12-01）

目标：把已确认的页表/流表/寄存器编码整理成 `A650Smmu::InitContext` 的实现规格；
在 IAS/OAS 未确认前不写硬件。

## VTCR（CBn + 0x30）构造（vendor `io-pgtable-arm.c:1273-1310`）

```c
reg = RES1(bit31)
    | SH_IS(3) << 12
    | RGN_WBWA(1) << 10     // ORGN0
    | RGN_WBWA(1) << 8      // IRGN0
    | TG0_4K(0) << 14
    | (PS(oas) << 16)
    | ((64 - ias) << 0)     // T0SZ
    | ((~sl & 3) << 6);     // SL0
```

- 4K granule + 3 levels：`sl = START_LVL + 1`；
  `START_LVL = MAX_LEVELS(4) - levels(3) = 1`，所以 `sl = 2`；
  `~sl & 3 = 1`，`SL0 = 1`（bit6=1）。
- `ias`/`oas` 来自 **ID2**（不是 ID1）：
  `ias = arm_smmu_id_size_to_bits((id2 >> 0) & 0xf)`，
  `oas = arm_smmu_id_size_to_bits((id2 >> 4) & 0xf)`；
  映射 0→32、1→36、2→40、3→42、4→44、5→48。
- `PS` 编码：32=0、36=1、40=2、42=3、44=4、48=5（`io-pgtable-arm.c:160-170`）。

示例（ID2=0x22 → ias=40、oas=40）：
`0x80000000 | 0x3000 | 0x400 | 0x100 | 0x20000 | 0x18 | 0x40 = 0x80023558`。
已实现为 host 可测的 `A650Smmu::VtcrFromId2()`，测试值：
- ID2=0x22 → `0x80023558`
- ID2=0x00（32/32 位）→ `0x80003560`

## VMID / CBAR / CBA2R

- `CBAR(n)`：GR1 + `0x0 + n*4`；bit0-7 `VMID`，bit8-9 `S1_BPSHCFG=NSH`，
  bit12-15 `S1_MEMATTR=WB`，bit16-17 `TYPE=0`（S2_TRANS）。
- `CBA2R(n)`：GR1 + `0x800 + n*4`；bit0 `RW64`，bit16-31 `VMID`。
- VMID 规则已确认：`ARM_SMMU_CB_VMID = cavium_id_base + cbndx + 1`
  （vendor `arm-smmu.c:354`）；非 Cavium 时 `cavium_id_base=0`，CB0 → **VMID=1**。
  CBA2R 仅在 VMID16 特性时写 VMID；本 SMMU 用 8 位 VMID（CBAR bits0-7）。

## SMR/S2CR（已确认）

- SMR 偏移 `0x800 + n*4`；`SMR = id | mask<<16`；非 EXIDS 时加 `SMR_VALID(bit31)`；
- S2CR 偏移 `0xC00 + n*4`；`S2CR = type<<16 | cbndx | SHCFG_NSH<<8`；
  EXIDS 且 SMR valid 时加 `S2CR_EXIDVALID(bit10)`；
- `mask=0x401` 合法（15 位字段）；
- 所有写入必须在 `A650Smmu::Start()` 清 `sACR.CACHE_LOCK` 之后。

## 实现顺序

1. `Start()`：清 CACHE_LOCK、写 sCR0（已完成）；
2. `Map()`：页表 `RootPa()`（已完成编码器）；
3. `InitContext()`：
   - 读 ID1，解出 ias/oas → 计算 VTCR；
   - 写 SMR/S2CR（SID 0/2/4/5，CB0）；
   - 写 CBAR/CBA2R（VMID=0，待确认）；
   - 写 CB0 TTBR0=RootPa、TTBCR=VTCR、MAIR0/1、SCTLR.M=1；
4. 以上全部可在 host mock 断言寄存器序，无需上机。

## 实现状态（2026-12-01）

`A650Smmu::InitContext` 已实现：

1. 要求 `Start()` 已清 CACHE_LOCK 且 `Map()` 已建立页表；
2. 读 ID0/ID2，`VtcrFromId2()` 得 VTBCR；
3. SMR/S2CR：SID 0/2/4/5 → CB0，mask 0x401/0x400，按 EXIDS 决定 VALID/EXIDVALID；
4. CBAR = VMID(1)，CBA2R = RW64；
5. CB0：TTBCR、TTBR0(64 位分两次写)、SCTLR=M|CFCFG|CFIE|CFRE|AFE|TRE|SHCFG_NSH；
6. host 断言 SMR/S2CR/CBAR/TTBCR/SCTLR；kernel build 通过；未上机。

## 仍开放

- SCTLR 的 coherent 分支（`of_dma_is_coherent`）未在 XNU 侧实现；
- `SMR_VALID`/EXIDS 以 ID0 bit8 运行时判定（host 测试 ID0=0 走非 EXIDS 分支）。
