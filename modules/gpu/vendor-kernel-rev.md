# Vendor kernel 反汇编交叉验证（boot.img → vmlinux）

> 来源：`images/boot.img`（Android boot v3，kernel_size=54,849,552）→ `/tmp/dagu_boot/vmlinux.bin`
> （`Linux kernel ARM64 boot executable Image, 4K pages`）。
> 方法：`vmlinux-to-elf` 恢复 kallsyms（135,801 符号，base `0xffffff8008080000`）→ `llvm-objdump` 定点反汇编。
> 用途：交叉验证开源源码得出的 GPU 上电序列。**结论：与源码一致**，并补出源码里没有的数值。

## 0. 二进制加载方式注意事项

Image 的 `.data` 里**指针字段在文件中为 0**，由 `.rela.dyn`（132,219 条，全 `R_AARCH64_RELATIVE`，
表位于 VA `0xffffff800acf1e18`）在启动时回填。**标量字段正常可读，指针字段必须查 rela 表。**

## 1. CM3 释放前后（`a6xx_gmu_fw_start` 已内联进 `a6xx_gmu_rpmh_gpu_pwrctrl`）

符号表无 `a6xx_gmu_fw_start`/`a6xx_gmu_start`（已内联）。`GMU_WARM_BOOT=0 / GMU_COLD_BOOT=1` 分支对应：

| 顺序 | 汇编 | 寄存器 / 值 |
|---|---|---|
| 1 | `add w1,w24,#0x38; mov w2,#1` | `GMU_GENERAL_7 = 1` |
| 2 | `sub w1,w24,#0x178; w2=wzr` | `CM3_FW_INIT_RESULT = 0` |
| 3 | `ldr w2,[x27,#0x8a8]` | `CM3_BOOT_CONFIG = gmu->load_mode`（probe 时置 **2 = TCM_BOOT**） |
| 4 | `ldr x8,[x27,#0x38]; ldr w2,[x8,#8]` | `HFI_QTBL_ADDR = hfi_mem->gmuaddr` |
| 5 | `sub w1,w24,#0x10; w2=1` | `HFI_QTBL_INFO = 1` |
| 6 | `mov w2,#0x8a0; movk #0x80a0,lsl#16` | `AHB_FENCE_RANGE_0 = 0x80A008A0` ✅ |
| 7 | `sub w1,w24,#0x167; mov w2,#0x4052` | `CM3_CFG = 0x4052` |
| 8 | `chipid&0xFFFF0000 \| minor<<12 \| patch<<8` | `HFI_SFR_ADDR = chipid` |
| 9 | `and w2,w8,#0xFFFFF000` | `PWR_COL_CP_MSG`（LOGMEM=4K ⇒ 低 8 位 = 0） |
| 10 | `mov w23,#0x1680; movk #0xa` | `PWR_COL_INTER_FRAME_HYST = 0x000A1680` |
| 11 | `sub w1,w24,#0x93` | `PWR_COL_CP_RESP = log_wptr_retention` |
| 12 | `mov w1,#0x1f800; mov w2,wzr` | **`CM3_SYSRESET = 0`（释放）** |
| 13 | `dsb st` | `wmb()` ← **我们的 kit 在这里缺 barrier** |
| 14 | 轮询 `regread(0x1F81C); and w8,w8,mask` | `mask=0x1FF, val=0x100`；`ver<=0x20010004` 时 `0xBABEFACE`/全掩码 |

## 2. 源码里没有、反汇编补出的数值

| 项 | 值 | 证据 |
|---|---|---|
| `CP_RB_CNTL` 写入值 | **`0x20C`** | `a6xx_rb_start` VA `0xffffff80087cc2f8`：`ldr w22,[x22,#0x54]`；`adreno_a6xx_gpudev` +0x54 = 0x20C（`ilog2(4)<<8 \| ilog2(RB_DWORDS>>1)`） |
| CP_RB_CNTL 的 BIT(27) | **不置位** | a650 features `0x2132A0` bit21(APRIV) 置位 ⇒ 跳过 OR |
| GMU 时钟 | **200 MHz** | `gmu_enable_clks` VA `0xffffff80087a9e08`：`clk_set_rate(clks[0], 0x0BEBC200)` |
| OOB set 位 | `BIT(30 - req*2)` | `a6xx_gmu_oob_set` VA `0xffffff80087d9938`：`mov w8,#0x1e; sub w8,w8,w1,lsl#1` |
| OOB check 位 | `BIT(31 - req)` | 同上 `mov w8,#0x1f; sub w8,w8,w1` |
| OOB req 枚举 | `oob_gpu=0, oob_perfcntr=1, oob_boot_slumber=6, oob_dcvs=7` | 调用点 `mov w1,#6` / `mov w1,wzr` |
| GMU intr 寄存器 | `CLR=0x1F991, INFO=0x1F992, SET=0x1F994` | 同上 |

## 3. PIL / SCM 调用编码（**可用于 XNU 侧实现 ZAP 加载**）

vendor kernel 用的是**旧 `soc/qcom/scm.h`** 那套（`scm_call2` VA `0xffffff8008663c08`），
不是 `drivers/firmware/qcom_scm.c` 的 `__qcom_scm_pas_*`。

SMC 现场（`__scm_call2` VA `0xffffff8008663c20`）：

```
x0 = fn_id            (atomic 时 | 0x40000000)
x1 = desc->arginfo
x2 = desc->args[0]
x3 = desc->args[1]
x4 = desc->args[2]
x5 = desc->x5         (>3 参数时是 extra args 的物理地址)
smc #0
```

`fn_id = SCM_SIP_FNID(svc,cmd) = 0x02000000 | ((svc&0xFF)<<8) | (cmd&0xFF)`。

| 操作 | fn_id | x1 (arginfo) | 参数 | 证据 |
|---|---|---|---|---|
| `PAS_INIT_IMAGE` | **`0x02000201`** | **`0x82`** | `args[0]=pas_id`, `args[1]=mdata_phys`（RW，TZ 写回） | `pil_init_image_trusted` VA `0xffffff800866f910` |
| `PAS_AUTH_AND_RESET` | **`0x02000205`** | **`1`** | `args[0]=pas_id` | `pil_auth_and_reset` VA `0xffffff800866fcd0` |

`SCM_ARGS` 编码：低 16 位=参数个数；第 i 个参数类型在 `bit(4+2i)`；`SCM_VAL=1`、`SCM_RW=2`。

**GPU zap 的 `pas_id = 13`**（`0x0d`，DT `kona-gpu.dtsi`）。

## 4. SMMU：SID 与 CB（关键修正）

| 事实 | 值 | 证据 |
|---|---|---|
| `gmu_user` 的 iommus | `<&kgsl_smmu 0x4 0x400>` → **SID 4, mask 0x400** | DT；`arm_smmu_of_xlate` VA `0xffffff80087341a0`：`bfi w8,w9,#16,#16` ⇒ `id\|mask<<16` |
| `gmu_kernel` 的 iommus | `<&kgsl_smmu 0x5 0x400>` → **SID 5, mask 0x400** | 同上 |
| SMR 编码 | `SMR(4)=0x04000004`，`SMR(5)=0x04000005` | `SMR_ID_SHIFT=0`, `SMR_MASK_SHIFT=16`, `SMR(n)=0x800+4n` |
| mask 0x400 含义 | TBU1 选择位（`gfx_0_tbu` 范围 `0x0..0x400`，`gfx_1_tbu` `0x400..0x800`） | DT tbu `stream-id-range` |
| **SID→CB 不是固定值** | **运行期由 `arm_smmu_alloc_cb` 分配**；`gmu_user`/`gmu_kernel`/`gfx3d_user`/`gfx3d_secure` 是**四个独立 domain** | `gmu_iommu_cb_probe`（`kgsl_gmu.c:278`）各 `iommu_domain_alloc`+`attach`；KGSL 主路径只**读** `DOMAIN_ATTR_CONTEXT_BANK` 而从不指定 |

⚠️ 这一条推翻了我们当前实现的前提：我们把 SID 4/5 与 GPU SID0 都指向 **CB0**，
而 vendor 是 **4 个独立 CB / 4 套页表**。

## 5. 与源码一致性总表

| 项 | 源码 | 二进制 | 结论 |
|---|---|---|---|
| fw_start 寄存器序列与顺序 | `adreno_a6xx_gmu.c:1096-1140` | 逐条对应 | 一致 ✅ |
| CM3 释放后 `wmb()` | `adreno_a6xx_gmu.c:389` | `dsb st` | 一致（**我们 kit 缺这一条**）⚠️ |
| `AHB_FENCE_RANGE_0` | `0x80A008A0` | `0x80A008A0` | 一致 ✅ |
| `CM3_BOOT_CONFIG` | `TCM_BOOT` | 运行时变量，probe 置 2 | 一致 ✅ |
| 轮询 mask/val | `0x1FF/0x100`，legacy `0xBABEFACE` | 同 | 一致 ✅ |
| GMU 时钟 | 200 MHz | 200 MHz | 一致 ✅ |
| OOB 位 | `BIT(30-2r)`/`BIT(31-r)` | 同 | 一致 ✅ |
| SID 4/5 + mask 0x400 | DT | DT 反查确认 | 一致 ✅ |
| SID→CB 映射 | 动态分配 | 动态分配 | 我们假设 CB0 无依据 ❌ |
