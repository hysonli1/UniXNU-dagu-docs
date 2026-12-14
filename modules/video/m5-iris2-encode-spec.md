# M5.0 SM8250 (kona) IRIS2 硬件编码 HFI 与缓冲规范（源码实证）

所有数据均已与源码核实，公式也已用内核代码的逐字 C 编译副本重新计算（与一份独立的 Python 计算完全一致）。以下是完整规范。

---

# M5.0 SM8250 (kona) IRIS2 编码 HFI 规范 — 只读提取

**基线事实 [F]**：在本内核树中，kona **就是 IRIS2**，不是旧的 “venus/HFI-3xx”：
- `msm_vidc_platform.c:1917` → `kona_data.vpu_ver = VPU_VERSION_IRIS2`，`num_vpp_pipes = 0x4`（`msm_vidc_platform.c:1918`）
- `msm_vidc_buffer_calculations.c:642` → `if (vpu == VPU_VERSION_IRIS2 || IRIS2_1)` 才装配内部缓冲计算器
- 包化只有一套：`hfi_packetization.c:762-786` 单个 `hfi_default` 表，`hfi_get_pkt_ops_handle()` 只认 `HFI_PACKETIZATION_4XX`

⇒ **编码与解码共用同一套 id 空间与包布局，只有 domain/codec 字段和“哪条缓冲变体”不同。** 这是后面所有结论的根。

---

## 表 1 — `SESSION_INIT`、domain 与 codec id

### 1.1 包体 [F] `vidc_hfi.h:389-393` / 本仓 `Iris2HfiTypes.h:640-646`
`HfiCmdSysSessionInit`，20 字节：

| off | 字段 | 值 |
|---|---|---|
| 0 | size | **20** |
| 4 | packet_type | **0x00010007**（`HFI_CMD_SYS_SESSION_INIT`，`vidc_hfi_helper.h:786`）|
| 8 | sid | 客户端给的 session id |
| 12 | session_domain | 见 1.2 |
| 16 | session_codec | 见 1.3 |

### 1.2 domain [F] `vidc_hfi_helper.h:16-19`
| 宏 | 值 |
|---|---|
| `HFI_VIDEO_DOMAIN_ENCODER` | **0x1** |
| `HFI_VIDEO_DOMAIN_DECODER` | **0x2** |

⚠️ 不是 HAL 枚举（`vidc_hfi_api.h:92` `HAL_VIDEO_DOMAIN_DECODER = BIT(2) = 4`）。编码器只改这一个 u32：`1` 而不是 `2`。本仓 `EncodeSessionInit(out,cap,sid,domain,codec)` 已参数化（`Iris2HfiPacket.cpp:212`），**无需改动**。

### 1.3 真机 `enc=0x0000b002` 逐位解码 [F] `vidc_hfi_helper.h:73-80`
| bit | 掩码 | 宏 | 含义 |
|---|---|---|---|
| 1 | 0x00000002 | `HFI_VIDEO_CODEC_H264` | H.264 |
| 12 | 0x00001000 | `HFI_VIDEO_CODEC_VP8` | VP8 |
| 13 | 0x00002000 | `HFI_VIDEO_CODEC_HEVC` | HEVC |
| 15 | 0x00008000 | `HFI_VIDEO_CODEC_TME` | TME |

`0xB002 = 0x8000|0x2000|0x1000|0x0002` ⇒ **H.264 + VP8 + HEVC + TME**，解完，无剩余位。

[I] **VP8 出现在编码掩码里而不是解码掩码里是正常的**：`msm_venc.c` 有 VP8 编码路径（`vp8e_calculators`，`msm_vidc_buffer_calculations.c:383`），而解码侧 VP8 与 VP9 分开列。TME 是“模板匹配引擎”辅助编码器，不产出独立码流。**结论：编码可用 codec 只有 0x2(H.264) 与 0x2000(HEVC)**，与掩码一致；不要因为 `enc` 掩码带 VP8 就以为需要 VP8 支持。

### 1.4 编码器 SESSION_INIT 与解码器 `SESSION_INIT` 的精确差别 [F]
| 项 | 解码器 | 编码器 |
|---|---|---|
| packet_type | 0x00010007 | 0x00010007 |
| size | 20 | 20 |
| session_domain | 0x2 | **0x1** |
| session_codec | 0x2 / 0x2000（取 INPUT 端口 fourcc，`msm_vidc_common.c:3239-3241`） | 0x2 / 0x2000（取 **OUTPUT** 端口 fourcc，`msm_vidc_common.c:3242-3244`） |

**没有任何其他字段差异。** 不存在独立的 `HFI_SESSION_TYPE_ENC` 概念——本树里 session 类型只体现为 domain 值 [F]。

---

## 表 2 — 最小必需 `SET_PROPERTY` 序列与逐字节载荷

**包外壳 [F]** `vidc_hfi.h` / `Iris2HfiTypes.h:663-670`：
`HfiCmdSessionSetProperty`，头 20 字节 = `size | 0x00011001 | sid | num_properties | rg_property_data[]`，`size = 20 + Σ(4 + payload_len)`。每条属性在 `rg_property_data` 里是 `[u32 prop_id][payload…]`，**没有单独的长度字**。`msm_venc.c` 每次只发一条（`num_properties=1`）。

**顺序 [F]** 取自 `msm_venc.c:4657-4800` 的 `msm_venc_set_properties()` 实际调用次序（不是猜测的“推荐顺序”）。下面“序”列即该函数内的相对位置。

| 序 | 属性 | hex ID | 载荷结构 / 总长 | 128×128 实参 | 1920×1080 实参 |
|---|---|---|---|---|---|
| 1 | `HFI_PROPERTY_PARAM_FRAME_SIZE` (INPUT) | **0x00001001** `helper:222` | `HfiFrameSize{buffer_type,width,height}` **12B** (`helper:642-646`) | 1,128,128 | 1,1920,1080 |
| 2 | `HFI_PROPERTY_PARAM_FRAME_SIZE` (OUTPUT) | **0x00001001** | 同上 12B | **2**,128,128 | **2**,1920,1080 |
| 3 | `HFI_PROPERTY_CONFIG_FRAME_RATE` | **0x00002001** `helper:261` | `HfiFrameRate{buffer_type,frame_rate}` **8B** (`helper:501-504`) | **2**, 30<<16 | **2**, 30<<16 |
| 4 | `HFI_PROPERTY_PARAM_UNCOMPRESSED_FORMAT_SELECT` | **0x00001003** `helper:226` | `HfiUncompressedFormatSelect{buffer_type,format}` **8B** (`helper:712-715`) | **1**, **0x2** | **1**, **0x2** |
| 5 | `HFI_PROPERTY_PARAM_UNCOMPRESSED_PLANE_ACTUAL_CONSTRAINTS_INFO` | **0x00201002** `hfi.h:117` | `{buffer_type,num_planes,plane[2]}` **40B** (`hfi.h:300-304`) | 见 2.1 | 见 2.1 |
| 6 | `HFI_PROPERTY_PARAM_WORK_MODE` | **0x00001015** `helper:252` | `HfiVideoWorkMode{u32}` **4B** (`helper:656-658`) | **1** (CBR) | **1** (CBR) |
| 7 | `HFI_PROPERTY_PARAM_WORK_ROUTE` | **0x00001017** `helper:256` | `HfiVideoWorkRoute{u32}` **4B** (`helper:660-662`) | **4** | **4** |
| 8 | `HFI_PROPERTY_PARAM_PROFILE_LEVEL_CURRENT` | **0x00001005** `helper:230` | `HfiProfileLevel{profile,level}` **8B** (`helper:586-589`) | H264: 0x2/0x800 | H264: 0x2/0x800 |
| 9 | `HFI_PROPERTY_PARAM_VENC_RATE_CONTROL` | **0x02005004** `helper:293` | **裸 u32**（无结构体，`msm_venc.c:2587-2588 sizeof(u32)`） | **0x01000005** CBR_CFR | 同 |
| 10 | `HFI_PROPERTY_CONFIG_VENC_TARGET_BITRATE` | **0x02006001** `helper:358` | `HfiBitrate{bit_rate,layer_id}` **8B** (`helper:412-415`) | 512000, 0 | 8000000, 0 |
| 11 | `HFI_PROPERTY_PARAM_NAL_STREAM_FORMAT_SELECT` | **0x0000100B** `helper:242` | `HfiNalStreamFormatSelect{u32}` **4B** (`helper:576-578`) | **1** (STARTCODES) | **1** |
| 12 | `HFI_PROPERTY_CONFIG_VENC_IDR_PERIOD` | **0x02006002** `helper:360` | `HfiIdrPeriod{u32}` **4B** (`helper:538-540`) | 1 | 1 |
| 13 | `HFI_PROPERTY_CONFIG_VENC_INTRA_PERIOD` | **0x02006003** `helper:362` | `HfiIntraPeriod{pframes,bframes}` **8B** (`helper:546-549`) | 30, 0 | 30, 0 |
| 14 | `HFI_PROPERTY_CONFIG_VENC_SYNC_FRAME_SEQUENCE_HEADER` | **0x02006008** `helper:368` | `HfiEnable{u32}` **4B** (`helper:471-473`) | **1** | **1** |
| 15 | `HFI_PROPERTY_PARAM_BUFFER_COUNT_ACTUAL` (INPUT) | **0x00201001** `hfi.h:115` | `HfiBufferCountActual{type,actual,min_host}` **12B** (`hfi.h:245-249`) | 1,4,4 | 1,4,4 |
| 16 | `HFI_PROPERTY_PARAM_BUFFER_COUNT_ACTUAL` (OUTPUT) | **0x00201001** | 同上 12B | **2**,4,4 | **2**,4,4 |
| 17 | `HFI_PROPERTY_PARAM_BUFFER_SIZE_MINIMUM` (OUTPUT) | **0x0020100C** | `HfiBufferSizeMinimum{type,size}` **8B** (`hfi.h:251-254`) | 2, 49152 | 2, 1568768 |
| 18 | `HFI_PROPERTY_CONFIG_VENC_REQUEST_SYNC_FRAME` | **0x02006004** `helper:364` | **NULL payload, len 0**（`msm_venc.c:2519-2520`）| 强制 IDR 时发 | 同 |

`msm_venc.c:2520` 是硬证据：[F] `call_hfi_op(..., HFI_PROPERTY_CONFIG_VENC_REQUEST_SYNC_FRAME, NULL, 0)` —— 该属性**没有载荷**，只发 `[id]` 4 字节，`size = 20+4 = 24`。

### 2.1 `UNCOMPRESSED_PLANE_ACTUAL_CONSTRAINTS_INFO` 是否需要？ [F]+[I]

[F] 内核在编码路径上 **确实会发**：`msm_venc.c:2089-2103` → `msm_comm_set_color_format_constraints(inst, HAL_BUFFER_INPUT, …)` → `msm_vidc_common.c:7434` 发该属性，`buffer_type = HFI_BUFFER_INPUT`。

[F] 字段来源 `msm_vidc_common.c:7400-7428`：
`plane[0].stride_multiples = VENUS_Y_STRIDE(hfi_fmt,1)`、`min_plane_buffer_height_multiple = VENUS_Y_SCANLINES(hfi_fmt,1)`，UV 同理；`max_stride/ buffer_alignment` 来自 `enc_pix_format_constraints[]`（`msm_venc.c:1061-1090`，NV12 条目 `y_max_stride=16384`）。
**关键**：`msm_media_info.h:7-13` 在 64 位构建下 `NV12_STRIDE_ALIGNMENT=512, NV12_SCANLINE_ALIGNMENT=512`，所以 `VENUS_Y_STRIDE(NV12,1)=512`、`VENUS_Y_SCANLINES(NV12,1)=512`、UV scanlines `=ALIGN(1,256)=256`。

⇒ 内核 arm64 上该属性实际发出的是 **512 / 512 / 512 / 256**，`max_stride=16384`，`buffer_alignment=256`。

[I] 对 MVP：**可以省略**（固件对它缺失表现宽容的概率高——它只是“声明我将提交什么几何”），但**推荐发**，因为它同时是“我按 512 对齐布局”的书面声明，能消除表 3.3 里输入缓冲几何的二义性。省略后若首帧偏色/斜切，第一件事就是把它加回来。

### 2.2 输入到底能不能直接用线性 NV12？——**能，直接支持，不需要 UBWC** [F]

| 事实 | 证据 |
|---|---|
| 线性 NV12 的线上格式码就是 **`HFI_COLOR_FORMAT_NV12 = 0x02`**（无 UBWC 基址） | `vidc_hfi_helper.h:690`；UBWC 基址 `0x8000`（`:687`），故 UBWC 变体是 `0x8002` |
| `V4L2_PIX_FMT_NV12` 和 `V4L2_PIX_FMT_NV12_512` **都映射到同一个 0x2** | `msm_vidc_common.c:980-988` |
| 编码器输入端口 NV12 是正规路径：`enc_pix_format_constraints[]` 有独立 `V4L2_PIX_FMT_NV12` 条目 | `msm_venc.c:1078-1090` |
| `COLOR_FMT_NV12_128` **不是 HFI 属性值**，它是 Venus 缓冲几何枚举（决定 stride/scanlines），与线上格式码无关 | `msm_media_info.h:107`、`:844-847` |

⇒ **`COLOR_FMT_NV12_128` 与 `HFI_COLOR_FORMAT_NV12` 不是二选一，是两个层次**：格式码恒为 `0x2`；`NV12_128` 只是“128/32/16 对齐”的一种几何方案。本仓 `Iris2BufferCalc.h:26-44` 的注释把这一点写对了。

### 2.3 `BUFFER_MODE`（STATIC vs DYNAMIC）[F]

`HFI_PROPERTY_PARAM_BUFFER_ALLOC_MODE` = **0x00201008**，载荷 `HfiBufferAllocMode{buffer_type,buffer_mode}` **8B**（`Iris2HfiTypes.h:963-967`）。
枚举：`HFI_BUFFER_MODE_STATIC = 0x01000001`、`RING = 0x01000002`、`DYNAMIC = 0x01000003`（`vidc_hfi.h:51-53`，本仓 `Iris2HfiTypes.h:349-353`）。

[F] **kona 编码路径根本不发这条属性**：全树 grep `HFI_PROPERTY_PARAM_BUFFER_ALLOC_MODE` 只有 vdec 侧用到（本仓注释 `Iris2HfiTypes.h:206-211` 也这么记）。⇒ **MVP 不发**，用 STATIC 语义（一次性 SET_BUFFERS 全部缓冲）。

### 2.4 `WORK_MODE` 到底 1 还是 2？— 由 RC 模式决定 [F]

`msm_vidc_clocks.c:1395-1401`（`msm_vidc_decide_work_mode_ar50`，IRIS2 共用）：
```
编码器：默认 WORKMODE_1
若 rc_type ∈ {VBR, MBR, MBR_VFR, CQ} → WORKMODE_2
```
⇒ [F] **CBR / CBR_VFR / RC_OFF ⇒ 1；VBR / MBR / CQ ⇒ 2**。这条**直接影响 SCRATCH 大小**（表 3，差 3~2 倍），是本任务第二号坑。

### 2.5 `WORK_ROUTE` [F] `msm_vidc_clocks.c:1300-1345`
默认 **4**；仅当 `IRIS2_1` → 1，或（编码器且 `MULTI_SLICE_MODE==MAX_BYTES` / VP8 / legacy-cbr）→ 1。
⇒ kona + CBR + 无按字节切片 ⇒ **4**。

### 2.6 `FRAME_RATE` 是 Q16.16 — 确认 [F]
`msm_venc.c:2060` `if (inst->clk_data.frame_rate >> 16 > fps_max)` ⇒ 高 16 位是 fps；`frame_rate.frame_rate = inst->clk_data.frame_rate`（`:2067`）。
⇒ **30 fps = `0x001E0000` = 1966080**。发 `30` 会被当成 0.0004 fps。

### 2.7 `RATE_CONTROL` 枚举 [F] `vidc_hfi.h:290-297`
| 宏 | 值 | `msm_venc.c` 映射 |
|---|---|---|
| `HFI_RATE_CONTROL_OFF` | 0x01000001 | RC_OFF / LOSSLESS |
| `HFI_RATE_CONTROL_VBR_VFR` | 0x01000002 | — |
| `HFI_RATE_CONTROL_VBR_CFR` | 0x01000003 | VBR |
| `HFI_RATE_CONTROL_CBR_VFR` | 0x01000004 | CBR_VFR |
| **`HFI_RATE_CONTROL_CBR_CFR`** | **0x01000005** | **CBR（推荐 MVP）** |
| `HFI_RATE_CONTROL_MBR_CFR` | 0x01000006 | MBR |
| `HFI_RATE_CONTROL_MBR_VFR` | 0x01000007 | — |
| `HFI_RATE_CONTROL_CQ` | 0x01000008 | CQ（**仅 HEVC**，`msm_venc.c:1523-1526`） |

### 2.8 `INTRA_PERIOD` 字段布局 [F] `vidc_hfi_helper.h:546-549`
```
struct hfi_intra_period { u32 pframes; u32 bframes; };   // 8 bytes
```
赋值来源 `msm_venc.c:2462-2468`：`pframes = GOP_SIZE`、`bframes = B_FRAMES`。
同时 **`IDR_PERIOD` 恒为 1**（`msm_venc.c:2287`，仅 H264/HEVC）——两个都发，语义是“每 1 个 IDR 之后有 pframes 个 P”。
⇒ MVP（全 I 或 IPPPP）：`{pframes=30, bframes=0}`；纯 IDR 调试用 `{0,0}`（注意 `msm_venc.c:2470-2476` 禁止**运行中**从 IPPP 切到 All-Intra，初始化时设 0,0 合法）。

### 2.9 `PREPEND_SPSPPS_TO_IDR` = `SYNC_FRAME_SEQUENCE_HEADER` [F]
`msm_venc.c:3482-3500`：V4L2 的 `V4L2_CID_MPEG_VIDEO_PREPEND_SPSPPS_TO_IDR` 原样映射为 `HFI_PROPERTY_CONFIG_VENC_SYNC_FRAME_SEQUENCE_HEADER`，载荷 `struct hfi_enable{enable}` 4 字节。
⇒ **就是这个属性，没有第二个名字**。表现为“SPS/PPS 拼进 IDR 同一缓冲返回”（见 4.4）。

### 2.10 `BUFFER_COUNT_ACTUAL` / `BUFFER_SIZE_MINIMUM` 的值从哪来 [F]
| 缓冲 | count_min | count_actual | 依据 |
|---|---|---|---|
| INPUT | **4**（`MIN_INPUT_BUFFERS`，`msm_vidc_buffer_calculations.c:14`） | 4 + extra | `:679-681` |
| OUTPUT | **4**（`MIN_ENC_OUTPUT_BUFFERS`，`:37`） | 4 + extra | `:739` |
[I] `extra` 来自 DCVS（`DCVS_ENC_EXTRA_INPUT_BUFFERS 4`，`msm_vidc_buffer_calculations.h:11`），只在 DCVS 启用时非零；MVP 无 DCVS ⇒ **actual = min = min_host = 4**。

`BUFFER_SIZE_MINIMUM` [F]：`msm_vidc.c:838-844` 只在 **OUTPUT** 上发，值取 `f->fmt.pix_mp.plane_fmt[0].sizeimage`，而编码输出的 sizeimage 就是 `msm_vidc_calculate_enc_output_frame_size()`（表 3.4）。

---

## 表 3 — kona 编码内部缓冲公式（逐字）与精确数值

### 3.0 常量 [F]
| 常量 | 值 | 出处 |
|---|---|---|
| `VENUS_DMA_ALIGNMENT` | **256** | `msm_vidc_buffer_calculations.c:79`（`BUFFER_ALIGNMENT_SIZE(x)=x`，`:77`）|
| `kona num_vpp_pipes` | **4** | `msm_vidc_platform.c:1918` |
| `HFI_MAX_COL_FRAME` | **6** | `msm_vidc_buffer_calculations.c:267` |
| `HFI_VENUS_VPPSG_MAX_REGISTERS` | **2048** | `:270` |
| `HFI_IRIS2_ENC_PERSIST_SIZE` | **102400** | `:265` |
| `NUM_MBS_480P` | `40*30 = 1200` | `:276` |
| `NUM_MBS_4k` | `256*144 = 36864` | `:278` |
| 内部缓冲对齐 | **256**，count=1 | `:597-602` |

### 3.1 哪些内部缓冲需要、哪些是 0 [F]
`msm_vidc_get_encoder_internal_buffer_sizes()`（`msm_vidc_buffer_calculations.c:512-605`）只为 4 个类型填 size：

| HAL 类型 | HFI 值 | 编码器是否用 | 计算器 |
|---|---|---|---|
| `HAL_BUFFER_INTERNAL_SCRATCH` | **0x6** `helper:178` | ✅ | `calculate_enc_scratch_size` |
| `HAL_BUFFER_INTERNAL_SCRATCH_1` | **0x7** `helper:179` | ✅ | `calculate_h264e/h265e_scratch1_size` |
| `HAL_BUFFER_INTERNAL_SCRATCH_2` | **0x8** `helper:180` | ✅ | `calculate_enc_scratch2_size` |
| `HAL_BUFFER_INTERNAL_PERSIST` | **0x4** `helper:176` | ✅ = **102400** | `calculate_enc_persist_size` (`:1930-1933`) |
| `HAL_BUFFER_INTERNAL_PERSIST_1` | 0x5 | ❌ 编码器**不用**（只有解码器用，`:445-450`） | — |
| `HAL_BUFFER_INTERNAL_RECON` | 0x9 | ❌ 无 size 计算 | — |
| `HAL_BUFFER_INTERNAL_BIN` | — | **本树不存在此类型** | — |

⚠️ [F] 一个**必须知道的内核怪癖**：`PERSIST` 分支在 `:591-594` 只赋 `buffer_size`，**没有**置 `valid_buffer_type = true`，所以 `buffer_alignment`/`buffer_count_actual` 不被强制成 256/1；它沿用固件 `GET_PROPERTY BUFFER_REQUIREMENTS` 返回的 count。⇒ [I] 我们自算时按 **count=1, size=102400, align=256** 提交是安全的。

### 3.2 `SCRATCH`（编码器通用，`msm_vidc_buffer_calculations.c:1440-1475`）逐字

```c
aligned_width  = ALIGN(width,  lcu_size);          // H264:16  HEVC:32
aligned_height = ALIGN(height, lcu_size);
bitstream_size = msm_vidc_calculate_enc_output_frame_size(inst);   // 见 3.4
bitstream_size = ALIGN(bitstream_size, 256);
if (work_mode == HFI_WORKMODE_2) {
    total_bitbin_buffers = 3;
    bitbin_size = bitstream_size * 17 / 10;
    bitbin_size = ALIGN(bitbin_size, 256);
} else {
    total_bitbin_buffers = 1;
    bitstream_size = aligned_width * aligned_height * 3;
    bitbin_size = ALIGN(bitstream_size, 256);
}
if (aligned_width*aligned_height >= 7680*4320) size_singlePipe = bitbin_size / 4;
else if (num_vpp_pipes > 2)                    size_singlePipe = bitbin_size / 2;
else                                            size_singlePipe = bitbin_size;
if (rc_type == RATE_CONTROL_LOSSLESS) size_singlePipe <<= 1;
size_singlePipe = ALIGN(size_singlePipe, 256);
sao_bin_buffer_size = (64 * (((width + 32) * (height + 32)) >> 10)) + 384;
padded_bin_size = ALIGN(size_singlePipe, 256);
size_singlePipe = sao_bin_buffer_size + padded_bin_size;
size_singlePipe = ALIGN(size_singlePipe, 256);
bitbin_size = size_singlePipe * num_vpp_pipes;
size = ALIGN(bitbin_size, 256) * total_bitbin_buffers + 512;
```
（`h264e` 传 `lcu=16`；`h265e` 传 `lcu=32`，`:1477-1491`）

### 3.3 `SCRATCH_1`（`:1637-1791` + `:1787-1800` 的入口）
H.264 入口：`lcu=16, is_h265=false`；HEVC：`lcu=32, is_h265=true`；`num_ref` 来自 `msm_vidc_get_num_ref_frames()`（`:471-510`：无 B 帧、无 LTR、无分层 ⇒ **1**）。

关键子项（全部 `BUFFER_ALIGNMENT_SIZE(x)==x`）：
```
width_lcu = ceil(w/lcu); height_lcu = ceil(h/lcu); frame_num_lcu = 两者积
width_coded = width_lcu*lcu; height_coded = height_lcu*lcu
num_LCUMB = (height_coded/lcu) * ((width_coded + lcu*8)/lcu)
line_buf_data_size = ALIGN(bd*width_coded+1024,256)*1 + ALIGN((bd*width_coded+1024)>>1,256)*2
leftline_buf_ctrl_size = is_h265 ? ((height_coded+32)/32*4*16) : ((height_coded+15)/16*5*16)
    if pipes>1: +=512; = ALIGN(...,512)*pipes
col_mv_buf_size = is_h265 ? 16*((frame_num_lcu<<2)+32)
                          : 3*16*(width_lcu*height_lcu+32)
    = ALIGN(col_mv,256) * (num_ref+1)
se_stats_bufsize: if w_c*h_c > 4096*2160 → 0
                  elif w_c*h_c > 1920*1088 → (40*4*frame_num_lcu + 512)
                  else                    → (1024*frame_num_lcu + 512)
    = ALIGN(se,256) * 2
h265e_colrcbuf_size = ((width_mb+7)>>3)*16*2*height_mb
    if pipes>1: ALIGN(,256)*pipes ; then ALIGN(,256)*6
h265e_framerc_bufsize = is_h265 ? 256+16*(14+(((height_coded>>5)+7)>>3))
                                : 256+16*(14+(((height_coded>>4)+7)>>3))
    *=6 ; if pipes>1: ALIGN(,256)*pipes ; then ALIGN(,512)*6
固定项: bse_slice=196608, bse_reg=16384, vpp_reg=163840, lambda_lut=2816,
        slice_cmd=20480, sps_pps_hdr=6144, tail const=1024
```
末尾一次性相加（`:1777-1790`），无额外对齐。

### 3.4 `SCRATCH_2`（`:1907-1926` + `hfi_iris2_enc_dpb_buffer_size` `:1856-1904`）
```c
size = hfi_iris2_enc_dpb_buffer_size(w,h,ten_bit);   // 8bit 分支
size = size * (num_ref + 1) + 4096;
// 8bit dpb:
aligned_h = ALIGN(h,32); chroma_h = ALIGN(h>>1,32); aligned_w = ALIGN(w,128);
meta_stride  = ALIGN((w+31)/32, 64);
meta_buf_h   = ALIGN((h+7)/8, 16);
meta         = ALIGN(meta_stride*meta_buf_h, 4096);
size = (aligned_h+chroma_h)*aligned_w + meta + meta;   // Y 与 UV 各一份 meta
```
（`downscale && (rotation||flip)` 才再加一项，`:1915-1923`；MVP 无缩放/旋转 ⇒ 不触发）

### 3.5 `msm_vidc_calculate_enc_output_frame_size()`（`:1024-1072`）逐字
```c
width  = ALIGN(w,32); height = ALIGN(h,32);
mbs    = ((width+15)>>4) * ((height+15)>>4);
frame_size = width*height*3;
if (rc_type==CQ || grid || image) goto done;
if (mbs <= NUM_MBS_480P /*1200*/)  ;              // 保持 w*h*3
else if (mbs <= NUM_MBS_4k)        frame_size >>= 2;
else                               frame_size >>= 3;
if (rc_type==RATE_CONTROL_OFF)     frame_size <<= 1;
if (rc_type==RATE_CONTROL_LOSSLESS) frame_size = (width*height*9)>>2;
if (HEVC && vpu != AR50_LITE)      frame_size += frame_size>>2;   // ×1.25
done: return ALIGN(frame_size, 4096);
```
**注意 [F]**：HEVC 的 1.25× 在 `ALIGN` **之前**，且 kona 不是 AR50_LITE，所以 HEVC 必乘。

### 3.6 精确数值（C 逐字复刻 + Python 双算，两法完全一致）

**H.264, CBR ⇒ work_mode=1, num_ref=1, num_vpp_pipes=4, 8bit**

| 缓冲 | HFI type | 128×128 | 1920×1080 |
|---|---|---|---|
| SCRATCH | 0x6 | **107,008** | **13,079,040** |
| SCRATCH_1 | 0x7 | **940,992** | **19,661,952** |
| SCRATCH_2 | 0x8 | **69,632** | **6,320,128** |
| PERSIST | 0x4 | **102,400** | **102,400** |
| 编码输出帧上限 | (sizeimage) | **49,152** | **1,568,768** |
| 输入线性 NV12 (512 几何) | — | **393,216** | **4,718,592** |
| 输入线性 NV12 (128 几何) | — | 24,576 | 3,133,440 |

**H.264, VBR ⇒ work_mode=2**（其余同）：SCRATCH = **528,896** (128×128) / **17,636,864** (1080p)；`SCRATCH_1/2/PERSIST` 不变。
`num_ref=2`（1 个 B 帧）时：SCRATCH_1 = **945,600** / **20,055,168**；SCRATCH_2 = **104,448** / **9,480,192**（=(dpb)*3+4096）。

**HEVC, CBR ⇒ work_mode=1**

| 缓冲 | 128×128 | 1920×1080 |
|---|---|---|
| SCRATCH (wm1) | **107,008** | **13,079,040** |
| SCRATCH (wm2) | **651,776** | **21,648,896** |
| SCRATCH_1 | **833,184** | **6,402,064** |
| SCRATCH_2 | **69,632** | **6,320,128** |
| PERSIST | **102,400** | **102,400** |
| 输出帧上限 | **61,440** | **1,961,984** |

[I] 两个反直觉结果，是**公式本身**的后果，不是抄错：
1. **HEVC 的 SCRATCH_1 比 H.264 小 3 倍**（1080p: 6.40 MB vs 19.66 MB）——因为 `se_stats_bufsize` 按 `1024 * frame_num_lcu` 计，H.264 的 LCU 数（8160 个 16×16）是 HEVC（2040 个 32×32）的 4 倍，该项就占 16.7 MB vs 4.18 MB。
2. **128×128 的 SCRATCH_1 接近 1 MB**（940 KB）——被 `vpss_line_buf` 的固定项 `((8192>>2)<<5)*4+64 = 262208`、`bse_slice=196608`、`vpp_reg=163840`、`se=132096` 撑起来的，与分辨率几乎无关。

**分配总量参考 [I]**（128×128 H.264 CBR）：107008+940992+69632+102400 = **1,220,032 B + 输入/outputs**。1080p H.264 CBR：13,079,040+19,661,952+6,320,128+102,400 = **39,163,520 B ≈ 37.3 MiB** 内部缓冲，外加 4×4.72 MB 输入 + 4×1.57 MB 输出。这是 kona 上 1080p H.264 编码的真实内存账。

### 3.7 `SET_BUFFERS`（内部缓冲）与 `LOAD_RESOURCES` / `START` 的顺序 [F]

`msm_vidc.c:829-902`（`msm_vidc_streamon` 主体）的实际次序：

```
1. decide_core_and_power_mode
2. msm_comm_try_get_bufreqs()                       // GET_PROPERTY BUFFER_REQUIREMENTS
3. SET_PROPERTY HFI_PROPERTY_PARAM_BUFFER_SIZE_MINIMUM (OUTPUT)     // msm_vidc.c:838-844
4. msm_vidc_verify_buffer_counts
5. msm_comm_set_scratch_buffers()    // SET_BUFFERS 0x6 → 0x7 → 0x8   (msm_vidc_common.c:5460-5495)
6. msm_comm_set_persist_buffers()    // SET_BUFFERS 0x4 → 0x5        (:5533-5550)
7. msm_comm_set_recon_buffers()
8. msm_comm_session_continue()
9. msm_comm_try_state(MSM_VIDC_START_DONE)
     └─ 内部走 LOAD_RESOURCES(0x00211001) → LOAD_RESOURCES_DONE
             → START(0x00211002) → START_DONE
```
⇒ **`SET_BUFFERS` 全部在 `LOAD_RESOURCES` 之前；`LOAD_RESOURCES` 又在 `START` 之前**，而 try_state 内部按此顺序串行等 DONE（`msm_vidc_common.c:4189-4200`）。

`SET_BUFFERS` 包体 [F] `vidc_hfi_helper.h:932-942` / `Iris2HfiTypes.h:673-684`，**36 字节**（单缓冲）：
`size=36 | 0x00011002 | sid | buffer_type | buffer_size | extra_data_size(=0) | min_buffer_size(=buffer_size) | num_buffers(=1) | device_addr`
（内部缓冲走 “singles” 分支：`hfi_packetization.c:391-425`，`size = 32 + 4n`；本仓 `EncodeSessionSetBuffers` 已实现，`Iris2HfiPacket.cpp:476-513`）

---

## 表 4 — 编码 `ETB` / `FTB` / `FBD` 逐 u32 偏移

### 4.1 头号坑：编码 ETB 是 **uncompressed plane0**，与解码 compressed **不同结构** [F]

`hfi_packetization.c:565-596` `create_pkt_cmd_session_etb_encoder()` 使用
`struct hfi_cmd_session_empty_buffer_uncompressed_plane0_packet`（`vidc_hfi.h:416-432`），
`pkt->size = sizeof(该结构) = 64`，`packet_type = HFI_CMD_SESSION_EMPTY_BUFFER = 0x00211004`（`vidc_hfi.h:315`）。

**编码 ETB（uncompressed plane0），64 字节：**

| off | 字段 | 值 |
|---|---|---|
| 0 | size | **64** |
| 4 | packet_type | **0x00211004** |
| 8 | sid | session |
| **12** | **view_id** | **0**（`hfi_packetization.c:584`）|
| 16 | time_stamp_hi | ts>>32 |
| 20 | time_stamp_lo | ts&0xFFFFFFFF |
| 24 | flags | 见 4.2 |
| 28 | mark_target | 0 |
| 32 | mark_data | 0 |
| **36** | **alloc_len** | 输入缓冲字节数 |
| **40** | **filled_len** | 有效字节 |
| **44** | **offset** | data_offset |
| 48 | input_tag | 任意 tag |
| 52 | packet_buffer | **Iova** |
| 56 | extra_data_buffer | extradata Iova（无则 0）|
| 60 | rgData[0] | 0 |

**解码 ETB（compressed），60 字节**（`vidc_hfi.h:398-414`）：

| off | 字段 |
|---|---|
| 0 | size = **60** |
| 4 | packet_type = 0x00211004 |
| 8 | sid |
| **12** | **time_stamp_hi** ← *没有 view_id* |
| 16 | time_stamp_lo |
| 20 | flags |
| 24 | mark_target |
| 28 | mark_data |
| **32** | **offset** ← *offset 在前* |
| **36** | **alloc_len** |
| **40** | **filled_len** |
| 44 | input_tag |
| 48 | packet_buffer |
| 52 | extra_data_buffer |
| 56 | rgData[0] |

**两处差异，必须逐字照抄 [F]：**
1. 编码包在 off 12 多一个 `view_id`，其后**所有字段右移 4 字节**；
2. **仅编码包**的 `alloc_len/filled_len/offset` 顺序是 `36/40/44`；解码包是 `offset/alloc_len/filled_len = 32/36/40`，即 **`offset` 与 `alloc_len` 位置对调**。

✗ 本仓当前 `EncodeSessionEmptyBuffer()`（`Iris2HfiPacket.cpp:551-576`）只发 **60 字节 compressed** 版本 —— 编码器用它会被固件按 plane0 解读成 `view_id=ts_hi`、`alloc_len=flags`、`packet_buffer=output_tag` 之类的垃圾，**必然失败**。这是表 6 的第一项新增。

### 4.2 编码 ETB 的 flags [F]
`msm_vidc_common.c:4416-4419`：输入帧 `data->flags = 0`，只有显式条件才置位：
- EOS：`HFI_BUFFERFLAG_EOS = 0x00000001`（`vidc_hfi.h:23`）
- CODECCONFIG：`0x00000080`（`:33`）—— 解码器用，编码器输入不用
- EXTRADATA：`0x00000040`（`:32`）—— 有 extradata 平面时
⇒ **普通编码帧 ETB flags = 0**；注意**不置 `ENDOFFRAME(0x10)`**。这是刻意的事实，不是遗漏。

### 4.3 `FTB`（编码输出）[F]

`hfi_packetization.c:598-630`，`HfiCmdSessionFillBuffer` **44 字节**（`vidc_hfi.h:453-465`）：

| off | 字段 | 值 |
|---|---|---|
| 0 | size | **44** |
| 4 | packet_type | **0x00211005** |
| 8 | sid | |
| **12** | **stream_id** | **`0`（`HAL_BUFFER_OUTPUT`）；`1` 仅 `HAL_BUFFER_OUTPUT2`**（`hfi_packetization.c:611-614`）|
| 16 | offset | 0 |
| 20 | alloc_len | 输出缓冲字节数 |
| 24 | filled_len | 0 |
| 28 | output_tag | 任意 |
| 32 | packet_buffer | Iova |
| 36 | extra_data_buffer | 0（无 extradata）|
| 40 | rgData[0] | **extradata_size**（**不是 0**，`hfi_packetization.c:629`）|

⇒ **编码器输出是 `HFI_BUFFER_OUTPUT`(2)、`stream_id=0`** [F]。`stream_id=1` 是解码器的 OPB 双流路径（`Iris2HfiTypes.h:330-334` 已记）。编码器没有 secondary output。
⚠️ off 40 必须写 `extradata_size`（无 extradata 时为 0，但字段要存在，`size` 仍 44）——本仓 `EncodeSessionFillBuffer` 已正确（`Iris2HfiPacket.cpp:596-597`）。

### 4.4 `FBD`（编码输出完成）——compressed 变体 [F]

`hfi_response_handler.c:794-800` **用长度判别**：
```c
is_encoder = msg_hdr->size == sizeof(hfi_msg_session_fill_buffer_done_compressed_packet) + 4;   // 68+4? 见下
is_decoder = msg_hdr->size == sizeof(hfi_msg_session_fbd_uncompressed_plane0_packet) + 4;
```
`struct hfi_msg_session_fill_buffer_done_compressed_packet`（`vidc_hfi.h:601-620`）= **18 个 u32 = 72 B**，故线上 `size = 76`。
解码的那个 = 25 个 u32 = 100 B，线上 `size = 104`。

**编码 FBD，76 字节（72 + 1 个 rgData 字）：**

| off | 字段 | 含义 |
|---|---|---|
| 0 | size | **76** |
| 4 | packet_type | **0x00221008**（`HFI_MSG_SESSION_FILL_BUFFER_DONE`，`vidc_hfi.h:351`）|
| 8 | sid | |
| 12 | time_stamp_hi | 原样回传 |
| 16 | time_stamp_lo | 原样回传 |
| 20 | **error_type** | 0 = OK |
| 24 | **flags** | 见 4.5 |
| 28 | mark_target | — |
| 32 | mark_data | — |
| 36 | **stats** | 编码统计 |
| 40 | **offset** | 码流在缓冲内的起点 |
| 44 | **alloc_len** | 缓冲大小 |
| 48 | **filled_len** | **有效码流字节数** |
| 52 | **input_tag** | 对应 ETB 的 input_tag |
| 56 | **output_tag** | 对应 FTB 的 output_tag |
| 60 | **picture_type** | `HFI_PICTURE_TYPE_*`（`helper:581-585`：I=0x1 P=0x2 B=0x4 IDR=0x8 CRA=0x10）|
| 64 | **packet_buffer** | 同一 Iova |
| 68 | **extra_data_buffer** | — |
| 72 | rgData[0] | 填充字 |

[F] 字段语义取自 `hfi_response_handler.c:826-841` 的逐字段拷贝（`flags1=pkt->flags`、`offset1/alloc_len1/filled_len1`、`picture_type`、`packet_buffer1`）。
⇒ **取码流 = `packet_buffer + offset`，长度 `filled_len`**（不是 alloc_len）。

对照：解码 FBD（plane0）在 off 12..20 是 `stream_id/view_id/error_type`，off 24 才是 `ts_hi` —— **编码 FBD 没有 stream_id**。本仓 `HfiMsgFillBufferDoneCompressed`（`Iris2HfiTypes.h:877-897`，72B）与 `Iris2HfiPacket.cpp` 的解析已正确。

**EBD（编码 ETB 完成）** [F] `vidc_hfi.h:585-599`，**80 字节**（`rgData[1]` 在结构内，`hfi_response_handler.c:746-749` 要求 `size` 严格相等）：
`0 size | 4 type(0x00221007) | 8 sid | 12 error_type | 16 offset | 20 filled_len | 24 input_tag | 28 packet_buffer | 32 extra_data_buffer | 36 flags | 40.. frame_cr_stats(9 u32=36B) | 76 rgData[0]`
不符（如把 76 当 EBD）不会崩，但会丢掉 `input_tag` 关联。

### 4.5 编码 FBD 的 flags 位值与 SPS/PPS 返回方式

| 宏 | 值 | 出处 |
|---|---|---|
| `HFI_BUFFERFLAG_ENDOFFRAME` | **0x00000010** | `vidc_hfi.h:27` |
| `HFI_BUFFERFLAG_SYNCFRAME` | **0x00000020** | `vidc_hfi.h:28` |
| `HFI_BUFFERFLAG_CODECCONFIG` | **0x00000080** | `vidc_hfi.h:33` |
（`HAL_BUFFERFLAG_*` 与 `HFI_BUFFERFLAG_*` **数值完全相同**：`vidc_hfi_api.h:30/31/33`）

[F] 驱动侧不做区分：`msm_vidc_common.c:2712-2715` 把 FBD 的 `CODECCONFIG`→`V4L2_BUF_FLAG_CODECCONFIG`、`SYNCFRAME`→`V4L2_BUF_FLAG_KEYFRAME` 原样上交。**两种返回形态都能被内核容纳**，选择权完全在 `PREPEND_SPSPPS_TO_IDR`（= `SYNC_FRAME_SEQUENCE_HEADER`，表 2 序 14）。

[I] 因此对 MVP 的**确定性建议**：把该属性设 **1**，然后按“**允许并处理两种**”写接收侧——
1. 若收到 `flags & 0x80` 且 `filled_len` 很小（几百字节）、`picture_type == 0` 或 `HFI_FRAME_NOTCODED`：这是**独立 CODECCONFIG 缓冲**，`offset/filled_len` 即 SPS+PPS，直接前置拼接；
2. 若收到 `flags & 0x20`（SYNCFRAME/IDR）：缓冲里**已含** SPS/PPS，不要再拼；
3. 解码回环验证以“最终字节流以 `00 00 00 01` 开头且含 7/8（H.264）或 32/33/34（HEVC）NAL”为准，不依赖形态。
这一条是[I]而非[F]：本树里没有能区分两者的代码，固件行为无法从源码断定；**必须在真机第一次跑 `enctest` 时打印 `offset/filled_len/flags` 一次定案**。

---

## 表 5 — 编码器停止/关闭序列：与解码器**完全同构** [F]

理由（结构性事实）：**所有 session 命令都落在 `HFI_DOMAIN_BASE_COMMON` 空间**（`vidc_hfi_helper.h:32-33`，`HFI_ARCH_COMMON_OFFSET=0`、`HFI_CMD_START_OFFSET=0x10000`），命令字里**不含 domain**；接收端靠 `sid` 区分（`hfi_common.c` 的 `__send_session_cmd`，`venus_hfi_session_stop/release_res` 均无 domain 分支）。⇒ 编/解码的 FLUSH/STOP/RELEASE/SESSION_END 包**逐字节相同**。

| 步骤 | 包 | hex | 载荷 | 等 | 依据 |
|---|---|---|---|---|---|
| 1 | `HFI_CMD_SESSION_FLUSH` | **0x00211008** | `{size=16,type,sid,flush_type}` | `FLUSH_DONE` (0x00221006) | `vidc_hfi.h:319,349`；`hfi_packetization.c:645-660` |
| | flush_type | | `INPUT=0x01000001`, `OUTPUT=0x01000002`, `ALL=0x01000004` | | `vidc_hfi.h:55-57` |
| 2 | `HFI_CMD_SESSION_STOP` | **0x00211003** | `{size=12,type,sid}` | `STOP_DONE` (0x00221003) | `vidc_hfi.h:314,346` |
| 3 | `HFI_CMD_SESSION_RELEASE_RESOURCES` | **0x0021100C** | `{size=12,type,sid}` | `RELEASE_RESOURCES_DONE` (0x0022100A) | `vidc_hfi.h:325,353` |
| 4 | `HFI_CMD_SYS_SESSION_END` | **0x00010008** | `{size=12,type,sid}` | `SYS_SESSION_END_DONE` (0x00020007) | 本仓 `Iris2HfiTypes.h:83,146` |

内核状态机顺序 [F]：`msm_vidc_common.c:4202-4218` 走 `STOP → STOP_DONE → RELEASE_RESOURCES → RELEASE_RESOURCES_DONE → CLOSE → CLOSE_DONE`；`msm_vidc_release_res` 发 `session_release_res`（`hfi_common.c:2578-2588`）。
⇒ **先 STOP 再 RELEASE_RESOURCES，不能只发 RELEASE**。

`RELEASE_BUFFERS`（0x0021100B）是**可选**的收尾（释放在 `STOP` 之后、`SESSION_END` 之前），编码器同样同构。

---

## 表 6 — 对本仓现有代码的精确 Delta 清单

### 6.1 `include/Iris2HfiTypes.h`（1185 行）

**已有、可直接复用（无需改动）[F]**
| 项 | 位置 |
|---|---|
| 全部 domain/codec/profile/level/color/buffer-type/flush/nal 常量 | `:58-100`、`:336-402`、`:560-578` |
| `cmd::kSessionSetProperty/SetBuffers/LoadResources/Start/Stop/EmptyBuffer/FillBuffer/Flush/ReleaseResources/Continue` | `:91-119` |
| `msg::kSessionFillBufferDone/EmptyBufferDone/FlushDone/StopDone…` | `:138-168` |
| `prop::kParamFrameSize / kParamUncompressedFormatSelect / kParamProfileLevelCurrent / kParamNalStreamFormatSelect / kParamWorkMode / kParamWorkRoute / kConfigFrameRate / kParamBufferCountActual / kParamUncompressedPlaneActualConstraintsInfo / kParamBufferSizeMinimum` | `:164-232` |
| `HfiCmdSessionEmptyBufferCompressed`(60B)、`HfiCmdSessionFillBuffer`(44B)、`HfiCmdSessionSetBuffers`(36B)、`HfiCmdSessionSetProperty`(20B)、`HfiCmdSysSessionInit`(20B) | `:721-780` |
| `HfiMsgFillBufferDoneCompressed`(72B)、`HfiMsgEmptyBufferDone`(80B)、`HfiMsgSessionCmdDone`(16B) | `:856-940` |
| `HfiFrameSize`/`HfiUncompressedFormatSelect`/`HfiBufferCountActual`/`HfiBufferSizeMinimum`/`HfiBufferAllocMode`/`HfiProfileLevel`/`HfiFrameRate`/`HfiVideoWorkMode`/`HfiVideoWorkRoute`/`HfiEnable`/`HfiUncompressedPlaneActualConstraints2` | `:955-1055` |
| `flags::kEndOfFrame/kSyncFrame/kCodecConfig/kEos` | `:477-486` |

**必须新增（10 项）**
1. `struct HfiCmdSessionEmptyBufferUncompressedPlane0` — **64B**，字段序 `…sid, view_id, ts_hi, ts_lo, flags, mark_target, mark_data, alloc_len, filled_len, offset, input_tag, packet_buffer, extra_data_buffer, rgData[1]`，配 `static_assert(sizeof==64)` + `offsetof(view_id)==12` + `offsetof(alloc_len)==36`。
2. `prop::kParamVencRateControl = 0x02005004`、`kConfigVencTargetBitrate = 0x02006001`、`kConfigVencIdrPeriod = 0x02006002`、`kConfigVencIntraPeriod = 0x02006003`、`kConfigVencRequestSyncFrame = 0x02006004`、`kConfigVencSyncFrameSequenceHeader = 0x02006008`（现有 VENC 段只有 `kParamVencIntraRefresh`）。
3. `struct HfiIntraPeriod { u32 pframes; u32 bframes; };` 8B（`helper:546`）。
4. `struct HfiIdrPeriod { u32 idr_period; };` 4B（`helper:538`）。
5. `struct HfiBitrate { u32 bit_rate; u32 layer_id; };` 8B（`helper:412`）。
6. `struct HfiNalStreamFormatSelect { u32 nal_stream_format_select; };` 4B（`helper:576`）。
7. `namespace ratecontrol`：`kOff=0x01000001 … kCbrCfr=0x01000005, kCq=0x01000008`（`hfi.h:290-297`）。
8. `namespace nalformat`：`kStartCodes=1, kOneNalPerBuffer=2, kOneByteLength=4, kTwoByteLength=8, kFourByteLength=0x10`（`helper:570-574`）。
9. `constexpr UINT32 kTargetBitrateLayerAll = 0`（`MSM_VIDC_ALL_LAYER_ID` 实际值 [F] `msm_venc.c:2736` 用该宏，`msm_vidc_common.c` 未在本轮核对到字面量 ⇒ [I] 保守用 0，与 `bitrate.layer_id` 语义“单层”一致）。
10. HEVC profile/level 常量已全（`:304-326`），无需增；但需 `prop::kParamVenc…` 之外的 **`kParamVencGenerateAudNal = 0x02005016`（可选，关）**。

### 6.2 `hfi/Iris2HfiPacket.h/.cpp`

**已有**：`EncodeSessionInit`（参数化 domain/codec，`:212-235`）、`EncodeSessionSetBuffers`（`:476`，内部缓冲单址分支已对）、`EncodeSessionFillBuffer`（`:578`，`rgData[0]=extradata_size` 已对）、`EncodeSetFrameSize/UncompressedFormat/PlaneActualConstraints/BufferCountActual/BufferSizeMinimum/FrameRate/WorkMode/WorkRoute/ProfileLevel`、`EncodeSessionFlush/Stop/LoadResources/Start/ReleaseResources/End`、`ParseResponse`（已认 `kSessionFillBufferDone` → `HfiMsgFillBufferDoneCompressed`）。

**必须新增/修改（4 项）**
1. **`EncodeSessionEmptyBufferUncompressed(out,cap,sid,frame)`** — 新函数，出 **64B** plane0（表 4.1）。*不要*改现有的 `EncodeSessionEmptyBuffer`，解码路径在用它。
2. `EncodeSetIntraPeriod(out,cap,sid,pframes,bframes)` → `0x02006003`，8B。
3. `EncodeSetTargetBitrate(out,cap,sid,bitrate,layer_id)` → `0x02006001`，8B；`EncodeSetRateControl(out,cap,sid,u32 rc)` → `0x02005004`，**裸 u32**；`EncodeSetIdrPeriod` → `0x02006002`，4B；`EncodeSetPrependSpsPps`/`EncodeRequestSyncFrame`（后者 **payload_len=0**，总长 24B）。
4. `ParseResponse`：编码 FBD 判定改为 **`size == 76` ⇒ compressed(编码)**、`size == 104` ⇒ plane0(解码)（对齐 `hfi_response_handler.c:794-800` 的 `+4` 规则）；若现有实现按 `>= 72` 宽松判定，需补 `filled_len = off48`/`offset = off40`/`input_tag = off52`/`picture_type = off60` 的显式偏移断言。

### 6.3 `core/Iris2BufferCalc.h`

**已有**：`PlaneGeometry/ComputeLinearNv12Geometry`（NV12_128 几何，与 `msm_media_info.h:835-990` 一致）、`ComputeNv12UbwcSize`、解码侧 `ComputeH264/HevcDecodeInternalBuffers`、`ComputeDecodeInputSize`、`AlignUp32`、`kVenusDmaAlign=256`、`kKonaNumVppPipes=4`。

**必须新增（6 项，均为 header-only inline，符合本文件既有风格）**
1. `ComputeEncOutputFrameSize(w,h,codec,rc)` → §3.5 逐字（含 HEVC ×1.25、^ALIGN 4096）。
2. `ComputeEncScratch(w,h,codec,work_mode,rc)` → §3.2。
3. `ComputeH264eScratch1(w,h,num_ref)` / `ComputeH265eScratch1(w,h,num_ref)` → §3.3（一个共用实现 + `lcu/is_h265` 参数最省行）。
4. `ComputeEncDpb8Bit(w,h)` + `ComputeEncScratch2(w,h,num_ref)` → §3.4。
5. `constexpr UINT32 kEncPersistSize = 102400;`（`:265`）。
6. `struct EncodeInternalBuffers { UINT32 scratch, scratch1, scratch2, persist; }` + `ComputeH264/HevcEncodeInternalBuffers(...)`。
   附常量：`kMinInputBuffers=4`（`:14`）、`kMinEncOutputBuffers=4`（`:37`）、`kNumMbs480P=1200`、`kNumMbs4k=36864`、`kHfiMaxColFrame=6`、`kVppsgMaxRegisters=2048`、`kMaxLcuBytes8192` 相关固定项 `196608/16384/163840/2816/20480/6144`。
   几何：`ComputeLinearNv12Geometry` 已可复用（128 几何）；**需再加** `ComputeLinearNv12Geometry512()`（512/512/256，对应 `msm_media_info.h:8-9` 的 64 位默认）。

### 6.4 `core/Iris2Device.h/.cpp`

**已有**：`ComputeSessionPlan(codec,w,h,external_opb,input_bytes,*)`、`SessionBufferPlan{in/dpb/out/scratch/scratch1/persist1}`、`SessionBufferStage` 两阶段、`EncodeSessionInit(…,domain,codec)` 通路。

**必须新增（最小 MVP）**
1. `struct EncodeSessionPlan { in_count, in_size, in_stride, in_scanlines, out_count, out_size, scratch_size, scratch1_size, scratch2_size, persist_size; }` + `ComputeEncodeSessionPlan(codec,w,h)`。
2. Device 侧 `OpenEncodeSession(...)`：`SYS_SESSION_INIT(domain=1)` → 表 2 序 1-17 属性 → `SET_BUFFERS` 0x6/0x7/0x8/0x4 → `LOAD_RESOURCES` → `START`。
3. `SubmitEncodeFrame()`：ETB(**plane0**) + FTB(stream_id=0)；`ReapEncode()`：按 76/104 分派 FBD，拷出 `packet_buffer+offset, filled_len`。
4. `CloseEncodeSession()`：`FLUSH(ALL)` → `STOP` → `RELEASE_RESOURCES` → `SESSION_END`。
5. `video.enctest` 命令入口（`DaguVideoEntry.cpp` 现无该命令，grep 无命中）：生成 NV12 测试图（推荐 SMPTE 彩条 + 逐帧递增亮度，便于肉眼判断 stride 用错）→ 编码 N 帧 → 落地 `.h264/.hevc` → 用**本仓解码器**回环解码校验（这也顺带验证表 3.3 输入几何的选择）。

### 6.5 MVP 唯一未决点（必须一次真机实验）

**输入 NV12 的 stride 到底 512 还是 128**：
- [F] 内核 arm64 路径按 `NV12_STRIDE_ALIGNMENT=512`（`msm_media_info.h:7-9`）算缓冲并声明约束 ⇒ 4,718,592 @1080p；
- [F] 但本仓解码器实测固件 OPB 用 **128/32/16**（`Iris2BufferCalc.h:30-40` 记录 3,133,440 @1080p）；
- 两者相差 1.5 MB。**建议**：MVP 先按内核路线（声明 512/512/512/256，缓冲按 512 几何分配，按 512 stride 写测试图）；若首帧斜切/偏色，唯一改动点就是切到 128 几何 + 改约束声明——其余代码不动。

---

## 一页速查（实现时贴在旁边）

```
SESSION_INIT : 20B  [0]=20 [4]=0x00010007 [8]=sid [12]=1(ENC) [16]=0x2|0x2000
SET_PROP 头   : 20B  0x00011001 + num_properties(1) + [id][payload...]
FRAME_SIZE IN/OUT  0x00001001  12B {1|2,w,h}
FRAME_RATE         0x00002001   8B {2, fps<<16}
UNCOMP_FORMAT_SEL  0x00001003   8B {1, 0x2}          ← 线性 NV12
PLANE_CONSTRAINTS  0x00201002  40B {1,2,plane[2]}
WORK_MODE          0x00001015   4B  CBR→1  VBR/CQ→2
WORK_ROUTE         0x00001017   4B  4
PROFILE_LEVEL      0x00001005   8B {profile,level}
VENC_RATE_CONTROL  0x02005004   4B  0x01000005(CBR_CFR)
VENC_TARGET_BITRATE0x02006001   8B {bps,0}
NAL_STREAM_FORMAT  0x0000100B   4B  1(STARTCODES)
VENC_IDR_PERIOD    0x02006002   4B  1
VENC_INTRA_PERIOD  0x02006003   8B {pframes,bframes}
VENC_SYNC_SEQ_HDR  0x02006008   4B  1   ← PREPEND_SPSPPS
BUFFER_COUNT_ACT   0x00201001  12B {1|2,4,4}
BUFFER_SIZE_MIN    0x0020100C   8B {2,out_size}
VENC_REQ_SYNC_FRAME0x02006004  24B  无载荷

SET_BUFFERS 36B  0x00011002 {sid,type(6|7|8|4),size,0,size,1,addr}
LOAD_RESOURCES 12B 0x00211001 ; START 12B 0x00211002
ETB(plane0)  64B 0x00211004 : +view_id@12 ; alloc/filled/offset@36/40/44
FTB          44B 0x00211005 : stream_id@12=0 ; rgData[0]@40=extradata_size
FBD(enc)     76B 0x00221008 : err@20 flags@24 stats@36 offset@40
                             alloc@44 filled@48 input_tag@52 output_tag@56
                             pict@60 pktbuf@64 extra@68
EBD          80B 0x00221007
flags: ENDOFFRAME 0x10  SYNCFRAME 0x20  CODECCONFIG 0x80
取流 = *(pktbuf+offset), len=filled_len
STOP: FLUSH 0x00211008 → STOP 0x00211003 → RELEASE 0x0021100C → END 0x00010008
```

**内部缓冲（kona, pipes=4, 8bit, CBR→wm1, num_ref=1）**

| | 128×128 | 1920×1080 |
|---|---|---|
| H264 SCRATCH / _1 / _2 / PERSIST | 107,008 / 940,992 / 69,632 / 102,400 | 13,079,040 / 19,661,952 / 6,320,128 / 102,400 |
| HEVC SCRATCH / _1 / _2 / PERSIST | 107,008 / 833,184 / 69,632 / 102,400 | 13,079,040 / 6,402,064 / 6,320,128 / 102,400 |
| 输出帧上限 H264 / HEVC | 49,152 / 61,440 | 1,568,768 / 1,961,984 |

全部数值由 `calculate_enc_scratch_size`、`calculate_enc_scratch1_size`、`calculate_enc_scratch2_size`、`calculate_enc_persist_size`、`msm_vidc_calculate_enc_output_frame_size` 的**逐字 C 复刻**计算，并与独立 Python 实现交叉验证一致（[I] 之于算术结果，[F] 之于公式本身）。