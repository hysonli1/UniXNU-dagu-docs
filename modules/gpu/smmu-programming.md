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
