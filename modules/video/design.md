# 视频解码（`package/drivers/Video/`）—— 硬件与取证底账（living）

> **这不是第二份 PLAN / ARCHITECTURE**。
> 进度与计划只写 [`../../../package/drivers/Video/PLAN.md`](../../../package/drivers/Video/PLAN.md)，
> 架构、ABI 契约、数据通路只写 [`../../../package/drivers/Video/ARCHITECTURE.md`](../../../package/drivers/Video/ARCHITECTURE.md)。
> 本文件只放**硬件事实与取证路径**：寄存器号、地址、行号出处、"这个数是从哪儿抄来的"。
> 判据口径：每条事实必须能指到一个**可复核的源头**（原厂 DT 行号 / 原厂驱动 `file:line` /
> 本仓 `file:line`）。没有出处的数**不许出现在这里**。
>
> 最后更新：2026-12-13（M0 建档）

---

## 1. 硬件底账：SM8250-AC（kona）Venus / IRIS2

### 1.1 三个 MMIO 窗口 + 一个 carveout

| 资源 | 物理地址 | 大小 | 出处 |
|---|---|---|---|
| Venus 核心 | `0x0AA00000` | `0x100000`（1 MiB） | stock DT `fdt.dts:37580` |
| Video CC（时钟/复位/GDSC） | `0x0ABF0000` | `0x10000`（64 KiB） | `fdt.dts:3722-3723` |
| Venus PAS 代理 | `0x0AAB0000` | `0x2000`（8 KiB） | `fdt.dts:7326-7327` |
| 固件 staging（`no-map`） | `0x86E00000` | `0x500000`（5 MiB） | `fdt.dts:39593-39597` |

`fdt.dts` = `.cache/device-dump-20261201/fdt.dts`（本机 stock DT 解码，**不是** dtbo）。

> **bank 归属**：`0x86E00000` 在 stock bank 0（`0x80000000 + 0x3bb00000`），
> 本板 `dts/dagu.dts` 的 `memory@c0000000` 只声明 bank 1。
> GPU 的 `pil_gpu_region@8681A000` 是同一个处境，`A650Zap.cpp:37` 照样直接写物理地址。
> ⇒ carveout 是**记录**，不进分配器。

### 1.2 两个 GDSC（在 videocc 窗口内）

| GDSC | 寄存器 | phandle | 在 vidc 上的属性 | 顺序 |
|---|---|---|---|---|
| `mvs0c_gdsc` | `0xABF0BF8` | `0x9b` | `iris-ctl-supply` + 也是 `venus@aab0000` 的 `vdd-supply` | **第 1** |
| `mvs0_gdsc` | `0xABF0D18` | `0x33c` | `vcodec-supply` | **第 2** |

出处：`fdt.dts:4094-4107`（mvs0c）、`fdt.dts:4077-4091`（mvs0）、
引用点 `fdt.dts:37585-37586`、`fdt.dts:7328`。

**顺序为什么是这个**：`msm_vidc_res_parse.c:511` 用 `for_each_property_of_node()`
按 **DT 属性书写顺序**填 regulator 表；`hfi_common.c:4058` 按表顺序 `regulator_enable()`；
下电走 `venus_hfi_for_each_regulator_reverse`（`hfi_common.c:4097`）。
⇒ 顺序**不在代码里，在 DT 属性顺序里**。改 DT 属性顺序 = 改上电顺序。

### 1.3 时钟与复位

| 类别 | 名字 | 控制器 / 索引 | 出处 |
|---|---|---|---|
| reset | `video_axi_reset` | gcc `0x2b` | `fdt.dts:37592-37593` |
| reset | `video_core_reset` | videocc `0x02` | 同上 |
| clock | `gcc_video_axi0` | gcc `0xce`（不代理，`clock-configs=0`） | `fdt.dts:37587-37590` |
| clock | `core_clk` | videocc `0x05`（代理） | 同上 |
| clock | `vcodec_clk` | videocc `0x02`（代理） | 同上 |

`qcom,allowed-clock-rates = <0xe4e1bff 0x14257880 0x15d0b780 0x1a76e700>`
＝ 240 / 338 / 366 / 444 MHz（`fdt.dts:37591`）。

`qcom,reg-presets = <0xb0088 0x00>`（`fdt.dts:37594`）⇒ **WRAPPER+0x88 复位值 0**，
上电后要重放（regulator 复位会冲掉）。

### 1.4 中断

| 项 | 值 | 出处 |
|---|---|---|
| DT 写法 | `interrupts = <0x00 0xae 0x04>`（**3-cell**） | `fdt.dts:37581` |
| SPI 号 | `0xae` = **174** | 同上 |
| GIC INTID | **206**（= 32 + 174） | 推导 |
| 触发 | `4` = level-high | 同上 |
| 本树写法 | `<0 0xae 4 0>`（**4-cell**，`#interrupt-cells = <4>`） | `sm8250.dtsi:47`、`dts/dagu.dts:159` |

⚠ stock 是 3-cell、本树是 4-cell。**照抄 stock 会错位一格。**

### 1.5 IRIS2 寄存器图（`vidc@aa00000` 窗口内偏移）

基址 `0x0AA00000`，全部偏移取自 `hfi_iris2.c`（`CPU_BASE_OFFS_IRIS2 = 0xA0000`，
`WRAPPER_BASE_OFFS_IRIS2 = 0xB0000`，`WRAPPER_TZ_BASE_OFFS = 0xC0000`，
`AON_BASE_OFFS = 0xE0000`）。下表已**加上窗口基址**，可直接拿去 `reg = <…>`。

| 名称 | 偏移 | 绝对地址 | 用途 | 行号 |
|---|---|---|---|---|
| `CPU_CS_A2HSOFTINTCLR` | `0xA001C` | `0x0AA001C` | **中断应答**（写 1） | `hfi_iris2.c:16` |
| `CPU_CS_VCICMDARG0/1` | `0xA0024/0xA0028` | — | 队列 vaddr 低/高 32（**仅调试**） | `:18-19` |
| `CPU_CS_SCIACMD`（`CTRL_INIT`） | `0xA0048` | `0x0AA0048` | 启动固件（写 bit0） | `:25, 96` |
| `CPU_CS_SCIACMDARG0`（`CTRL_STATUS`） | `0xA004C` | `0x0AA004C` | `0xFE`=错误码、`0x100`=PC_READY、`0x40000000`=IDLE | `:29-32, 98` |
| `CPU_CS_SCIACMDARG1`（`QTBL_INFO`） | `0xA0050` | `0x0AA0050` | 写 `1` | `:35, 105` |
| `CPU_CS_SCIACMDARG2`（`QTBL_ADDR`） | `0xA0054` | `0x0AA0054` | 队列表物理地址 | `:38, 107` |
| `CPU_CS_SCIACMDARG3`（`VERSION_INFO`） | `0xA0058` | — | 版本 | `:41, 111` |
| `CPU_CS_SCIBCMD`（`SFR_ADDR`） | `0xA005C` | `0x0AA005C` | 可选 | `:44, 113` |
| `CPU_CS_SCIBCMDARG0`（`MMAP_ADDR`） | `0xA0060` | `0x0AA0060` | 可选（qdss） | `:47, 114` |
| `CPU_CS_SCIBARG1`（`UC_REGION_ADDR`） | `0xA0064` | `0x0AA0064` | **ucregion 基址** | `:50, 115` |
| `CPU_CS_SCIBARG2`（`UC_REGION_SIZE`） | `0xA0068` | `0x0AA0068` | **ucregion 大小** | `:53, 116` |
| `CPU_CS_H2XSOFTINTEN` | `0xA0148` | `0x0AA0148` | 写 `1` 使能 H2X 软中断 | `:26` |
| `CPU_IC_SOFTINT` | `0xA0150` | `0x0AA0150` | 写 bit0 敲门（H2A） | `:64-65` |
| `CPU_CS_X2RPMh` | `0xA0168` | `0x0AA0168` | `0x3`=低功耗、`0x0`=正常 | `:56-62` |
| `WRAPPER_INTR_STATUS` | `0xB000C` | `0x0AB000C` | `0x4`=A2H CPU、`0x8`=A2HWD 看门狗 | `:73-75` |
| `WRAPPER_INTR_MASK` | `0xB0010` | `0x0AB0010` | 复位值 `0x1F6`（全屏蔽） | `:77-79` |
| `WRAPPER_DEBUG_BRIDGE_LPI_CONTROL` | `0xB0054` | — | 下电 HPG 6.1.2 Step 3/4 | `:85` |
| `WRAPPER_DEBUG_BRIDGE_LPI_STATUS` | `0xB0058` | — | 同上 | `:86` |
| `WRAPPER_CPU_CLOCK_CONFIG` | `0xB2000` | — | CPU 时钟 | `:81` |
| `WRAPPER_CPU_CGC_DIS` | `0xB2010` | — | 时钟门控 | `:82` |
| `WRAPPER_CPU_STATUS` | `0xB2014` | — | CPU 状态 | `:83` |
| `WRAPPER_TZ_CPU_CLOCK_CONFIG` | `0xC0000` | — | TZ 侧 | `:88-89` |
| `WRAPPER_TZ_CPU_STATUS` | `0xC0010` | — | TZ 侧；bit0 = WFI（PC 判定用） | `:90`、`:259-311` |
| `AON_MVP_NOC_LPI_CONTROL` | `0xE0000` | — | NOC 低功耗（IRIS2 非 `_1` 才用） | `:123` |
| `AON_MVP_NOC_LPI_STATUS` | `0xE0004` | — | bit0 = qaccept | `:124` |

**NOC 错误日志**（出错才读，`__noc_error_info_iris2`，`hfi_iris2.c:326-361`）：
`0x11200`(SWID_LOW) `0x11204`(SWID_HIGH) `0x11208`(MAINCTL_LOW)
`0x11210`(ERRVLD_LOW) `0x11218`(ERRCLR_LOW) `0x11220/0x11224`(ERRLOG0)
`0x11228/0x1122C`(ERRLOG1) `0x11230/0x11234`(ERRLOG2) `0x11238/0x1123C`(ERRLOG3)。

### 1.6 ucregion 与队列环

写寄存器顺序（`__setup_ucregion_memory_map_iris2`，`hfi_iris2.c:154-174`）：

```
UC_REGION_ADDR = qtable_pa
UC_REGION_SIZE = SHARED_QSIZE
QTBL_ADDR      = qtable_pa
QTBL_INFO      = 0x01
SFR_ADDR       = sfr_pa          (若为 0 则不写)
MMAP_ADDR      = qdss_pa         (若为 0 则不写)
VCICMDARG0/1   = qtable_va 低/高 (仅调试)
```

尺寸公式（`hfi_common.h:87-107`）：

```
QTBL_TABLE = sizeof(qtbl_header) + 3 * sizeof(qhdr)
QUEUE_SIZE = 1024 * 50 * MAX_PARALLEL_CLNTS
QUEUE      = ALIGN(QTBL_TABLE + QUEUE_SIZE * 3, 4096)
SHARED_QSIZE = ALIGN(4096 + QUEUE + 4096, 1 MiB)      ← 整体按 1 MiB 对齐
```

常量：`VIDC_IFACEQ_NUMQ = 3`（CMDQ 0 / MSGQ 1 / DBGQ 2，`hfi_common.h:34-37`）、
`VIDC_IFACEQ_MAX_BUF_COUNT = 50`（`:38`）、`VIDC_IFACEQ_MAX_PKT_SIZE = 1024`（`vidc_hfi.h:366`）、
`qdss/sfr` 各 4096 B（`hfi_common.h:97-98`）。
队列头字段：`hfi_common.h:47-70`（`qtbl_version=0`、`qhdr_status/start_addr/type/q_size/pkt_size/...`）。

### 1.7 固件（PAS 9）

| 项 | 值 | 出处 |
|---|---|---|
| `qcom,pas-id` | `9` | `fdt.dts:7336` |
| `qcom,firmware-name` | `venus` | `fdt.dts:7342` |
| `memory-region` | `pil_video_region`（phandle `0x9c`） | `fdt.dts:7343` |
| 代理 regulator | `vdd` → `mvs0c_gdsc`（`0x9b`） | `fdt.dts:7328` |
| 代理时钟 | `xo` / `core` 200 MHz / `ahb` 200 MHz | `fdt.dts:7331-7335` |
| 代理超时 | `100 ms` | `fdt.dts:7341` |

启动落点（`__boot_firmware_iris2`，`hfi_iris2.c:391-421`）：
`CTRL_INIT(0xAA0048) = BIT(0)` → 轮询 `CTRL_STATUS(0xAA004C)` 至非 0（5000 × 50–100 µs）；
`(status & 0xFE) == 0x4` ⇒ `invalid setting for UC_REGION`；
成功尾部：`H2XSOFTINTEN(0xAA0148) = 1`、`X2RPMh(0xAA0168) = 0`。

### 1.8 SMMU（只碰非安全 SID）

`apps_smmu@15000000`：`#iommu-cells = <2>`（`fdt.dts:11848-11851`）。

| SID | 掩码 | 名字 | vmid | 用不用 |
|---|---|---|---|---|
| `0x2100` | `0x400` | `venus_ns` | — | ✅ |
| `0x2104` | `0x400` | venus secure | `0x0b` | ❌ |
| `0x2101` | `0x404` | venus secure | `0x09` | ❌ |
| `0x2103` | `0x400` | venus secure | `0x0a` | ❌ |

出处：`fdt.dts:37627`（`iommus = <0x47 0x2100 0x400>`）及其后三条同构分组。
`0x47` = `apps_smmu` phandle。

### 1.9 HFI 协议版本

**没有固定版本号常量。** 版本是**向固件问**的：
`HFI_PROPERTY_SYS_IMAGE_VERSION` = `HFI_PROPERTY_SYS_COMMON_START + 0x006`
（域基 `HFI_DOMAIN_BASE_COMMON`，`vidc_hfi_helper.h:19-27, 213`）。
启动命令 `HFI_CMD_SYS_INIT`（`vidc_hfi_helper.h:798`）。
⇒ 判据是"取回 image version **字符串**"，不是"等于某个数"。

---

## 2. 21H461 侧事实（用户态 / kext）

**全部结论已固化在** [`../../../package/drivers/Video/include/AppleD5500Abi.h`](../../../package/drivers/Video/include/AppleD5500Abi.h)，
本文件只记**出处与复现方法**，不重复结构体定义。

| 事实 | 出处 |
|---|---|
| 服务名 `"AppleD5500"` | `AppleD5500Abi.h` 头注释；来自 `_AppleD5500CheckPlatform` 的 literal pool |
| 属性名 `"HEVCSupported"`（布尔门控 H.264/HEVC） | 同上，`IORegistryEntryCreateCFProperty` + `CFBooleanGetValue` |
| defaults 域 `com.apple.AppleD5500Framework`，键 `H3_MSVDX_UseAsyncDecode` / `H3_MSVDX_PowerMode` | `_AppleD5500OpenConnection` 的 literal |
| 8 条 selector 尺寸 `0x110/0x48`、`0x4/0x84`、`0x858/0x410`、`0x8/0x4`、`0x4/0x4`、`0x18/0x4`、`0x4/0x4`、`0x10/0x4` | 用户态 `H264H8.videodecoder` 的 `IOConnectCallStructMethod` 实参 **×** kext `D5500_dc.bin` 的 `__DATA_CONST+0xfe0` 派发表，两侧逐字节一致 |
| `codecType`：`(t & ~1u) == 2` ⇒ HEVC，否则 H.264 | `AppleD5500InitializeDecoder` 实参块首 u32 的 `and/cmp/b.ne` 序列 |
| sel 7 是 `IOConnectCallAsyncMethod`（`wakePort` + 8 × `reference`） | `D5500FrameReceiver::AddIODispatcherToRunLoop` |

**21H461 只有 `com.apple.driver.AppleD5500` 220.6.1 一个硬件解码 kext**，
UserClient 为 `AppleD5500UserClient`。**无 `AppleAVD` / `AppleVXD` / `ParavirtDriver`。**
⇒ paravirt 路线在 21H461 不可行（sheng/SM8550 的经验**不能**照搬）。

### 复现路径（下次谁要重验，照这个走）

1. 从 21H461 IPSW 解出 `dyld_shared_cache`，抽 `H264H8.videodecoder`（arm64，符号未去）；
2. 反汇编所有 `bl _IOConnectCallStructMethod` 的**前一条**：`w3` = structInputSize；
   调用后 `str w?, [sp+…]` 里存的是 structOutputSize；
3. 抽 `AppleD5500` kext 的 `__DATA_CONST`，在 `+0xfe0` 起按 `0x18` 步长读 8 条
   `IOExternalMethodDispatch`，逐条与第 2 步对齐；
4. 任一不一致 ⇒ **以 kext 为准**（内核派发层先拒，用户态尺寸写错只会在运行时收到
   `kIOReturnBadArgument`，不会崩，很容易漏测）。

---

## 3. 上屏侧事实（`IOSurface` / DPU）

| 事实 | 出处 |
|---|---|
| `uploadSurface` 在 **seed 未变**时**整帧早退** | `UniXNU/drivers/AdrenoMetal/OfflineMetalFrontend.mm:311`（`if(self.surfaceSeedValid && seed==self.surfaceSeed)return;`） |
| seed 由 `IOSurfaceLock` 取出；下载后回写 `IOSurfaceGetSeed` | 同文件 `:310`、`:336` |
| KMD 侧注册 seed 来源 | `NativeBridgeMetalFrontend.mm:1480`（`nmb_buffer_set_surface_seed_source`）、`:1813`（`surfaceSeed()`） |
| YCbCr→RGB 走 compute kernel，**并发上限 3** | `UniXNU/drivers/AdrenoMetal/bridge/NativeMetalYCbCr.rs:20`（`MAX_IN_FLIGHT_YCBCR = 3`） |
| 转换 kernel 是 AIR 内嵌 | 同文件 `YCBCR_CONVERT_AIR`（`shaders/ycbcr_convert.ll`） |
| DPU 零拷贝直扫已开 | `board.toml:183` = `"dpu-scanout=2"` |
| 当前刷新率策略 60 Hz（**面板原生 120**） | `board.toml:172` = `"vsync=60"`、`:173` `"vsync-fixed=1"`；勘正见 `modules/display/notes.md` §2.5 |
| DPU SID 必须**带掩码**匹配才能命中 ABL 预建 SMR | `_work/index.md` 焦点（`0x0820` / 掩码 `0x402` / bank 4）——同一条教训适用于 Venus |

---

## 4. 参考实现（只读）

| 参考 | 能拿什么 | 不能拿什么 |
|---|---|---|
| `refs/dagu/Xiaomi_Kernel_OpenSource/techpack/video/msm/vidc/` | **全部寄存器偏移、上电顺序、ucregion 布局、PAS 流程的权威出处** | 它是 Linux 驱动，不能直接编；GPL 代码不并入本仓（只抄**事实**） |
| `refs/other/SM8550_UniXNU-sheng-UniXNU/drivers/QcomIris/` | IOKit 侧的分层套路：`include/ src/ kernel/ tests/` + `tests/kernel-stub/` + `tools/check.sh`；`HFI_PROP_DECODE_ORDER_OUTPUT = 0x0300015b` 的用法 | **SM8550 是 IRIS3，寄存器不同**；而且它走 paravirt |
| `package/drivers/Adreno650/` | PAS/SCM 调用样板（`kernel/zap/A650Zap.cpp`）、`.incbin` 嵌入法、ISR 坑、`tests/run-host-tests.sh` 形态 | 不能共享代码（不同硬件域） |

---

## 5. 待钉死的事实（M1/M2 要回来填的坑）

| # | 未知 | 怎么钉 |
|---|---|---|
| U1 | 本板 `venus.mdt` 的段表与总大小（是否 ≤ 5 MiB） | 提取后读 `.mdt` 头，记进本文件 §1.7 |
| U2 | `SHARED_QSIZE` 的实际值（依赖 `MAX_PARALLEL_CLNTS`） | M1 打印出来，回填 §1.6 |
| U3 | 固件 image version 字符串 | M2 取回后回填 §1.9 |
| U4 | 本固件是否支持 `HFI_PROP_DECODE_ORDER_OUTPUT`（`0x0300015b`） | M2 读 caps，回填 §1.9 |
| U5 | `IRIS2` 还是 `IRIS2_1`（决定 AON NOC 步骤走不走） | `kona_data.vpu_ver = VPU_VERSION_IRIS2`（`msm_vidc_platform.c:1917`）⇒ **非 `_1`，AON 步骤要走**；但要在真机上确认 `AON_MVP_NOC_LPI_STATUS` bit0 能等到 |
| U6 | NV12 输出的实际 stride/scanline 与 `IOSurface` 期望是否一致 | M4 首帧量出来，回填 §3 |
| U7 | HEVC 与 H.264 的 DPB 需求差异（影响 buffer 池深度） | M3 读 buffer requirements |

---

## 6. 交叉引用

- 计划 / 里程碑 / 判据 / 风险：[`../../../package/drivers/Video/PLAN.md`](../../../package/drivers/Video/PLAN.md)
- 架构 / ABI / 数据通路 / 目录分层：[`../../../package/drivers/Video/ARCHITECTURE.md`](../../../package/drivers/Video/ARCHITECTURE.md)
- ABI 头：[`../../../package/drivers/Video/include/AppleD5500Abi.h`](../../../package/drivers/Video/include/AppleD5500Abi.h)
- 设备树：[`../../../dts/dagu.dts`](../../../dts/dagu.dts)（`:54` carveout、`:119` `&{/soc}`、`:131` videocc、`:156` vidc、`:182` venus）
- 显示侧证据方法：[`../display/notes.md`](../display/notes.md)
- GPU 同类硬件取证体例：[`../gpu/known-facts.md`](../gpu/known-facts.md)
