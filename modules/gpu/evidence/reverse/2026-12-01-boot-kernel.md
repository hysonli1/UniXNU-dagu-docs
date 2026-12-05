# 设备 boot.img 内核逆向（2026-12-01）

来源：`UniXNU-dagu/.cache/device-dump-20261201/`（设备导出，未入 git）

## 方法

```bash
adb exec-out su -c "dd if=/dev/block/by-name/boot_a bs=1M" > boot_a.img
# boot header v3；kernel 54,849,552B，raw ARM64 Image
vmlinux-to-elf kernel_image.bin vmlinux.elf
# base 0xffffff8008080000；165,502 条 kallsyms；kgsl/adreno 相关 1,885 条
rizin -q -c "s <addr>; af; pdg" vmlinux.elf
```

## a6xx_gmu_load_firmware @ 0xffffff80087d9820

```c
    int32_t iVar1;
    int64_t iVar2;
    uint64_t *puVar3;
    uint64_t uVar4;
    uint64_t uVar5;
    undefined8 *puVar6;
    int64_t iVar7;
    int64_t iVar8;
    int64_t var_40h;
    int64_t var_30h;
    int64_t var_20h;
    int64_t var_10h;
    
    iVar7 = *(int64_t *)(arg1 + 0x360);
    puVar6 = (undefined8 *)(iVar7 + 0x30);
    puVar3 = (uint64_t *)*puVar6;
    if (puVar3 == (uint64_t *)0x0) {
        iVar8 = *(int64_t *)(arg1 + 0x1190);
        iVar2 = *(int64_t *)(iVar8 + 0x50);
        if (iVar2 == 0) {
            return -0x16;
        }
        iVar1 = sym.request_firmware(puVar6, iVar2, *(undefined8 *)arg1);
        if (iVar1 != 0) {
            sym._dev_err(*(undefined8 *)arg1, 0xffffff800a8fadfc, *(undefined8 *)(iVar8 + 0x50), iVar1);
            return iVar1;
        }
        puVar3 = (uint64_t *)*puVar6;
        uVar4 = *puVar3;
    } else {
        uVar4 = *puVar3;
    }
    if (uVar4 != 0) {
        uVar5 = 0;
        do {
            if (uVar4 < uVar5 + 0x10) {
                sym._dev_err(*(int64_t *)(iVar7 + 0x18) + 0x10, 0xffffff800a8fa769);
```

要点：从 `gmu->pdev` 取 firmware name（`arg1+0x360` → `+0x30`，name 在 `arg1+0x1190+0x50`），
`request_firmware()` 后按块加载；失败返回 `-EINVAL` 并 `dev_err`。

## a6xx_gmu_oob_set @ 0xffffff80087d9938

```c
// WARNING: Variable defined which should be unmapped: var_10h
// WARNING: Variable defined which should be unmapped: var_20h
// WARNING: Variable defined which should be unmapped: var_30h
// WARNING: Variable defined which should be unmapped: var_40h
// WARNING: Variable defined which should be unmapped: var_50h
// WARNING: Variable defined which should be unmapped: var_60h
// WARNING: [rz-ghidra] Detected overlap for variable var_68h

undefined8 sym.a6xx_gmu_oob_set(int64_t arg1, int64_t arg2)
{
    int64_t iVar1;
    int32_t iVar2;
    undefined8 *puVar3;
    uint32_t uVar4;
    code *pcVar5;
    uint64_t uVar6;
    undefined8 uVar7;
    undefined8 *puVar8;
    uint32_t uVar9;
    uint64_t uVar10;
    int64_t iVar11;
    undefined auVar12 [12];
    int64_t var_6ch;
    int64_t var_60h;
    int64_t var_50h;
    int64_t var_40h;
    int64_t var_30h;
    int64_t var_20h;
    int64_t var_10h;
    
    stack0xffffffffffffff98 = _obj.__stack_chk_guard;
    iVar11 = *(int64_t *)(arg1 + 0x360);
    uVar9 = **(int32_t **)(arg1 + 0x1190) - 0x267;
    uVar4 = (uint32_t)arg2;
    if (uVar9 < 0x10 && (1 << (uint64_t)(uVar9 & 0x1f) & 0x801bU) != 0) {
        uVar9 = uVar4 + 0x18;
        uVar6 = 1L << ((uint64_t)(uVar4 + 0x10) & 0x3f);
    } else {
        uVar6 = 1L << ((uint64_t)(uVar4 * -2 + 0x1e) & 0x3f);
        if (5 < uVar4) {
            sym._dev_err(*(int64_t *)(iVar11 + 0x18) + 0x10, 0xffffff800a8fa77b, uVar6 & 0xffffffff);
            uVar7 = 0xffffffea;
            goto code_r0xffffff80087d9b28;
        }
        uVar9 = 0x1f - uVar4;
    }
    uVar10 = 1L << ((uint64_t)uVar9 & 0x3f);
    sym.gmu_core_regwrite(arg1, 0x1f994, uVar6 & 0xffffffff);
    iVar1 = _obj.jiffies + 0x19;
    do {
        sym.gmu_core_regread(arg1, 0x1f992, &var_6ch);
        uVar9 = (uint32_t)uVar10;
        if ((uVar9 & ((uint32_t)var_6ch ^ 0xffffffff)) == 0) goto code_r0xffffff80087d9a28;
        sym.usleep_range(10, 100);
```

## a6xx_gmu_sptprac_enable @ 0xffffff80087d93f0

```c
// WARNING: Variable defined which should be unmapped: var_10h
// WARNING: Variable defined which should be unmapped: var_20h
// WARNING: Variable defined which should be unmapped: var_30h
// WARNING: Variable defined which should be unmapped: var_40h
// WARNING: Variable defined which should be unmapped: var_50h
// WARNING: [rz-ghidra] Detected overlap for variable var_5ch

void sym.a6xx_gmu_sptprac_enable(int64_t arg1)
{
    undefined4 uVar1;
    int32_t iVar2;
    uint32_t uVar3;
    bool bVar4;
    uint64_t uVar5;
    undefined8 uVar6;
    int64_t iVar7;
    undefined8 unaff_x20;
    undefined8 unaff_x21;
    undefined8 unaff_x22;
    int64_t iVar8;
    int64_t iVar9;
    undefined8 unaff_x24;
    int64_t unaff_x25;
    uint8_t auStack_ec [4];
    int64_t iStack_e8;
    int64_t **ppiStack_e0;
    undefined8 uStack_d8;
    int64_t iStack_d0;
    uint32_t uStack_bc;
    int64_t iStack_b8;
    int64_t *piStack_b0;
    code *pcStack_a8;
    int64_t iStack_a0;
    undefined8 uStack_90;
    int64_t iStack_88;
    undefined8 uStack_80;
    undefined8 uStack_78;
    undefined8 uStack_70;
    int64_t iStack_68;
    uint32_t var_5ch;
    int64_t var_58h;
    int64_t var_50h;
    int64_t var_40h;
    int64_t var_30h;
```

## 其他已符号化、待逐个出伪代码

| 符号 | 地址 | 用途 |
|---|---|---|
| `a6xx_gmu_hfi_start_msg` | `0xffffff80087d9d08` | HFI 启动消息/表 |
| `a6xx_gmu_rpmh_gpu_pwrctrl` | `0xffffff80087d9d68` | RPMh GX/CX 投票 |
| `a6xx_gmu_gx_is_on` / `cx_is_on` | `0xffffff80087dbe20` / `0xffffff80087dbe78` | GX/CX 状态位 |
| `a6xx_gmu_sptprac_is_on` | `0xffffff80087d9660` | SPTPRAC 电源状态 |
| `a6xx_gmu_cooperative_reset` / `wait_for_idle` | `0xffffff80087dc3d8` / `0xffffff80087dbc50` | 复位/空闲 |
| `cmd_db_read_addr` | `0xffffff8008650d38` | AOP cmd-db 读取 |
| `gdsc_enable` | `0xffffff8008644970`、`0xffffff8008645ab8` | CX/GX GDSC 上电 |
| `kgsl_pwrctrl_pwrlevel_change` | `0xffffff800879c238` | OPP/频率切换 |

## 除 kallsyms 驱动外，还需要逆向的模块

| 目标 | 分区/来源 | 为什么与 GPU 有关 |
|---|---|---|
| **TZ / QSEE** | `tz_a`/`tz_b` | ZAP/CP 固件的安全认证（PIL/SCM），GPU secure context bank 可能由 TZ 配置 |
| **AOP** | `aop_a`/`aop_b` | RPMh 投票（CX/GX/MX 电压/电流）、cmd-db 内容 |
| **XBL / ABL** | `xbl_a`、`abl_a` | 早期显示/电源初始化；可能给 GPU 留下时钟/电源状态 |
| **hyp** | `hyp_a` | stage-2 翻译；GPU SMMU 的 secure 部分可能涉及 |
| **devcfg / qfprom** | `devcfg_a`、`/sys/bus/nvmem` | speed bin / isense 校准，影响 OPP 表 |
| **ZAP 固件** | `a650_zap.elf`（已导出） | GPU 内安全处理器，认证 CP/SQE；需确认它初始化了什么 |
| **SQE 微码** | `a650_sqe.fw`（已导出） | CP 固件，M5 才用 |
| **XBL 里的显示/GPU 表** | `xbl_a` strings/dtb | 对照早期 splash 与 GPU 初始状态 |

下一步：先出 `a6xx_gmu_hfi_start_msg` / `rpmh_gpu_pwrctrl` 的伪代码（P3 直接依赖），
再按上表分批导出分区（TWRP 或 Android root）做 PE/ELF 反汇编。

## 已排除

- kgsl 不是模块：`/proc/modules` 无 `msm_kgsl`，`/vendor/lib/modules` 只有 46 个音频等模块；
  符号在 `vmlinux.elf` 内，可直接反编译。


## a6xx_gmu_hfi_start_msg @ 0xffffff80087d9d08（已反编译）

- 入口先 `hfi_send_req(gmu->pdev, 10)`：**HFI 启动消息 ID = 10**；
- 之后用 `cmd_db_read_addr()` 读取 AOP command DB 的键（从 vmlinux rodata 解析出的字符串）：

| 内核中字符串地址 | 内容 | 用途 |
|---|---|---|
| `0xffffff800a8c08a3` | `xo.lvl` | GMU/XO 时钟等级 |
| `0xffffff800a8fa80e` | `cx.lvl` | CX 电源等级 |
| `0xffffff800a8fa815` | `mx.lvl` | MX 电源等级 |
| `0xffffff800a8fa806` | `vrm.soc` | SoC VRM 配置 |
| 其他 | `gfx.lvl`（HFI 表）/ `SH0`/`MC0`/`ACV`/`CN0` | OPP 与带宽表 |

**重要**：kit 现在的 `A650GpuCommandDbParse` 只取 `gfx/mx/cx/gmxc` + BCM 地址，
P3 还需要 **`xo.lvl`、`vrm.soc`**（HFI 启动消息/时钟用），解析器要扩。

- HFI 表里出现 `0xeaaae5a0/e1a1ebab/...` 这类常量（HFI 表版本/魔数），
  需要与 `a6xx_hfi.c` 的宏对齐后再写入 `A650GmuBuildStartup`。

## a6xx_gmu_rpmh_gpu_pwrctrl @ 0xffffff80087d9d68（已反编译）

- 先写 GMU 寄存器：`0x1f8f0 = 1`、`0x1f9cc = 1`；
- 调 `a6xx_rpmh_power_on_gpu()`（GX/CX RPMh 投票）；
- 通过 `gmu_core_blkwrite(0x1b400, ...)` 批量写 RSC/PDC 序列表；
- 重复读取 `cmd_db` 的 `vrm.soc`/`xo.lvl`/`cx.lvl`/`mx.lvl`；
- 收尾写 `0x23b11 = 0x80a008a0`、`iVar7-0x167 = 0x4052` 等（与 `CM3_CFG` 同族），
  再用 `gmu_core_regwrite` 写回时钟/电源控制。

## 下一步（P3 前）

1. 把 `A650GpuCommandDbParse` 扩展出 `xo.lvl`、`vrm.soc`；
2. 用 cmd-db dump 结果（`dagu-cmddb-dump=1` 镜像）确认这些键的值；
3. 对照 `a6xx_hfi.c` 的 HFI 消息 10 结构，生成 `A650GmuBuildStartup` 的输入。


## 用 codegraph CLI 对照开源 kernel（2026-12-01）

codegraph 索引：`/usr/local/bin/codegraph`，项目 `refs/dagu/Xiaomi_Kernel_OpenSource`（48,930 文件 / 1,657,637 节点）。

```bash
codegraph query -p <kernel> "a6xx_gmu_start"
codegraph query -p <kernel> "a6xx_gmu_fw_start"
codegraph node  -p <kernel> -f drivers/gpu/msm/adreno_a6xx_gmu.c a6xx_gmu_start
```

设备 kernel 走的是 **`drivers/gpu/msm`（Qualcomm kgsl）** 路径（不是 `drivers/gpu/drm/msm`），
以下引用均来自 kgsl：

| 事实 | 出处（kgsl） |
|---|---|
| `a6xx_gmu_start`：清 `A6XX_GBIF_HALT`，写 `A6XX_GPU_GMU_CX_GMU_PWR_COL_CP_RESP`，`CM3_SYSRESET=0`，轮询 `CM3_FW_INIT_RESULT == 0x100`（mask `0x1FF`） | `drivers/gpu/msm/adreno_a6xx_gmu.c:363` |
| `a6xx_gmu_hfi_start`：`GMU_HFI_CTRL_INIT=1`，轮询 `HFI_CTRL_STATUS` bit0 | `drivers/gpu/msm/adreno_a6xx_gmu.c:414` |
| `a6xx_rpmh_power_on_gpu`：检查 `GPU_CC_GX_DOMAIN_MISC` GMEM CLAMP；`RSCC_CONTROL_REQ=BIT(1)`，轮询 `RSCC_CONTROL_ACK BIT(1)`，再等 `RSCC_SEQ_BUSY_DRV0=0` | `drivers/gpu/msm/adreno_a6xx_gmu.c:432` |
| `a6xx_gmu_fw_start`（kgsl 版） | `drivers/gpu/msm/adreno_a6xx_gmu.c:1048` |

上游 DRM 参考（同样可查）：`a6xx_gmu_rpmh_init` 的 RSC/PDC 序列值
（`RSCC_SEQ_MEM` = `a7a506a0/a1e6a6e7/a2e081e1/e9a982e2/0020e8a8`，
`PDC_GPU_SEQ_MEM` = `febea1e1/a5a4a3a2/8382a6e0/bce3e284/002081fc`）
见 `drivers/gpu/drm/msm/adreno/a6xx_gmu.c:361`，与设备内核反编译的 HFI/RPMh 写入值一致。

结论：boot.img 的 GMU 启动序列现在有两个独立来源（设备反汇编 + kgsl 源码），
P2/P3 的寄存器/时序可以逐条引用，不再靠猜。
