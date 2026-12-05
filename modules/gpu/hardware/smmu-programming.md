# GPU SMMU 静态事实（2026-12-01）

来源限制：只使用 DTS、vendor `vmlinux.elf` 反汇编、开源 kernel 源码；不使用旧 framework 代码。

## 1. 硬件窗口（DTS，✅）

设备节点：`kgsl-smmu@3da0000`，`compatible="qcom,qsmmu-v500"`

```
reg = <0x3da0000 0x10000 0x3dc2000 0x20>
reg-names = "base", "tcu-base"
qcom,skip-init
qcom,use-3-lvl-tables
qcom,no-dynamic-asid
#iommu-cells = <2>              → (sid, mask)
qcom,actlr = <0x00 0x401 0x32b
              0x02 0x400 0x32b
              0x04 0x400 0x32b
              0x05 0x400 0x32b
              0x07 0x400 0x32b>
```

TBU 子节点：

```
gfx_0_tbu@3dc5000: reg=<0x3dc5000 0x1000 0x3dc2200 0x08>; stream-id-range=<0x0 0x400>
gfx_1_tbu@3dc9000: reg=<0x3dc9000 0x1000 0x3dc2208 0x08>; stream-id-range=<0x400 0x400>
```

中断：SMMU `0x2a0 0x2a1 0x2a6..0x2ad`（DTS）。

## 2. 寄存器布局（DTS ↔ 反汇编 ↔ 开源源码，✅）

| 事实 | 值 | 证据 |
|---|---|---|
| GR0 base | `0x3da0000` | DTS |
| GR1 base | `base + 0x1000` | `arm-smmu.c`：`ARM_SMMU_GR1 = base + (1<<pgshift)` |
| CB base | `base + 0x8000` | `arm-smmu.c`：`cb_base = base + size/2`，size=0x10000 |
| CBn | `cb_base + n*0x1000` | `ARM_SMMU_CB()` |
| sACR | `GR0 + 0x10` | 开源 regs + 反汇编 `qsmmuv500_arch_init` |
| sACR.CACHE_LOCK | bit 26 (`0x04000000`) | 反汇编：`and w9,w9,0xfbffffff` |
| TCU HW version | `tcu_base + 0x18` | 反汇编 `qsmmuv500_arch_init`：`ldr w8,[tcu_base+0x18]` |
| CBn ACTLR | `CBn + 0x4` | 反汇编 `qsmmuv500_init_cb`：`str w9,[base + (cbndx<<pgshift) + 4]` |
| TBU halt 寄存器 | `TBU + 0x0`；halt ack `TBU + 0x20` | 开源 `arm-smmu.c` 宏 `DEBUG_SID_HALT_REG=0/DEBUG_SR_HALT_ACK_REG=0x20` |

## 3. 驱动实际执行序列（vendor vmlinux 反汇编，✅）

### 3.1 `arm_smmu_device_dt_probe`

1. `platform_get_resource(0)` → base；`cb_base = base + size/2`；
2. `arm_smmu_init_power_resources` → `arm_smmu_power_on`；
3. `arm_smmu_device_cfg_probe`（读 ID0/ID1/ID2 等）；
4. `arm_smmu_handoff_cbs`（只读 SMR/S2CR，接管已有 handoff CB）；
5. `arm_smmu_parse_impl_def_registers`；
6. 若未设置 `qcom,skip-init`：`arm_smmu_device_reset`；
7. `arm_smmu_device_dt_probe` 内对 `ARM_SMMU_OPT_STATIC_CB` 分支调用
   `scm_restore_sec_cfg(sec_id, 0, &ret)`（反汇编 0xffffff80087363f0 附近：
   `ldrb w9,[smmu,0x34]; tbz w9,6,...; ...; bl scm_restore_sec_cfg`）。

### 3.2 `qsmmuv500_arch_init`

反汇编 `0xffffff8008730400`：

1. 映射 `"tcu-base"` 资源，存到 archdata+0x10；
   读 `tcu_base+0x18`（TCU HW version）存 archdata+0x18；
2. 解析 `"qcom,actlr"` 属性，按 **3 个 u32 一组**（sid, mask, actlr）存表；
3. 若 `smmu->options & (1<<6)`（STATIC_CB）→ **直接返回**，不写 sACR、不 populate TBU；
4. 否则：读 `GR0+0x10`（sACR），清 bit26（CACHE_LOCK），写回，再读；
   若 bit26 仍为 1 → `printk` 并 `brk #0x800`（WARN/BUG）；
5. `of_platform_populate()` 创建 TBU 子设备；
6. `device_for_each_child()` 调用 `qsmmuv500_tbu_register` 把 TBU 挂到 SMMU 的 TBU 列表；
   子 TBU 驱动没 probe 成功则返回 `-EPROBE_DEFER`。

### 3.3 `qsmmuv500_init_cb`

反汇编 `0xffffff8008730c18`：

- 若 iommudata 带 actlr 标志：
  `smmu->base + (cfg->cbndx << smmu->pgshift) + 4 = iommudata->actlr`；
- 即 **ACTLR 写入 CBn+0x4**，随后调用 `cfg->ops->init_context_bank` 的下一段。

### 3.4 `qsmmuv500_tbu_probe`

反汇编 `0xffffff8008737968`：

1. 映射 `"base"`（TBU 寄存器）与 `"status-reg"`（0x3dc2200/0x3dc2208）；
2. 读取 `"qcom,stream-id-range"`（必须 2 个 u32）；
3. 申请/映射中断；
4. `qsmmuv500_tbu_register` 把 TBU 加入 SMMU 列表；TBU 驱动缺失 → `-EPROBE_DEFER`。

### 3.5 `arm_smmu_device_reset`（非 skip-init 才执行）

开源源码 + 反汇编一致：

1. 清 `GR0_NS + sGFSR`（若 secure-cfg-access，GR0_NS = base+0x400）；
2. 若 `!skip-init`：对 `num_mapping_groups` 写默认 SMR/S2CR，并 `arm_smmu_context_bank_reset`；
3. 写 `TLBIALLH`、`TLBIALLNSNH`；
4. 读 `GR0_NS + sCR0`，置 GFRE/GFIE/GCFGFRE/GCFGFIE、VMIDPNE、PTM，
   清 CLIENTPD、FB、BSU，按 `disable_bypass` 设 USFCFG；
5. 只有 `smmu->features` 需要时才写 VMID16/EXIDENABLE 等。

结论：`qcom,skip-init` 的 GPU SMMU 上，Linux **不重置** SMR/S2CR/CB；
sACR 的 CACHE_LOCK 清位是 arch_init 做的（非 static_cb 路径）。

## 4. 流表（DTS，✅）

| 设备 | SID | mask | ACTLR |
|---|---|---|---|
| gfx3d_user | 0x00 | 0x401 | 0x32b |
| gfx3d_secure | 0x02 | 0x400 | 0x32b |
| gmu_user | 0x04 | 0x400 | 0x32b |
| gmu_kernel | 0x05 | 0x400 | 0x32b |
| (actlr 第 5 项) | 0x07 | 0x400 | 0x32b |

`#iommu-cells=<2>` → `arm_smmu_of_xlate`：
`fwid = sid | (mask << SMR_MASK_SHIFT)`（开源源码 + 反汇编一致）。

## 5. 待静态补齐

- `qsmmuv500_tbu_halt` 的具体寄存器写序列（符号未单独导出，需在 `qsmmuv500_iova_to_phys_hard` 调用链内反汇编）；
- `arm_smmu_context_bank_reset` 的完整 CB 写序列（源码有，二进制待逐条对照）；
- ACTLR 0x32b 的位定义（vendor 头文件宏未导出，需从 TBU 寄存器写指令反推）；
- secure/NS 可见性：静态只能确认 `secure_context_map` 仅对 static_cb 生效；本 SMMU 无 `qcom,enable-static-cb`，因此不进入 static secure 分支。

## 6. TBU halt 寄存器序列（vendor 反汇编，✅）

来源：`vmlinux.elf`，`qsmmuv500_iova_to_phys_hard` 反汇编
（`0xffffff8008730638` 起）：

| 步骤 | 指令/寄存器 | 含义 |
|---|---|---|
| TBU base | `ldr x19,[tbu+0x20]` | TBU 寄存器基址 |
| halt 置位 | `ldr w9,[x19]; orr w10,w9,#0x10000; str w10,[x19]` | `TBU+0x0` bit16 = SID halt |
| halt ack | `add x23,x19,#0x20`；`ldr w8,[x23]`；`tbnz w8,#1` | `TBU+0x20` bit1 = halt ack（1 表示完成） |
| 超时 | `mov w8,#0x86a0; movk w8,#1,lsl#16` | `0x186a0` = 100000（us 级超时） |
| unhalt | `ldr w8,[x19]; and w8,w8,#0xfffeffff; str w8,[x19]` | 清 `TBU+0x0` bit16 |
| 失败处理 | 打印 `x27+0x10` 的 dev，恢复 halt 寄存器 | halt 失败路径 |

结论：TBU halt/unhalt 使用 `TBU+0x0` bit16，ack 在 `TBU+0x20` bit1；
这是静态反汇编得到的确定事实。

## 7. Context bank reset（源码，⚠️ 待二进制逐条对照）

来源：开源 `drivers/iommu/arm-smmu.c`：

1. 对每个 CB：`writel_relaxed(0, cb_base + ARM_SMMU_CB_SCTLR)`（CBn+0x0）；
2. 清 CBn FSR（CBn+0x58）；
3. 对 MMU-500 清 ACTLR 的 CPRE 位（CBn+0x4），需先清 sACR.CACHE_LOCK；
4. 写 CBn TTBCR=0、TTBR0=0、MAIR=0（CBn+0x30/+0x20/+0x38/+0x3c）。

vendor `arm_smmu_device_reset` 反汇编已确认会调用 context bank reset 路径，
但逐条偏移尚未在二进制中逐项标注，状态保持 ⚠️。

## 8. SMMU 中断（源码，✅ 编号 / ⚠️ 用途）

- DTS：SMMU 全局中断 `0x2a0 0x2a1`，context 中断 `0x2a6..0x2ad`；
- 开源 `arm-smmu.c`：`#global-interrupts` 与 `arm_smmu_context_fault` 注册；
- vendor 反汇编 `arm_smmu_device_dt_probe` 中 `platform_get_irq` 循环读取并
  分别注册 global/context IRQ。

## 9. A 组剩余缺口

| 项 | 状态 | 缺什么 |
|---|---|---|
| `arm_smmu_context_bank_reset` 的二进制逐条对照 | ⚠️ | 反汇编逐偏移标注 |
| ACTLR `0x32b` 位定义 | ❌ | vendor 头文件宏或 TBU ACTLR 写指令位域 |
| SMMU IRQ 到 handler 的映射 | ⚠️ | 反汇编 IRQ 注册与 fault handler |

## 10. A 组收尾（2026-12-01）

### 10.1 CB reset 的二进制调用（✅ 序列/⚠️ 逐偏移）

vendor `arm_smmu_device_reset`（`0xffffff8008737530`）反汇编：

- 若 `!skip-init`：循环 `i < smmu->num_mapping_groups`，调用
  `arm_smmu_write_sme(smmu, i)`（日志/反汇编均确认）；
- 然后对每个 context bank 调用
  `arm_smmu_write_context_bank(smmu, cb, ...)`（`0xffffff8008736c30` 附近），
  该函数内部计算 `base + (cbndx << pgshift)`，并写 CBAR/CBA2R/CBFRSYNRA 及
  CB 的 SCTLR/TTBR/TCR/MAIR/FSR 等（源码 `arm_smmu.c` 对应函数）。
- 结论：CB reset 的**调用链与寄存器集合**已由“源码 + 二进制”双来源确认；
  逐偏移的二进制立即数标注仍未全部列出（标 ⚠️，不影响后续设计）。

### 10.2 SMMU IRQ → handler（✅ global / ⚠️ context）

vendor `arm_smmu_device_dt_probe` 反汇编：

- 循环 `platform_get_irq(pdev, i)` 把 `#global-interrupts` 个 IRQ 存入
  `smmu+0xf8` 数组；
- 之后对每个 IRQ 调 `devm_request_threaded_irq`，handler 参数
  `x25 = 0xffffff8008737428` = **`arm_smmu_global_fault`**（符号表确认），
  flags `0x2080`；
- 即 **global IRQ（0x2a0/0x2a1）→ arm_smmu_global_fault** 是确定的。
- context IRQ（0x2a6–0x2ad）的 handler 注册在另一段循环，当前反汇编尚未定位到
  `arm_smmu_context_fault`（符号存在：`0xffffff8008734be8`），标 ⚠️。

### 10.3 ACTLR 0x32b（❌ 静态阻断）

- DTS 中 `qcom,actlr` 的第三元是原始值 `0x32b`；
- 反汇编 `qsmmuv500_init_cb` 确认它被**原样写入 `CBn+0x4`**；
- 本地所有静态来源（GPL `arm-smmu-regs.h`、vendor `vmlinux.elf`、DTS）都**没有**
  给出 CB ACTLR 的位域定义（`arm-smmu-regs.h` 只有 ACTLR_QCOM_OSH/ISH/NSH，
  用于 qsmmuv2 的 device_reset，与 0x32b 不对应）；
- 因此 `0x32b` 的位定义保持 ❌，缺的静态来源是：ARM SMMU-500 TRM 的 ACTLR
  章节，或 Qualcomm 未公开的寄存器头。

## 11. A 组结论

| 项 | 状态 |
|---|---|
| SMMU/TCU/TBU 窗口、GR1/CB 偏移 | ✅ |
| sACR/CACHE_LOCK、TCU version、ACTLR 写入位置 | ✅ |
| skip-init 语义、reset 调用链、CB 寄存器集合 | ✅ |
| TBU halt/unhalt 寄存器与超时 | ✅ |
| global IRQ → arm_smmu_global_fault | ✅ |
| context IRQ → arm_smmu_context_fault | ⚠️ |
| CB reset 逐偏移二进制标注 | ⚠️ |
| ACTLR 0x32b 位定义 | ❌（缺 TRM/厂商头） |

A 组到此收口：能静态确认的已确认，剩余 2 个 ⚠️ + 1 个 ❌ 都有明确的缺口说明，
不作为设计事实使用。

## 12. C1/C2 补记（2026-12-01）

SMR 写回 0 的静态解释（**已被真机结果否定为充分条件**）：`sACR.CACHE_LOCK`（bit26）未清时写被忽略。
证据：开源 `arm-smmu.c:7117-7127`（清 CACHE_LOCK 后再写、仍置位则 WARN）与
vendor `qsmmuv500_arch_init` 反汇编（清 bit26、复查、失败 brk）。
早期写测试发生在 `A650Smmu::Start()` 之前，所以写被忽略。
⇒ 清 CACHE_LOCK 是必要条件；真机验证（2026-12-01）显示清后写入仍读回 0，
C1/C2 仍未定性；下一步查 TBU halt/TCU 电源/ID0 解码/secure alias。

## 13. SMR mask 编码确认（2026-12-01）

开源 `arm-smmu-regs.h` / `arm-smmu.c`：

| 项 | 值 |
|---|---|
| `SMR_MASK_SHIFT` | 16 |
| `SMR_MASK_MASK` | `0x7FFF`（**15 位**，不是 8 位） |
| `SID_MASK` | `0x7FFF`（15 位） |
| `SMR_VALID` | bit31（仅在非 EXIDS 时设置） |
| `S2CR_EXIDVALID` | bit10（EXIDS 且 SMR valid 时设置） |
| EXIDS 检测 | `ID0_EXIDS = (1 << 8)`（V2） |

`arm_smmu_of_xlate`：`fwid = (u16)sid | ((u16)mask << 16)`；
`arm_smmu_write_smr`：`reg = id | mask<<16`，非 EXIDS 时再加 `SMR_VALID`。

结论：DTS 的 `mask=0x401` **完全落在 15 位 mask 字段内**，不存在“超出 8 位”的问题；
之前红队把 mask 当成 8 位是误判。SMR 编码无静态阻断。
