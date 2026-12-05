# GMU / HFI / 中断静态事实（2026-12-01）

来源：设备 DTS、开源 kernel（`drivers/gpu/drm/msm/adreno/a6xx_gmu.{c,h}`、
`a6xx_gmu.xml.h`、`a6xx_hfi.{c,h}`）、vendor kgsl（`kgsl_hfi.h`）、kit
（`A650Gmu.c`/`A650GmuRegions.c`）。不使用旧 framework 代码。

## 1. GMU 地址与 DTS 属性（✅）

```
gmu: qcom,gmu@3d6a000
reg = <0x3d6a000 0x30000   0xb290000 0x10000   0xb490000 0x10000>
reg-names = "kgsl_gmu_reg", "kgsl_gmu_pdc_cfg", "kgsl_gmu_pdc_seq"
interrupts = <0 0x130 4   0 0x131 4>
interrupt-names = "kgsl_hfi_irq", "kgsl_gmu_irq"
clocks = <gpucc 0x03>, <gpucc 0x09>, <gcc 0x16>, <gcc 0x26>, <gpucc 0x00>, <0x48 0x00>
clock-names = "gmu_clk", "cxo_clk", "axi_clk", "memnoc_clk", "gpu_cc_ahb", "apb_pclk"
regulator-names = "vddcx", "vdd"
mboxes = <&ipcc 0>; mbox-names = "aop"
```

区域大小（kit `A650Gmu.h`，与 DTS 一致）：

| 窗口 | 大小 |
|---|---|
| GMU core | `0x30000` |
| RSCC | `0x10000` |
| PDC cfg | `0x10000` |
| GPU | `0x40000` |

## 2. GMU 寄存器（开源 `a6xx_gmu.xml.h`，✅）

`a6xx_gmu.xml.h` 的偏移是 **dword 索引**；驱动 `gmu_write()` 做
`msm_writel(value, mmio + (offset << 2))`（`a6xx_gmu.h:87-90`）。

| 寄存器宏 | dword 偏移 | 字节偏移 |
|---|---|---|
| `REG_A6XX_GMU_CM3_ITCM_START` | `0x00000c00` | `0x3000` |
| `REG_A6XX_GMU_CM3_SYSRESET` | `0x00005000` | `0x14000` |
| `REG_A6XX_GMU_CM3_BOOT_CONFIG` | `0x00005001` | `0x14004` |
| `REG_A6XX_GMU_CM3_FW_INIT_RESULT` | `0x0000501c` | `0x14070` |
| `REG_A6XX_GMU_HFI_CTRL_STATUS` | `0x00005180` | `0x14600` |
| `REG_A6XX_GMU_HFI_QTBL_INFO` | `0x00005184` | `0x14610` |
| `REG_A6XX_GMU_HFI_QTBL_ADDR` | `0x00005185` | `0x14614` |
| `REG_A6XX_GMU_HFI_CTRL_INIT` | `0x00005186` | `0x14618` |
| `REG_A6XX_GPU_RSCC_RSC_STATUS0_DRV0` | `0x00008c04` | `0x23010` |
| `REG_A6XX_RSCC_PDC_SEQ_START_ADDR` | `0x00008c08` | `0x23020` |
| `REG_A6XX_RSCC_PDC_MATCH_VALUE_LO` | `0x00008c09` | `0x23024` |
| `REG_A6XX_RSCC_PDC_MATCH_VALUE_HI` | `0x00008c0a` | `0x23028` |

注意：上表是相对上游 `gmu->mmio` 的字节偏移。kit 的 `read32/write32`
（`A650Gmu.c:58-62`）明确做 `dword * 4`：
- `GMU_CM3_SYSRESET=0x5000` → 字节 `0x14000`，与上游一致；
- `GMU_HFI_CTRL_INIT=0x5186` → 字节 `0x14618`，一致；
- RSCC/PDC 分别以各自窗口基址（`0x3de0000` / `0xb290000`）+ dword*4 计算。
⇒ 该换算已确认（✅），不再是 ⚠️。

## 3. GMU 启动序列（开源 `a6xx_gmu.c`，✅）

`a6xx_gmu_start()`（driver 源码）：

1. 清 `A6XX_GBIF_HALT`（若硬件有 GBIF）；
2. 写 `A6XX_GPU_GMU_CX_GMU_PWR_COL_CP_RESP`（log wptr retention）；
3. `REG_A6XX_GMU_CM3_SYSRESET = 0`；
4. `wmb()` 后轮询 `REG_A6XX_GMU_CM3_FW_INIT_RESULT`：
   - 旧 GMU：期望 `0xBABEFACE`，mask `0xFFFFFFFF`；
   - 新 GMU：期望 `0x100`，mask `0x1FF`；
5. 失败时读 `GMU_CM3_FW_INIT_RESULT` 并按固件错误码返回。

`a6xx_rpmh_init()`：

- 写 `GPU_RSCC_RSC_STATUS0_DRV0` bit24；
- 写 `RSCC_PDC_SLAVE_ID_DRV0=1`；
- 清 hidden TCS cmd0；
- `RSCC_OVERRIDE_START_ADDR=0`；
- `RSCC_PDC_SEQ_START_ADDR=0x4520`；
- `RSCC_PDC_MATCH_VALUE_LO=0x4510`、`HI=0x4514`；
- 写 RSC seq uCode（`0xa7a506a0/0xa1e6a6e7/0xa2e081e1/e9a982e2/0020e8a8`）；
- 写 PDC seq uCode（`febea1e1/a5a4a3a2/8382a6e0/bce3e284/002081fc`）；
- 配 PDC TCS1 cmd（`MSGID=0x10108`、`ADDR=0x30010`、`DATA=1`）。

`a6xx_gmu_hfi_start()`：

- `GMU_HFI_CTRL_INIT=1`；
- 轮询 `GMU_HFI_CTRL_STATUS` bit0。

## 4. HFI 队列（vendor kgsl `kgsl_hfi.h`，✅）

| 项 | 值 |
|---|---|
| 队列大小 | `SZ_4K`（4096 B） |
| 最大消息 | `SZ_1K >> 2` dwords（1KB） |
| 队列数 | CMD=0、MSG=1、DBG=2、DSP 从 3 开始；默认 3 个 + dispatch 1 个 |
| legacy 索引 | CMD=0、DSP0=1、MSG=4、DBG=5 |
| 优先级 | CMD/MSG=10、DBG=40、DSP0=20 |
| 响应超时 | `HFI_RSP_TIMEOUT=100` ms |
| IRQ mask | H2F CMD `BIT(0)`；MSGQ `BIT(0)`、SIDEMSGQ `BIT(1)`、DBGQ `BIT(2)`、CM3_FAULT `BIT(15)`、OOB `GENMASK(31,16)` |

队列结构、初始 `queue[idx].pri/status` 值来自 `kgsl_hfi.c`（`hfi_queue_table` 初始化）。

## 5. HFI 消息 ID（开源 `a6xx_hfi.h`，✅）

报头编码：`ID = header & 0xff`、`SIZE = (header >> 8) & 0xff`、
`SEQNUM = (header >> 20) & 0xfff`。

| 消息 | ID | 结构 |
|---|---|---|
| `HFI_H2F_MSG_INIT` | 0 | `{header, seg_id, dbg_buffer_addr, dbg_buffer_size, boot_state}` |
| `HFI_H2F_MSG_FW_VERSION` | 1 | `{header, supported_version}` |
| `HFI_H2F_MSG_BW_TABLE` | 3 | `bw_level_num, cnoc/ddr 命令地址与数据` |
| `HFI_H2F_MSG_PERF_TABLE` | 4 | `num_gpu_levels/num_gmu_levels + gx_votes[16]/cx_votes[4]` |
| `HFI_F2H_MSG_ACK` | 126 | `{header, ret_header, error, payload[16]}` |
| `HFI_F2H_MSG_ERROR` | 100 | `{header, code, payload[2]}` |

`HFI_MSG_CMD=0`、`HFI_MSG_ACK=2`（上游）；vendor kgsl 用 `HFI_MSG_ACK=1`（V2），
两个版本差异需在 M4 按固件版本确认后选用。

## 6. GMU 固件与区域（kit + AdrenoFirmware，✅）

- `a650_gmu.bin`：41548 字节（`package/A650/firmware/FIRMWARE.md`）；
- 区域表格式（`A650GmuRegions.c`）：镜像头部是 type-1 记录，每条
  `{u32 address, u32 length, u32 type, u32 value}`，`value` 为区域字节数；
- `A650GmuBuildRegions()` 按 address 排序并裁剪；
- 区域：icache、dummy、log、HFI（地址由运行期分配，M4 用连续 DRAM 且 IOVA=PA）。

## 7. 中断（✅ 编号 / ⚠️ XNU 映射）

| 中断 | SPI | 来源 |
|---|---|---|
| GPU | `0x12c` | DTS kgsl-3d0 |
| GMU HFI | `0x130` | DTS gmu |
| GMU | `0x131` | DTS gmu |
| SMMU global | `0x2a0/0x2a1` | DTS kgsl-smmu |
| SMMU context | `0x2a6..0x2ad` | DTS kgsl-smmu |

XNU 侧 GIC SPI → `IOInterruptEventSource` 的映射尚未做，标 ⚠️。

## 8. 待静态补齐

| 项 | 状态 | 缺什么 |
|---|---|---|
| kit 窗口与上游 `gmu->mmio` 的寄存器偏移换算 | ⚠️ | kit `A650Gmu.c` 中每个 `core_write` 的绝对地址逐项列出 |
| HFI 版本（ACK=1 vs 2、消息结构差异） | ⚠️ | `a650_gmu.bin` 头 `[0,0,1,0x200,0x200,0]` 不足以判定协议版本；需固件版本/发送方版本字段 |
| GMU IRQ handler 注册与 OOB 路径 | ⚠️ | vendor 反汇编 `a6xx_hfi` / kgsl IRQ |
| PDC TCS 完整命令表 | ⚠️ | 上游源码只给关键项，需完整反汇编/kit 序列 |
