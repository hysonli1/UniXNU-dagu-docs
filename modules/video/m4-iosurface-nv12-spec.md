# M4 蓝图：IRIS2 线性 NV12 → `IOSurface` → Metal/DPU（21H461 实证）

> **归档说明（2026-12-13）**：本文是 `m4-iosurface-nv12-prep` 的定稿结论（原报告 23.8 KB，此处压缩为可执行蓝图），
> 与 M1.5 已真机验证的 `Iris2Smmu::MapScatter` 散页通路直接衔接。所有地址/字节均已在本机
> `out/dagu/ipados-17.7.11-21H461/dagu/kernel/kernel.macho` 内复核；行号引用均为本仓当前文件。

## 0. 四条结论（先看这个）

| Q | 结论 |
|---|---|
| Q1 怎么拿 surface | **没有 `IOSurface` C++ 符号可链接**（本机 `kernel.macho` 与工厂 kernelcache 都为零）。`IOSurfaceRoot::lookupSurface` / `IOSurface::getMemoryDescriptor` **按名字不可达**。⇒ 按用户态 VA 导入（`A650BoArena::ImportTask` 已是这个形状），或走地址绑定的 KPI，**不能靠 `IOSurfaceID` 反查**。 |
| Q2 怎么读 plane 几何 | 对象布局固定（`+0x58/+0x60/+0x68/+0x90`，plane 数组 `+0x180`，条目 stride `0x38`）；Apple 自己的 getter 可**按已验证地址调用**（如 `0xfffffff004b9f1fc` = bytesPerRowOfPlane）。**最佳实践：用户态用公开 `IOSurfaceGet…OfPlane` 读几何下传，内核只校验。** |
| Q3 seed 到底要不要动 | **要**。seed 闸门是两条 Metal 路径的**唯一帧触发信号**（`OfflineMetalFrontend.mm:311`、`NativeMetalYCbCr.rs:283`）。**没有 `incrementSeed` 符号**；seed 是 `u32` 字段，getter 是两个已验证 KPI 之一。可用"latch 偏移直接抬"，或**零内核风险**地让用户态做一次 write-lock/unlock 循环。 |
| Q4 能不能整段 memcpy | **不能**。IRIS2 stride 是 **512 对齐**（`y_stride=ALIGN(w,512)`、`y_scanlines=ALIGN(h,512)`、`uv_scanlines=ALIGN((h+1)/2,256)`），surface `bpr` 通常 16/32/64 且 **< 512** ⇒ **逐行拷贝**。目标页仅在可缓存时需要 `dc civac`；YCbCr 重转换受 `MAX_IN_FLIGHT_YCBCR = 3` 限流。 |

## 1. 符号实证：`kernel.macho` 里没有任何 `IOSurface` 导出

```
$ nm -a <kernel.macho> | sort -u | wc -l        # 256,256
$ ... | grep -i iosurface
fffffff00c9c4938 S _gIOSurfaceIdentifier
fffffff00c9c4940 S _gIOSurfaceTag
```

- 只有 **2 个数据全局**；**0 个** mangled C++（`__ZN9IOSurface…`）、0 个 `IOSurfaceRoot`、0 个 `IOSurfaceLock/GetSeed`。
  同一二进制内仍有 **10,639 个 `__ZN…`**（如 `__ZN16IOAESAccelerator…`）⇒ 这是**真缺失**，不是被 strip。
- 交叉核对镜像符号集：`__LINKINFO`（`0xfffffff00cc30000`，17,715 名字）→ **0** 个 `IOSurface*`，但 **89** 个 `IOMemoryDescriptor*` ⇒ IOKit 类可用，IOSurface 专属不可用。
- 工厂 kernelcache（`out/ipsw/21H461/kernelcache.decompressed`，46,415,872 B，6,056 符号）→ 0 个 IOSurface；`__symbolsets`（26,270 名字）→ 0 个。
- **根因**：21H461 的 `com.apple.iokit.IOSurface` 不导出 KPI 名字。工厂解码器能调它，是因为 `AppleD5500.kext` 经 KLD prelink 绑定
  （`OSBundleLibraries` 含 `com.apple.iokit.IOSurface`；prelink 记录 `__TEXT` `0xfffffff0054e8640` + `0x37bf0` → dagu `0xfffffff0044e8640`）。
  **我们无法复现该链接**，因此只有三条路：对象偏移读 / 地址绑定 KPI / 用户态代办。

## 2. 可按地址调用的 `IOSurface` 方法（`__PLK_TEXT_EXEC`，工厂 − `0x1000000` = dagu）

kext `__text` 在镜像里保留：工厂 `0xfffffff005b96000` + `0x22218` → dagu `0xfffffff004b96000`；已逐字节比对同一段。

| 语义（由函数体反推） | **dagu VA（用这个）** | 序言字节 |
|---|---|---|
| 取 backing buffer 对象 `[+0x30]` | `0xfffffff004b9eac8` | `001840f9 c0035fd6` |
| **getSeed 或 getID**（`u32 [+0x10]`） | `0xfffffff004b9ebb4` | `001040b9 c0035fd6` |
| **getSeed 或 getID**（`u32 [+0x9c]`） | `0xfffffff004b9ec14` | `009c40b9 c0035fd6` |
| getWidthOfPlane | `0xfffffff004b9eeb8` | `fd7bbfa9 fd030091` |
| getHeightOfPlane | `0xfffffff004b9ef84` | 同上 |
| getBytesPerRowOfPlane | `0xfffffff004b9f1fc` | 同上 |
| getAllocSizeOfPlane | `0xfffffff004b9ede4` | 同上 |
| getPlaneOffset（u64） | `0xfffffff004b9ed10` | 同上 |
| getPlaneCount（`u32 [+0x98]`） | `0xfffffff004b9ebf4` | `009840b9 c0035fd6` |
| getPixelFormat（`u32 [+0x80]`） | `0xfffffff004b9ebac` | `008040b9 c0035fd6` |
| getAllocSize（`u64 [+0x90]`） | `0xfffffff004b9ebfc` | — |

**绑定纪律**：照本仓绑 `_native_legacy_vsync_notify`（`_work/modules/display/notes.md` §2.1）的做法——
**先校验 6–8 字节序言，不符即拒绝并回退**，绝不裸跳。

## 3. 对象布局（由 Apple getter 反推，与本仓已用偏移交叉验证）

Plane 0 的几何**内联**在对象里；plane *n* 在 `+0x180` 的数组（容量 `+0x188`、`planeCount` `+0x98`、**条目 stride `0x38`**）。
由 `0x4b9ed10/ede4/eeb8/ef84/f058/f128/f1fc/f2d0/f3a4` 反汇编确认：

| 字段 | plane 0 偏移 | plane 条目内偏移 | getter（dagu VA） |
|---|---|---|---|
| width | `0x58` | `+0x00` | `0x4b9eeb8` |
| height | `0x60` | `+0x08` | `0x4b9ef84` |
| plane offset（u64） | `0x78` | `+0x18` | `0x4b9ed10` |
| **bytesPerRow** | `0x68` | `+0x20` | `0x4b9f1fc` |
| **allocSize** | `0x90` | `+0x28` | `0x4b9ede4` |
| elementWidth（u16） | `0x70` | `+0x30` | `0x4b9f2d0` |
| elem flags（u8） | `0x72`/`0x73` | `+0x34`/`+0x35` | `0x4b9f058`/`0x4b9f128` |
| planeCount（u32） | `0x98` | — | `0x4b9ebf4` |
| pixelFormat（u32） | `0x80` | — | `0x4b9ebac` |
| allocation（u64） | `0x90` | — | `0x4b9ebfc` |
| **ID 或 seed（u32）** | `0x10` / `0x9c` | — | `0x4b9ebb4` / `0x4b9ec14` |
| backing buffer 对象 | `0x30` | — | `0x4b9eac8` |

- **与本仓既有偏移一致**：`0x58/0x60/0x68/0x80/0x90/0x30` 已用在 `package/drivers/Display/DaguDisplayGlue.cpp`（`DAGU_SURF_WIDTH/HEIGHT/STRIDE/FORMAT/ALLOCATION/BUFFER`，
  由 raw slot dump 证明：class size `0x3b8`、metaclass `IOSurface`）⇒ 两路独立证据互证。
- **420v / 420f（两 plane）**：`planeCount=2`；`planes[1]` 的 width/height/bpr/alloc 在 `+0x00/+0x08/+0x20/+0x28`，
  该 plane 的**基址偏移**是 `planes[1]+0x18`（plane 0 的是 `+0x78`，通常 0）。
- **推荐策略（按序）**：
  1. **用户态给几何**：`y_off/y_bpr/uv_off/uv_bpr` 来自 `IOSurfaceGetOffsetOfPlane` / `IOSurfaceGetBytesPerRowOfPlane`
     （公开、稳定；`NativeBridgeMetalFrontend.mm:1817-1825` 已这么取 chroma）；
  2. **内核只校验**：`uv_off + (uv_rows-1)*uv_bpr + width <= alloc_bytes <= md->getLength()`，否则 `kIOReturnBadArgument`
     （与 `native_legacy_surface_bounds()` 同风格，失败关闭）；
  3. 只有确实需要内核内读时才碰 `[surface+0x180]`，且必须**先** `metaCast("IOSurface")` + 指针窗口校验（同 `dagu_surface_valid`）。

## 4. seed 闸门（唯一帧触发信号）

- `OfflineMetalFrontend.mm:311`：`if(self.surfaceSeedValid && seed==self.surfaceSeed)return;` ⇒ **seed 不变 = 整帧早退**
  （取 seed 在 `:310`，回写在 `:336`）。
- `NativeMetalYCbCr.rs:283`（触发点 `:332`）：YCbCr 重转换同样只看 seed；`BackingCacheKey`（`:95-107`）由
  buffer owner 指针 / format / w,h / luma+chroma **offset 与 row pitch** / ostype / plane / matrix 组成。
- seed 也经 KMD 注册：`NativeBridgeMetalFrontend.mm:1480`（`nmb_buffer_set_surface_seed_source`）、`:1813`（`surfaceSeed()`）。
- **没有 `incrementSeed` 符号**；seed 是 `u32` 字段，候选偏移 `+0x10` / `+0x9c`（两个 getter 都是 `ldr w0,[x0,#imm]; ret`，语义未定）。
- **选项（风险递增）**：
  - **A. 内核抬（首选）**：`dc civac` 完成后按用户态给的 latch 偏移写 seed，**同时**读 `[+0x10]` 与 `[+0x9c]` 判定真实字段；
    每帧打一行 `seed offset=0x…`，出现"ambiguous"立即切 B/C。
  - **B. 地址绑 setter**：找到对应 setter 后按 §2 纪律绑定。
  - **C. 零内核风险**：用户态对 surface 做一次 write-lock → unlock（Apple 自己就靠这个递增 seed）。
- **验收**：每帧 `seed_before != seed_after` **且** Metal 侧报告该 surface 发生过一次重转换。

## 5. 几何、拷贝与 cache

IRIS2 线性 NV12（`package/drivers/Video/core/Iris2BufferCalc.h:144-172`）：

```
y_stride     = ALIGN(w, 512)      y_scanlines  = ALIGN(h, 512)
uv_stride    = y_stride           uv_scanlines = ALIGN((h+1)/2, 256)
y_bytes      = y_stride * y_scanlines
uv_bytes     = uv_stride * uv_scanlines
total_bytes  = ALIGN(y_bytes + uv_bytes, 4096)   /* = VENUS_BUFFER_SIZE(NV12) */
```

源地址（解码输出 `DmaBuffer{va,pa,iova,size}`，`core/Iris2Device.cpp:754-788`）：`Y = va + 0`、`UV = va + y_bytes`。

```cpp
for (uint32_t r = 0; r < height; ++r)
    memcpy(dst + y_off  + (uint64_t)r * y_bpr,  src + (uint64_t)r * y_stride,       width);
const uint32_t uv_rows = (height + 1u) >> 1;
for (uint32_t r = 0; r < uv_rows; ++r)
    memcpy(dst + uv_off + (uint64_t)r * uv_bpr, src + y_bytes + (uint64_t)r * uv_stride, width);
```

- 每条 chroma 行拷 `width` 字节是对的（CbCr 交织，`w` 像素占 `w` 字节，且 `uv_stride == y_stride`）。
- **不要假设 `uv_off == y_bytes`**（读 `+0x180` 或由用户态给）；不要写过 `width` 之外的 padding（若 DPU 整行扫，保持为 0）。
- **cache**：IOSurface 页**不保证可缓存**（scanout 常见 `VM_MEM_NOT_CACHEABLE`）。用**按物理范围**的 `dc civac`：
  `A650BoCache.cpp:104-145` 的 `MaintainPhysicalRange(pa, bytes)`（`:135` `dc civac, %0`、每 64 页 `dsb sy`、`phystokv` 别名、
  跳过 `[gPhysBase, gPhysBase+gPhysSize)` 之外的页）；理由 `:102-103`：Apple 的 Coherent-I/O 捷径可跳过非一致 DMA。
  - `flush_dcache64`（`0xfffffff00bfeb048`）只作回退（`A650BoArena.cpp:820,823`）；导入的可写 surface **坚持 `dc civac`**。
  - `dc civac` = clean **+ invalidate**：**写完最后一字节后做一次**，然后 `dsb sy`，再放 pin / 抬 seed；之后 CPU 不得再碰该范围。
  - `pmap_cache_attributes()` 说 uncached/WC 时可门控（同 `dagu-gpu-uncached-gate`：`A650BoArena.cpp:44,142`，`v119` 理由见 `:65-95`，
    `:1203` 有 "imported writable scanout IOSurface" 注释），但**不确定时默认执行**。
- **零拷贝变体（可选，4K 收益大）**：客户端把 surface 建成 `bytesPerRow = ALIGN(w,512)`、高 `ALIGN(h,512)`，则 `y_off=0`、`uv_off=y_bytes`，
  IRIS2 直接 DMA 进导入页，整套只做一次 `dc civac`。

## 6. Metal / DPU 并发与顺序

- `MAX_IN_FLIGHT_YCBCR = 3`（`NativeMetalYCbCr.rs:19`，`drain_in_flight()` `:155-181` 队列满时**等最老的 command buffer**）
  ⇒ 第 N+1 帧的 surface **不得**早于第 N 帧的转换退休就发布，否则会在那次 wait 上串行化。
- 几何必须**逐帧稳定**：`uv_off`/`uv_bpr` 一变，`BackingCacheKey` 就换 backing ⇒ 缓存抖动。
- `420v` vs `420f` 只差 range（`:61-72`），不匹配表现为**发灰/发黑而不是报错** ⇒ 读 `+0x80` 的 `pixelFormat`，与配置不符直接拒绝。
- `dpu-scanout=2` 扫的是**合成器**的 surface：路径是 `decoder → IOSurface → Metal(YCbCr/composite) → swap → DPU`；
  别指望 DPU 直接取解码器的 surface。
- 发布顺序：**先抬 seed，再做引用该 surface 的 swap**（否则 DPU 可能扫到半发布帧）；fence 复用现有
  `A650Cp::FenceProgress`（v58/M5-1），**不另造第二套 fence**。

## 7. 执行步骤（每步可独立验证）

| # | 步骤 | 验收 |
|---|---|---|
| 0 | 先确认 seed 偏移：读 `[+0x10]` 与 `[+0x9c]` 各取一次并比对变化 | 日志点名 seed 偏移；ambiguous ⇒ 用 §4 的 A/C |
| 1 | `DaguNv12Target` 作为**新增**方法/结构进 `AppleD5500Abi.h`（**不动** selector 0–7 与 `kDispatchTable` 尺寸） | host 单测拒坏几何；`MapPixelBufferIn` 不变 |
| 2 | 导入 + pin：`withAddressRange` + `prepare` + `WalkPages`，单一 owner，`maint_pins` 风格 | 导入/释放 1,000 次 `vm_stat` 前后无 wired 页泄漏 |
| 3 | 拷贝 + `dc civac` + 发布：§5 逐行拷贝、`MaintainPhysicalRange`、抬 seed（先 A） | 每帧 `seed_before≠seed_after`、`disp_dir == disp_ret`、`surface_fallback` 不增长 |
| 4 | Metal 路径：重转换计数每帧 +1，`MAX_IN_FLIGHT` 不出现 >1 帧停顿 | `converted_count` ≈ 帧数；`WaitFence` p99 < 4 ms（基线原见 `_work/log/2026-12-12-gpu-handover.md` §3，该日志目录 2026-12-17 已清理，以本表数值为准） |
| 5 | 零拷贝变体（可选）：客户端 `bpr=ALIGN(w,512)`，直接解码进导入页 | CPU 拷贝时间 → 0；输出 CRC 与 v137 一致 |

## 8. 风险 / 待验证

| # | 项 | 处置 |
|---|---|---|
| 1 | seed 字段是 `+0x10` 还是 `+0x9c` 未定 | 首版双读 + 日志点名；不行切用户态 write-lock/unlock |
| 2 | 内核直接读 `[surface+0x180]` 有野指针风险 | 只在 `metaCast("IOSurface")` + 窗口校验后读；否则由用户态给几何 |
| 3 | `IOSurface` 页可能 uncached/WC | `dc civac` 门控但**失败开放**（不确定就维护） |
| 4 | IRIS2 512 对齐 vs surface 小 bpr | 强制逐行拷贝；不再尝试整段 memcpy |
| 5 | 与 M1.5 的衔接 | 直接复用 `Iris2Smmu::MapScatter`（1 GiB L3 / 批量 clean / IOVA 复用，v137 已真机验证） |
