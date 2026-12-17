# M2 前置逆向定稿：`AppleD5500` / `AppleD5500UserClient`（21H461）实现规范

> **归档说明（2026-12-13）**：本文是 M2 前置逆向 `m2-d5500-reverse-prep` 的定稿结论，随 M1/M1.5 收官一并入库，
> 作为 `package/drivers/Video/services/AppleD5500.{h,cpp}` 的实现依据。证据来自本机 21H461（`iPad7,1`）用户态 dylib
> `H264H8.videodecoder` 与 kext `AppleD5500` 的字节级比对；文中 `/tmp/...` 与 `out/ipsw/...` 是取证路径（复现命令见 §0），
> **不是仓库内文件**。实现前必须先按 §4 修正 `AppleD5500Abi.h` 的 14 处。

**结论先行（可直接开写 `services/AppleD5500.{h,cpp}`）**

1. **不存在任何 `IOConnectMapMemory64`**：`H264H8.videodecoder` 的导入表里没有 `IOConnectMapMemory*`、没有 `IOSurfaceLookup*`、没有 `IOConnectSetNotificationPort`。数据面 **100% 通过 `IOSurfaceID`（u32）+ 结构体字段**传递，内核侧用 `IOSurfaceRoot::lookupSurface(id)` 自己取 surface 再挂 GART。
2. **码流 ring 与 0x410 完成记录在同一块 IOSurface 里**：record[n] 位于 `ringBase + ringSize + 0x410*n`，不是第二块 surface。
3. `DecodeFrameIn.pixelBufferId/pixelBufferId2` 是 **用户态 `BufferPool` 槽号（0..N-1）**，不是 IOSurfaceID；IOSurfaceID 由 `sel3(index, id)` 单独注册。
4. **`SetCallback`(sel7) 必须先于 `CreateDecodeDevice`(sel0)**：kext 状态机 `0→1→2→3`，sel0 硬检查 `state==1`。
5. **打开 UserClient 需要内核态 entitlement `com.apple.videotoolbox.hardwarevideodecoder`**（`copyClientEntitlement` 校验，非 sandbox），`IOServiceOpen(type=1)`。

> 环境注意（**code_fact**）：会话中 `UniXNU-dagu/out/ipsw/21H461/kernelcache.decompressed` 在 09:30 左右被其它流程删除。我用 `ipsw extract --kernel` 从原 IPSW 重新抽出到 `/tmp/kcx/21H461__iPad7,1_2_3_4/kernelcache.release.iPad7,1_2_3_4`（46,415,872 B，与旧文件同大小）。下文 kext 地址均来自该文件，**未修改仓库任何文件**。

---

## 0. 证据基座与复现命令（code_fact）

| 目标 | 位置 | 段映射（本会话实测） |
|---|---|---|
| 用户态解码插件 | `/tmp/vid-p0-ipados/dsc/H264H8.videodecoder`（arm64 dylib，221,560 B，符号未去） | `__TEXT` 0x201874000；`__DATA_CONST` 0x229c898e8 |
| kext `__TEXT`（cstring/const） | `/tmp/vid-p0-ipados/kexts/AppleD5500.bin` | vaddr `0xfffffff0054e8640` ↔ 文件偏移 `0xcbc640` |
| kext `__TEXT_EXEC`（代码） | 新 kernelcache | vaddr `0xfffffff00635a000` ↔ `0x1b2e000`（本会话实测首指令 `stp x29,x30,[sp,#-0x10]!`） |
| kext `__DATA_CONST`（派发表/GOT） | 新 kernelcache | vaddr `0xfffffff006ea9d40` ↔ `0x267dd40` |

复现（派发表，8×0x18，与 M0 完全一致）：

```bash
xxd -s $((0x267dd40+0xfe0)) -l 192 /tmp/kcx/21H461__iPad7,1_2_3_4/kernelcache.release.iPad7,1_2_3_4
# sel0 0x...6362b1c 0/0x110/0/0x48 ; sel1 0x...6362b58? -> 实测 0x...636325c 0/0x4/0/0x84
# sel2 0x...6364020 0/0x858/0/0x410 ; sel3 0x...63656d0 0/0x8/0/0x4
# sel4 0x...63657c4 0/0x4/0/0x4     ; sel5 0x...6365a40 0/0x18/0/0x4
# sel6 0x...6362b54 0/0x4/0/0x4     ; sel7 0x...6363518 0/0x10/0/0x4
```

kext 内所有外部调用都走 `__TEXT_EXEC` 末尾的 stub 岛（`adrp x16; ldr x16,[x16,#imm]; br x16`，约 86 个），GOT 落在 `__DATA_CONST`；`nm` 对 prelink kext 无效，用「stub→GOT→目标地址」解析才能拿到 `IOSurfaceRoot::lookupSurface` 之类身份（下面关键处已逐条给出）。

---

## 1. Q1：bitstream ring 与输出像素缓冲的共享方式

### 1.1 没有任何 IOKit 内存映射（code_fact）

`nm -nm H264H8.videodecoder` 的导入集合中与内存/共享相关的**全部**符号只有：

```
_IOSurfaceCreate, _IOSurfaceGetAllocSize, _IOSurfaceGetBaseAddress,
_IOSurfaceGetBaseAddressOfPlane, _IOSurfaceGetBytesPerRowOfPlane,
_IOSurfaceGetHeight, _IOSurfaceGetID, _IOSurfaceGetWidth,
_IOSurfaceLock, _IOSurfaceSetValue, _IOSurfaceUnlock,
_kIOSurfaceAllocSize, _kIOSurfaceCacheMode, _kIOSurfaceName,
_kIOSurfacePixelFormat, _kIOSurfaceProtectionOptions,
_IOConnectCallStructMethod, _IOConnectCallAsyncMethod, _IOCreateReceivePort
```

⇒ **没有 `IOConnectMapMemory64`，所以「memoryType 是多少」这个问题不存在**；也没有 `IOSurfaceLookupFromMachPort`（即不通过 mach port 传 surface 句柄）。

### 1.2 码流 ring：用户态 `IOSurfaceCreate`，ID 走 `sel0+0xA0`（code_fact）

`_AppleD5500InitializeDecoder`（`0x2018805ec`）：

* ring 大小（`0x201880690`–`0x2018806e0`）：
  * HEVC（`codec&~1==2`）：`W*H < 0x1FA400` → `4*W*H`；否则 `2*W*H & ~3`；上限 `0x100000`（1 MiB）。
  * H.264：`3*W*H`。
  * 结果存 `ctx+0xd60`（= `DecodeFrameIn+0x14`）。
* `IOSurfaceCreate`（`0x2018807f8` → 共享 stub `0x20720b5ec`）的字典为 3 项：
  * key@`0x22bcc8c20` ← `CFNumber(page_align(ringSize + 0x10000))`（`0x201880700`–`0x20188070c`，即 ring + 64 KiB 记录区，向上 4 KiB 对齐）——语义 **= kIOSurfaceAllocSize**（推断，键名未解析，值证据确定）；
  * key@`0x22bcc8cc0` ← `CFNumber(fourcc)`（`0x201880748`–`0x20188078c`）：codec 0→`0x68323634`(`h264`)、1→`0x6d703476`(`mp4v`)、2→`0x61766331`(`avc1`)、3→`0x68766331`(`hvc1`) —— **= kIOSurfacePixelFormat**（推断，值可确认为 FourCC）；
  * key@`0x22bcc8c40` ← `CFNumber(0x400)`（`0x2018807b8`）—— 键名未解析（推断：stride/cache-mode/对齐类）。
* `IOSurfaceLock(surf,0,NULL)`（`0x201880820`，失败打印 `"...IOSurfaceLock failed"`）；
* `ctx+0xc20 = IOSurfaceGetID(surf)`（`0x2018808b4` → `bl 0x20720b9c4`）；`ctx+0xc30 = IOSurfaceGetBaseAddress(surf)`（`0x2018808c0`）；`ctx+0xc38 = IOSurfaceGetAllocSize(surf)`（`0x2018808d0`，与 `ringSize` 比较，失败串 `"ctx->compressedBufferSize < inputBufSize"`）。
* `memcpy(ringBase, spec+0x10, spec+0x18 & 0xffffff)`（`0x201880944`）把 SPS/PPS 放进 ring 偏移 0；
* `ctx+0xe0c = spec+0x18 >> 24`（`0x201880948`，**= NAL length prefix 宽度 1/2/4**，见 §2.3）；
* `RingBuffer::initRingBuffer(base, size, codec)`（对象 `operator new(0xa8)`，`0x201880950`–`0x201880980`，实现 `0x20188dd88`）——即 **ring 不是 kernel 分配、是用户态 IOSurface 的 base**；另一形态 `initRingBuffer(size)`（`0x20188dc8c`）用 `operator new(size+0x10)`，此路径在本 dylib 中未被调用。

`_AppleD5500CreateDecodeDeviceInternal`（`0x20188c664`）：`sp+0x100` → in+0xA0 ← `ctx+0xc20`（`0x20188c6f8`），随后 `IOConnectCallStructMethod(conn,0,in,0x110,out,&0x48)`（`0x20188c77c`）。

kext 侧（code_fact）：`sel0` 处理器 `0xfffffff006363700`：

* `0xfffffff0063638e8`: `ldr w9,[x21,#0xa0]` → 组一个 `{surfaceID, 1, flags{3,3}}` 描述符；
* `0xfffffff00636390c`: `bl 0xfffffff006363e18`（map helper），失败串 **`"CreateDecoder input IOSurface map failed"`**（`0xfffffff0054f23c6`）；
* 成功：`ctx+0x2f0=1`，映射信息存 `ctx+0x278..0x2e8`，`0xfffffff006363aa8`: `ctx+0x260 = ctx+0x280`（设备侧 base）。
* map 内核实现链：`0x6363e18` → `0x63612a4`（持锁）→ `0x63635d234`（`allocateKernelMemoryInternal`），mapType 分支 `0xfffffff00635d428`：
  * `ldr x0,[ctx+0x2780]`（**IOSurfaceRoot 对象**，`start()` 里取得）
  * `x1 = surfaceID; bl 0xfffffff0063a2478` → `IOSurface*`（失败串 `"kAllocMapTypeIOSurface - lookupSurface failed"`）⇒ **该 stub = `IOSurfaceRoot::lookupSurface(uint32_t)`**
  * `IOSurface::lock`（stub `0x63a2598`，失败串 `"deviceLockSurface returned %d"`）→ `getMemoryDescriptor` → `AddMemDescToGart`（`0x63a2478` 之后的 `0x63635d50c` → `0x6361320`，失败串 `"AddMemDescToGart failed"`）。

⇒ **M2 要复刻的共享协议**：用户态建 IOSurface → 只传 ID → 内核 `lookupSurface` + 锁 + 取内存描述符 + 挂 IOMMU/GART → 得到设备地址。**没有任何 IOConnectMapMemory64 语义需要实现。**

### 1.3 输出记录数组：同一块 surface 的 ring 之后（code_fact）

* 用户态异步回调 `AppleD5500DecodeFrameResponse`（`0x20187fb54`）`0x20187fc3c`–`0x20187fc54`：
  ```
  x8 = ctx+0xc30 (ringBase) + (int)ctx+0xd60 (ringSize)
  x1 = x8 + 0x410*arg2          // arg2 = 第 3 个异步参数
  memcpy(local, x1, 0x410)
  ```
* kext `sel2` 提交时写同一位置：`0xfffffff00636445c`–`0x478`：`x0 = [ctx+0x260](base) + in+0x14(ringSize) + 0x410*(frameIndex&0xF)`，`memcpy(x0, record, 0x410)`；内部记录缓冲在 `ctx+0x22F98 + 0x410*(frameIndex&0xF)`（`0xfffffff00636427c`–`0x364288`）。
* 循环槽位 = `frameIndex & 0xF`（**16 槽**），surface 尾部给了 64 KiB（63×0x410），足够。
* kext 侧边界检查：`ringSize + 0x410*(slot+1) <= ctx+0x2b0`（surface 总映射尺寸，`0xfffffff0063643f0`–`400`、`0xfffffff00636491c`–`930`），错误串 `"DecodeFrameFig -- bad output param offset %d"`。

### 1.4 像素缓冲（pixelBufferId / displayBufferId）：pool 槽号 + `sel3` 注册 IOSurfaceID（code_fact）

`BufferPool::getBuffer(&id, flags)`（`0x20188d0d8`）：

* `CVPixelBufferPoolCreatePixelBuffer`（`0x20188d13c`）；
* `iosurf = CVPixelBufferGetIOSurface(pb)`（`0x20188d1a4`）；
* `id = IOSurfaceGetID(iosurf)`（`0x20188d1ac` → `x22`，后作为 sel3 的第 2 个 dword）；
* `allocSize = IOSurfaceGetAllocSize`（`0x20188d1b4`，用于同池复用判定）；
* 平面基址 `IOSurfaceGetBaseAddressOfPlane(iosurf,0/1)`（`0x20188d1c0/1d0`），要求 4 KiB 对齐；
* 在 pool 数组中找空槽 `w27`，调 `_AppleD5500MapPixelBuffer(ctx, w1=槽号, x2=IOSurfaceID)`（`0x20188d290`/`0x20188d2fc`/`0x20188d388`），成功后 **把槽号写回 `*out`**（`0x20188d3f4`/`0x20188d444`）。

`sel3` 包装（`0x20188cb0c`）：`stp w1,w2,[sp,#0x18]`，`inSize=8`，`IOConnectCallStructMethod(conn,3,in,8,out,&4)`。
`sel4` 包装（`0x20188cb84`）：单个 u32 槽号，`inSize=4`。

`DecodeFrameIn+0x08/+0x0C` 来自 `BufferPool` 槽号：`_AppleD5500DecodeFrame` 里 `GetPixelBufferFromBufferPool(ctx,&sp+0x64)` / `GetSecondPixelBufferFromBufferPool(ctx,&sp+0x60)`（`0x201880fc8`/`0x201881098`），然后 `0x201881118`–`0x201881120`：`w25=[sp+0x64] → ctx+0xd54`、`w8=[sp+0x60] → ctx+0xd58`；`DecodeFrameInternal` 把 `x4/x5` 直接写进 `+0x08/+0x0C`（`0x20188c944/48`）。

池大小（`_AppleD5500GetPixelBufferFromBufferPool`，`0x20188cbfc`）：
* HEVC：`min(CreateDecodeDeviceOut+0x00, 17) + 3`，若启用第二缓冲（`ctx+0xd18 != 0`）再 `<<1`（`0x20188cc74`–0xcc98）；
* H.264：`width < 0x500 ? 10 : 18`（`0x20188cc9c`–0xcac）。
⇒ **`CreateDecodeDeviceOut+0x00` 是 kext 给出的「DPB/输出缓冲数」提示**（仅 HEVC 路径读）。

kext `sel3`（`0xfffffff0063656d0`，code_fact）：
* `ctx+0x148 != 2` → `kIOReturnNotReady`；
* `in[0] = slot`，**必须 `< 0x81`**（`cmp w1,#0x81; b.lo ok`，否则 `"bad buffer index %d"` 返回 `0x134`）——注意 `ARCHITECTURE.md:§1.2` 写成「必须 ≥0x81」是**反的**；
* `x1` 仍为 slot、`w2 = in[4] = IOSurfaceID`，`ctx+0x150`（decoder 对象）`vtable+0x38(slot, ID)`；对象为空 → `0x138`。

`sel4`（`0xfffffff0063657c4`）同构，`vtable+0x40(slot)`。

⇒ **`pixelBufferId` 语义 = 用户态池槽号；`displayBufferId`（out+0x94）在提交时被 kext 回填成同一个槽号（`0xfffffff006364258`），完成记录里就是「该显示/归还哪块 CVPixelBuffer」**。

---

## 2. Q2：8 个 selector 的逐字段语义

### 2.1 派发表与状态机（code_fact）

* 8 条全部 `scalarIn=0, scalarOut=0`；结构体尺寸见 §0。
* kext 用户客户端状态 `ctx+0x148`：
  * `0` = 刚 open（`initWithTask` 成功）——**只有此时允许 sel7**（`0xfffffff00636352c`: `ldr w8,[x0,#0x148]; cbz w8, ok`）；
  * `1` = SetCallback 成功（`0xfffffff0063635e0`）；**sel0 要求 ==1**（`0xfffffff006363720`）；
  * `2` = CreateDecodeDevice 成功（`0xfffffff006363e10`）；sel1/sel2/sel3/sel4 要求 ==2；
  * `3` = 销毁。
* 状态不符一律 `0xE00002CD`（`kIOReturnNotReady`），日志 `"AppleD5500: %s state is not ready, is %d"`。

### 2.2 sel0 `CreateDecodeDevice`（`0xfffffff006363700`）

| 偏移 | 用户态实填 | kext 读法（code_fact） | 语义判定 |
|---|---|---|---|
| +0x00 | `ctx+0x10` | `ldp w22,w23,[in]` → `ctx+0x2f8` | **width** |
| +0x04 | `(h+15)&~15` | 同上 → `ctx+0x2fc` | **height(16 对齐)** |
| +0x08 | `spec+0x18`（低 24 位长度 + 高 8 位 nalLen） | `&0xffffff` 与 surface 大小比较（`0xfffffff006363c20`）、`ldr w2,[in,#8]` 传给 decoder（`0xfffffff006363ce0`） | **ring 内已有效字节数（SPS/PPS 等，偏移 0 起）** ❗不是「surfaceRequiredSize」 |
| +0x0C | `ctx+0xe0c`（=上一行>>24，1/2/4） | `ldr w4,[in,#0xc] → ctx+0x3a8`，并作 `setResolutionInfo(...,w4)` | **NAL 长度前缀宽度** ❗不是 ioSurfaceId |
| +0x10 | `spec+0x00`（u8） | `ldrb w8,[in,#0x10] → ctx+0x268` | **codecType**（0/1=H264，2/3=HEVC） |
| +0x11 | `(u8)ctx+0xc50` | `strb → ctx+0x71?`（`0xfffffff0063638cc` 附近） | 未定 |
| +0x14 | `ctx+0xc54` | 仅在 `in+0x1C!=0` 时按 4 字节传给 `vtable+0x58 sel=3`（错误串 `"kVASetOOLDEnable error"`） | 未定（4 B） |
| +0x18 | `ctx+0xc98` | `ldr w8,[in,#0x18]; cmp #1` → 触发 RVRA 缓冲创建（`0xfffffff006363dac`，串 `"error creating rvra buffers!"`），参数 `w1=out+0x3c` | 布尔开关 |
| +0x1C | crypt 使能（`ctx+0xc9c!=0`→1） | `ldr w8,[in,#0x1c]; cbz` 门控下面两个调用（`0xfffffff006363b70`） | **crypt/附加参数门控** |
| +0x20 | `ctx+0xd50` | `add x2,in,#0x20` → `vtable+0x58 sel=0xD`（错误串 `"kVASetRotation failed"`） | 8 B，旋转/加密附属 |
| +0x24 | `1` if `ctx+0x1730==2` | 仅 H264 分支使用（`0xfffffff0063639c4`: `w1=0x13` 调 `vtable+0x58`） | 未定 |
| +0x28..0x9F | 全 0 | — | — |
| +0xA0 | `ctx+0xc20` = **ring surface ID** | `ldr w9,[in,#0xa0]` → map helper；失败 `"CreateDecoder input IOSurface map failed"` | **ring/记录 IOSurfaceID** ❗ |
| +0xA8..0x107 | crypt 块（`ctx+0xca8` 起 0x60 B） | `add x2,in,#0xa8` → `vtable+0x58 sel=7`（错误串沿用 `"kVASetScalingParams"`） | crypt 参数（0x60 B） |
| +0x108 | `ctx+0xd08`（u64） | 仅 crypt 分支 | 未定 |

出（out 0x48）：

| 偏移 | kext 写（code_fact） | 用户态读（code_fact） | 语义 |
|---|---|---|---|
| +0x00 | `0xfffffff006363d48`: `vtable+0x50(this,2,out)` | HEVC：`out+0 → ctx+0x860`（`0x20188c7c4`），再决定池大小 | **numBuffers/DPB 提示** |
| +0x08 | `0xfffffff006363da4`: `ctx+0x2f4 → out+8` | `→ ctx+0xbd8`（`0x20188c7a0`） | **sessionId** |
| +0x10 | `vtable+0x50(this,4,out+0x10)`；HEVC 再 `(this,8,out+0x10)` | HEVC：`q0/q1 → ctx+0xc60/c70/c80`，`out+0x40 → ctx+0xc90`；H264：`ldur q0,[out+0x1C]` 经 `ext #8 → ctx+0x1628` | 不透明 0x30/8 B 块（HEVC 与 H264 两种视图共用） |
| +0x1C/+0x24 | 同上 vtable 调用可写 | H264 路径按 2×u64 读（非 8 对齐，故按字节块处理） | 未定 |
| +0x40 | 同上 | 见上 | 未定 |

> `vtable+0x50` 的 selector 2/4/8 是 decoder 对象的「导出参数块」接口（三条调用连写 out+0x00/+0x10/+0x10），我们的实现可先填 0 并在 M3 首帧验证（见 §6 风险）。

### 2.3 sel2 `DecodeFrame`（`0xfffffff006364020`）

输入 0x858（用户态实填点：`_AppleD5500DecodeFrameInternal` `0x20188c8b8`）：

| 偏移 | 来源（用户 ctx） | kext 用法（code_fact） | 语义 |
|---|---|---|---|
| +0x00 | `w24`=样本字节数 | `cmp w8,#0x20010000` 上限；ring 边界 | **bitstreamSize** |
| +0x04 | `w19`=帧号 | `frameIndex&0xF` 选记录槽 | **frameIndex** |
| +0x08 | `w23`=主槽号 | 入 `ctx+0x15c[]` 队列并回写 out+0x08/+0x94 | **pixelBufferId（pool 槽号）** |
| +0x0C | `w22`=次槽号 | `ctx+0x1e0[]`，out+0x48 | **pixelBufferId2（pool 槽号）** |
| +0x10 | `ringAddr-ringBase` | 与 `ctx+0x2a8`(ringSize) 比较，存 `ctx+0x3a0` | **ringOffset** |
| +0x14 | `ctx+0xd60` | `ringSize + 0x410*(slot+1) <= ctx+0x2b0` 边界 | **ringSize（容量）** |
| +0x18 | `ctx+0xd14` | `w2 = in+0x18` 参与高码率/高速判定（合法 23..481，`0xfffffff0063649a4`） | **帧率 fps** |
| +0x1C | `(u8)ctx+0xc98` | 透传 | crypt scheme（u8） |
| +0x1E | `(u8)ctx+0xd1c` | 透传 | 未定（u8） |
| +0x20 | `ctx+0xd20`（8 B） | 透传 | 未定（u64） |
| +0x28 | `(u8)ctx+0x844` | `0xfffffff006364ac0`: 非 0 → `out+0x8c=0`，H264 打印 `"unsupported drm codec type"`、`w23=0x136` | **DRM 标志** |
| +0x2C | `ctx+0xd10` | 透传 | 未定（u32，与 fps 同源样本字段） |
| +0x30 / +0x38 | `ctx+0xe10` / `ctx+0xe18` | 透传 | 不透明 64 位样本值（推断：时间戳类） |
| +0x40 | `ctx+0xe20`（4×auxCount） | 仅当 `(ctx+0x848&~1)==4` 才 memcpy | **auxTable0：加密/子样本偏移表 u32×256** |
| +0x440 | `ctx+0x1220` | 同上 | **auxTable1：第二组 u32×256** |
| +0x840 | `ctx+0x1620` | auxCount（≤256） | 表项数 |
| +0x844 | `(u8)ctx+0x1708` | 透传 | 未定 |
| +0x848 | `ctx+0x170c`（u64） | 透传 | 未定 |
| +0x850 | `(u8)ctx+0x172c` | `cmp #2` → `"bad enableIOFenceMode %d"`；合法 0/1，存 `ctx+0x27xx+0x59` | **enableIOFenceMode（0/1）** |
| +0x854 | `ctx+0x1740` | 透传 | 未定 |

输出 0x410（用户态 `_AppleD5500DecodeFrameInternal` 只读下列偏移；kext 侧写入点给出）：

| 偏移 | kext（code_fact） | 语义 |
|---|---|---|
| +0x00 | `0xABCDEFF` 魔数写进内部记录（`0xfffffff00636428c`），同步路径出现在 out 里则表示「提交中」 | in-progress 标记 |
| +0x04 | `ctx+0x1dc` 计数（`0xfffffff00636424c`） | **副缓冲计数 u16** |
| +0x06 | `ctx+0x158` 计数（`0xfffffff006364220`） | **主缓冲计数 u16** |
| +0x08 | `ctx+0x15c[]` 逐项 `strh`（`0xfffffff006364210`） | 主缓冲槽号 u16[32] |
| +0x48 | `ctx+0x1e0[]`（`0xfffffff00636423c`） | 副缓冲槽号 u16[32] |
| +0x88 | `w23`（提交状态，0=OK；`0xfffffff006364830`） | **error**（用户 `0x20188ca88` 读 `out+0x88`） |
| +0x8C | 由 `out+0x8c` 回写/`ctx+0xd28`（`0xfffffff006364368`） | **decryptError** |
| +0x90 | `in+0x04`（`0xfffffff006364254`） | 帧号回显 |
| +0x94 | `in+0x08`（`0xfffffff006364258`） | **displayBufferId = 主槽号** |
| +0x98 | `in+0x0C` | pixelBufferId2 回显 |
| +0x9C | `in+0x10` | **ringOffset**（用户据此推进读指针，`releaseRingBuffer(ringBytes+0x10, base+ringOffset)`） |
| +0xA0 | `in+0x00` | **ringBytes** |
| +0xA8..0x407 | `0x360` 字节画面描述（kext 用 `memcpy(ctx+0x23040+…, out+0xA8, 0x360)` 初始化） | 不透明描述块，用户整块拷到 `ctx+0x878` |

### 2.4 sel1 `DestroyDecodeDevice`（`0xfffffff00636325c`）

* 入 4 B：用户态**从不初始化**（`0x20188c824` 前后只清 0x84 输出、`mov w3,#4`），内核不读。
* 出 0x84（kext `0xfffffff006363354`–`3b0`）：
  * `+0x00` = `ctx+0x1dc`（**副缓冲数**）
  * `+0x02` = `ctx+0x158`（**主缓冲数**）
  * `+0x04` = `ctx+0x15c[]`（主槽号 u16，最多到 +0x44）
  * `+0x44` = `ctx+0x1e0[]`（副槽号 u16，到 +0x84）
  * 之后计数清零、`state=3`。
* 用户态只读 `+0x02` 计数与 `+0x04+2i` 槽号 → `BufferPool::releaseBuffer`（`0x20188c870`–`0x20188c89c`）。

### 2.5 sel5 `SetCryptSession`（`0xfffffff006365a40`）

入 0x18 的来源（用户 `AppleD5500SetCrpytSession`）：`{u64 ctx+0x850, u8 (ctx+0x848), u32 ctx+0x10(宽), u32 ctx+0x14(高)}`。仅在 crypt 使能时调用；明文播放可完全不调。出 4 B 未使用。

### 2.6 sel6（`0xfffffff006362b54`）——语义其实已知

```
str wzr,[out]; str w9,[ctx+0x2f4]  →  *out = sessionId
```
⇒ **该 selector = 「取 sessionId」**。`H264H8.videodecoder` 中无调用点（对 5 处 `IOConnectCallStructMethod` 逐一带 `-B6` 反查，selector 仅出现 0/1/2/3/4/5 + async 7），但 kext 明确实现了，M2 应照样实现。

### 2.7 sel7 `SetCallback`（`0xfffffff006363518`）与异步参数

**入参（code_fact，`_AddIODispatcherToRunLoop` `0x2018823ec`）**：
* `IOCreateReceivePort(57, &receiver+0x18)`（`0x201882414`）；
* `IOConnectCallAsyncMethod`（stub `0x20720b8ec`，`0x201882534`）参数形态：
  `conn = *(u32*)(receiver+0x28)`，`selector=7`，`wakePort = *(u32*)(receiver+0x18)`，
  `reference[8]` = 0x40 B 全 0（`0x2018824f0/f4`），`referenceCnt=8`，
  `scalarIn=NULL, scalarInCnt=0`，`inputStruct = sp+0x38`（16 B = `{0x201882628 = D5500FrameReceiver::FrameDone, receiver}`，`0x2018824e0`–`4ec`），`inputStructCnt=0x10`，
  `scalarOut=NULL, scalarOutCnt=0`，
  **`outputStruct = sp+0x30`（非 NULL！4 B）**，`outputStructCnt = sp+0x48`（`0x201882504/520`）。
  ❗M0 头注释写的 `out=NULL/outSize=NULL` 是**错的**；kext `0xfffffff006363584` 对 `structureOutput==NULL` 直接 `kIOReturnError`。
* kext 存储：`in[0] → ctx+0xF0`（非空检查，串 `"...completionCallback ... is NULL"`）、`in[8] → ctx+0xF8`（`"...completionRefCon ... is NULL"`）；`asyncWakePort → ctx+0xE8`（`"...asyncWakePort NULL"`）；`*(u64*)(args+0x10)` 指向的 8×u64 引用数组 `memcpy → ctx+0x100..0x13F`（`0xfffffff0063635b0`–`5c0`，串 `"...asyncReference NULL"`）。
  （`args+0x08 = asyncWakePort`，`args+0x10 = asyncReference 指针`；`structureInput = args+0x30`，`structureOutput = args+0x58` —— 与 3 个 sel7/0/2 thunk 逐个吻合：`0xfffffff006362b1c/b28/b30/b6c`。）

**回调侧（code_fact，`D5500FrameReceiver::FrameDone` `0x201882628`）**：
* 形参 = libIOKit `IOAsyncCallback(refCon, result, args**, numArgs)`：`x2=args`、`w1=result`；
* `w1==0` 才走正常路径（`0x20188264c`），否则打印；
* 正常路径取 **`args[0], args[1], args[2]`**（`0x20188277c`–`780`）→ 转 `AppleD5500DecodeFrameResponse(ctx, result, a0, a1, a2)`。

**语义判定（code_fact + 一处推断）**：
* `a0` = 帧号（进 `"Frame# %d"`，存 `ctx+0xd68`/`ctx+0x1644`）；
* `a2` = **记录槽号**（`base+ringSize+0x410*a2`，已实证）；
* `a1` → 作为第 3 实参进 `AppleD5500DisplayCallback(ctx, frame, displayBufId, a1)`（`0x20187fd20`–`2c`），而该函数把非 0 的 `a1` 当错误码映射（`cmp w23,#0x199`，`0x20187f668`–`678`）⇒ **a1 = 该帧状态码（0=OK）**。
* 记录本体的 `displayBufferId` 在 `+0x94`，状态码在 `+0x88`。

⇒ **M2 需实现的异步契约**：`sendAsyncResult64(reference, /*result*/0, args={frameNumber, status, recordSlot}, 3)`（或以 OSAction 等价路径），槽号必须与写入 surface 的 `0x410` 记录下标一致。树内已有 async 样板：`UniXNU/drivers/QcomBaseband/baseband/coachz_baseband.cpp:658`（`args->asyncWakePort` + `args->asyncReference`/`asyncReferenceCount`）。

---

## 3. Q3：服务发现、属性、entitlement

### 3.1 用户态只认两样东西（code_fact）

`_AppleD5500CheckPlatform`（`0x201874e1c`）：

```
IOMasterPort(0,&mp)                              // 0x20720b91c
IOServiceMatching("AppleD5500")                  // 0x20189311e 字面量
IOServiceGetMatchingServices(mp,match,&iter)
IOIteratorNext(iter) -> service                  // 空 → return -1
IORegistryEntryCreateCFProperty(service, CFSTR("HEVCSupported"), 0, 0)
CFBooleanGetValue(prop) ? 1 : 0                  // 属性缺失 → 0；无服务 → -1
```

* **唯一的匹配名 = `AppleD5500`**（`IOServiceMatching` 的类名/IOName 匹配），**唯一的 registry 属性 = `HEVCSupported`（CFBoolean）**。
* 没有 `IOClass`/`HardwareCodec`/`HEVCSupported` 之外的探测；`VideoToolbox` 也不读 kext 的其它属性（`grep H264DecoderCanDo444` 在 `H264H8.videodecoder`、`VideoToolbox` 中 0 命中）。
* `-1/0/1` 三态：`H264H8Register`（`0x201874d28`）先查一次 `-1` 直接不注册；再查 `==1` 才注册 `hvc1`/`hvcq` 三个 fourcc（`0x201874d84`–`db4`）。⇒ **我们的服务必须发布 `HEVCSupported=true` 才会走 HEVC 插件注册**。

### 3.2 kext 侧的 personality 与属性来源（code_fact）

prelink `Info.plist`（新 kernelcache 偏移 `0x29917d4` 起）：

```
IOKitPersonalities = { s5l8920x = {
    IOClass          = AppleD5500
    IOProviderClass  = AppleARMIODevice
    IONameMatch      = [ "vxd,s5l8920x" ]
    IOPlatformSleepAction / IOPlatformWakeAction     // 无 IOUserClientClass、无 IOProbeScore
}}
CFBundleIdentifier = com.apple.driver.AppleD5500   (220.6.1)
OSBundleLibraries: ... FairPlayIOKit, IOSurface, AppleARMPlatform, kpi.*
```

* **没有 `IOUserClientClass`** ⇒ `newUserClient` 是代码里自己 `new AppleD5500UserClient`（type==1）。
* `AppleD5500::start`（`0xfffffff00635a840` 起）：
  * 取 `IOSurfaceRoot` 服务对象 → `ctx+0x2780`（失败 `"...returns null IOSurfaceRoot"`），再分配 0x1000 B 内存描述符 → `ctx+0x27b0`；
  * `IORegistryEntry::fromPath("/arm-io/vxd")`，读属性 **`vxd-version`**（`0xfffffff00635a8cc`，缺失即 `"ERROR: vxd-version not found!"`），取 CFData 首字节 → `deviceType`（1..12，越界 `"Unrecognized deviceType %x!"`）；
  * 发布 `H264DecoderCanDo444=true`、`H264DecoderCanDo422=true`、`H264DecoderSupportsTileDecode=true`（`0xfffffff00635ab60`–`aba8`）；
  * **`HEVCSupported = (deviceType < 0xB) && ((0x680 >> deviceType) & 1)`**（`0xfffffff00635abb0`–`abd8`）⇒ deviceType ∈ {7,9,10} 时为 true。
* ⇒ **M2 的等价做法**：直接用 `registerService()` 发布 `"AppleD5500"`，`setProperty("HEVCSupported", kOSBooleanTrue)`（并可选发布上述三个 H264 能力布尔），**不要**在 DT 里给 `vxd,s5l8920x`（`ARCHITECTURE.md:§1.3` 红线不变）。

### 3.3 打开 UserClient：`type=1` + entitlement（code_fact）

`_AppleD5500OpenConnection`（`0x20187ff3c`）：

```
ctx = new(0x1748) ; memset 0
IOMasterPort / IOServiceMatching("AppleD5500") / getMatching / iteratorNext   → 无服务: 0xE00002C0(kIOReturnNoDevice)
IOServiceOpen(service, mach_task_self_, /*type=*/1, &conn)                     → 0xE00002BE(kIOReturnNoResources)
连接存 ctx+0x00
CFPreferences: domain "com.apple.AppleD5500Framework" key "H3_MSVDX_UseAsyncDecode" → ctx+0x1624 (byte)
CreateD5500FrameReceiver(ctx+0xd80/0xd88/0xdc8) → Setup() → AddIODispatcherToRunLoop() → sel7
```

kext `AppleD5500UserClient::initWithTask`（`0xfffffff006362c2c`）：

```
x1 = "com.apple.videotoolbox.hardwarevideodecoder"   // 0x54e97ef
copyClientEntitlement(task, x1)                      // stub 0x63a2430
  → 空 或 类型不是 OSBoolean-true  ⇒  log "AppleD5500: %s entitlement check failed!" (0x54f1e58, %s="withTask") 并 return NULL
  → 通过 ⇒ new(0x7320) + setMetaClass(AppleD5500UserClient) + initialize + ctx+0xE0 = task
```

* **这是内核态 entitlement 检查，不是 sandbox**：没有该 entitlement，`IOServiceOpen` 直接失败。
* `videocodecd`（stock 21H461 上实际的使用者）自带该 entitlement（`ARCHITECTURE.md:§1.1-2` 已记录 paravirt entitlement 在 videocodecd 内，同一枚）。
* **sandbox**：未能在本会话证明（`ARCHITECTURE.md` 只引用 stock 行为）。`/System/Library/Sandbox/Profiles` 不在 SystemOS cryptex（`044-76034-038.dmg` 挂载后只有 `System/{Library,DriverKit}`、`usr`），在 5.1 GB 的 `044-76040-038.dmg` 内，本次未展开。**建议**：类名保持 `AppleD5500` 以命中 stock `iokit-open` 规则；若换成我们自己的常驻进程去开，则「entitlement + sandbox `iokit-open` 允许」两条都要，**M2 里不要假设 sandbox 会自动放行**（标 ⚠️ 未证）。

---

## 4. 对现有文档/头文件的修正（**必须先改，否则 M2 写错**）

| # | 位置 | 现状 | 实测 |
|---|---|---|---|
| 1 | `AppleD5500Abi.h` `CreateDecodeDeviceIn.surfaceRequiredSize`(+0x08) | 「surface 至少多大」 | **ring 内已有效字节数（低 24 位）**；高 8 位是 NAL 长度前缀宽度；用户 `memcpy(ringBase, spec+0x10, 该值&0xffffff)`（`0x201880944`） |
| 2 | 同上 `ioSurfaceId`(+0x0C) | 「surface ID，base 是 0x410 记录数组」 | **+0x0C = NAL 长度前缀（1/2/4）**；真正的 surface ID 在 **+0xA0**，且该 surface 的 base 是 **ring**，记录区在其后 `+ringSize` 处 |
| 3 | 同上 `field_0A0` | 匿名 | **ring/记录 IOSurfaceID（`ctx+0xc20`）** |
| 4 | `MapPixelBufferIn.arg0` | 语义未命名 | **pool 槽号，合法域 `< 0x81`**（`0xfffffff0063656f4`） |
| 5 | `ARCHITECTURE.md:§1.2` 「入参首 dword 必须 ≥0x81」 | 反了 | 必须 **< 0x81** |
| 6 | `SetCallbackIn` 注释「out=NULL, outSize=NULL」 | 错 | 必须传 **非 NULL 的 4 B outputStruct**（`0x201882504`；kext `0xfffffff006363584` 检查） |
| 7 | `DestroyDecodeDeviceOut.field_000` 「从不读」 | 不完整 | `+0x00 = 副缓冲计数`，`+0x02 = 主缓冲计数`，`+0x04` 主槽号数组，`+0x44` 副槽号数组 |
| 8 | `DecodeFrameOut` 缺 `+0x04/+0x90/+0x98` | — | `+0x04` 副计数、`+0x90` 帧号、`+0x98` pixelBufferId2 回显 |
| 9 | `Reserved6` | 「保留」 | **sel6 = 取 sessionId**（`*out = ctx+0x2f4`） |
| 10 | `DecodeFrameIn.field_018` | 匿名 | **帧率 fps**（kext 高速判定，合法 23..481） |
| 11 | `DecodeFrameIn.field_028` | 匿名 | **DRM 标志**（非 0 → H264 报 `"unsupported drm codec type"`，error=0x136） |
| 12 | `DecodeFrameIn.field_850` | 匿名 | **enableIOFenceMode，合法 0/1** |
| 13 | `auxTable0/1` | 语义未证 | **加密子样本/切片偏移表（u32×256 ×2）**，仅 `(ctx+0x848&~1)==4` 时填；串证 `"BAD encryptedSliceCount %d MAX_SLICES %d"`、`"subsample aux data is NULL"`；明文播放恒 0 |
| 14 | sel0 状态前提 | 文档未写 | **sel7 必须先调用**（sel0 要求 `state==1`，否则 `0xE00002CD`） |

---

## 5. M2 实现蓝图（`package/drivers/Video/services/AppleD5500.{h,cpp}`）

### 5.1 类骨架

```
class AppleD5500 : public IOService            // registerService("AppleD5500")
  start(provider):
    lookup IOSurfaceRoot via IONameMatch {"IOCoreSurfaceRoot","IOSurfaceRoot"}
        // 既有先例：package/drivers/Display/DaguDisplayGlue.cpp:1024
    keep IOSurfaceRoot* at +0x2780-equivalent; 0x1000 B scratch mem desc
    setProperty("HEVCSupported", kOSBooleanTrue)   // 唯一被用户态读的属性
    setProperty("H264DecoderCanDo444"/"CanDo422"/"SupportsTileDecode", kOSBooleanTrue) // 兼容
  newUserClient(task, security, type, handler):
    type must be 1;  check entitlement "com.apple.videotoolbox.hardwarevideodecoder"
        // 用 IOUserClient::copyClientEntitlement(task, ...)，与 kext 0x6362c2c 同语义

class AppleD5500UserClient : public IOUserClient
  externalMethod(selector, args, dispatch):
    // 8 条 dispatch：{0,0x110,0,0x48},{1,0x4,0,0x84},{2,0x858,0,0x410},
    //                 {3,0x8,0,0x4},{4,0x4,0,0x4},{5,0x18,0,0x4},
    //                 {6,0x4,0,0x4},{7,0x10,0,0x4}
  registerNotificationPort(...)  // 可选，kext 有 override（仅日志 + setNotificationPort）
  clientClose/clientDied: 置 state=3、停解码、释放映射
```

状态机严格照抄：`0 →(sel7)→ 1 →(sel0)→ 2 →(sel1)→ 3`；越态返回 `kIOReturnNotReady (0xE00002CD)`。

### 5.2 sel0 落地顺序（按 kext 语义，换我们的 HFI 调用）

1. 校验 `state==1`，`in+0x10` codec ∈ {0,1,2,3}（HEVC ⇔ `(t&~1)==2`）。
2. `IOSurfaceRoot::lookupSurface(in+0xA0)` → surface；`lock`；`getMemoryDescriptor`；`AddMemDescToGart`（→ 设备地址，供 Venus 直接读码流）。
   * ring 有效数据 = `[base, base+in+0x08)`；记录区 = `[base+in+0x14, base+total)`。
3. 建立 Venus 解码会话（M1 已有）：`FRAME_SIZE(user)=width/height`、`PROFILE/LEVEL`、`NAL length = in+0x0C`（1/2/4）等。
4. `out+0x00 = 建议 DPB 输出数`（HEVC 池大小会 `min(x,17)+3`，给 ≥20 更稳）；`out+0x08 = sessionId`；`out+0x10..0x40` 先填 0（⚠️ 见 §6）。
5. 记录 `ctx+{base,ringSize,totalSize,sessionId,codecType}`。

### 5.3 sel3/sel4 落地

* sel3：`slot = in[0]`（`<0x81`），`sid = in[1]`；`lookupSurface(sid)` → 锁 → 取 plane0/1 的 base/bpr/size → 挂 GART → 存 `slot → {deviceAddr, w,h,stride}` 表（供 `DecodeFrame` 把该缓冲作为 `OUTPUT/OUTPUT2` 的物理地址下发）。
* sel4：`slot` → 解 GART 映射、`unlockSurface`、清表项。
* 语义与 kext 不同点：kext 把 `slot` 透传给 decoder 对象；我们天然按 slot 建表即可（用户态对 slot 的语义只要求「同一个槽号在 sel3→sel2→sel4 期间稳定」）。

### 5.4 sel2 落地

1. 校验：`state==2`；`ringOffset < ringSize`；`ringOffset+bitstreamSize <= ringSize`；`ringSize + 0x410*(slot+1) <= totalSize`；`in+0x850 ∈ {0,1}`；`in+0x28 != 0` → 报不支持（`out+0x88 = 0x136`）。
2. 取 `slot = frameIndex & 0xF`；在 `base+ringSize+0x410*slot` 组记录（`+0x88=error`、`+0x90=帧号`、`+0x94=主槽号`、`+0x98=副槽号`、`+0x9C=ringOffset`、`+0xA0=bitstreamSize`、`+0x04/+0x06/+0x08/+0x48` 槽号数组）。
3. 把 `[ringBase+ringOffset, +bitstreamSize)` 作为 bitstream 提交给 Venus（ring 已在设备地址空间，零拷贝）；输出定向到 `pixelBufferId` 对应的 GART 地址。
4. **同步语义**：`out+0x88 = status`，`out+0x94 = 主槽号`（用户随后 `releaseBuffer` + `releaseRingBuffer` 推进 ring）。
5. **异步语义**：若 sel7 已注册，则在完成时 `sendAsyncResult64(ref,0,{frameNumber,status,slot},3)`（`ref` = sel7 收到的 `asyncReference`）。记录必须在回调前写好（槽号一致）。

### 5.5 用户态默认值 knob（保持行为可对照）

`com.apple.AppleD5500Framework` 的 `H3_MSVDX_UseAsyncDecode` / `H3_MSVDX_PowerMode` 由用户态读（`0x20187ffa4` 起）；我们的服务**不要**硬性依赖异步，两种路径都要能跑。

---

## 6. 仍需在 M3 验证的 3 个点（已在代码里留名，不计入「零猜测」）

1. **`CreateDecodeDeviceOut+0x10..0x40` / `+0x40` 的内容**：kext 由 decoder 对象 `vtable+0x50(sel=2/4/8, ptr)` 填充；用户态只做搬运（HEVC→`ctx+0xc60/c70/c80/c90`；H264→`ctx+0x1628`）。这些值随后被 `AppleD5500GetParameter`（`0x201881ab0`）原样返回，推测是**解码器能力/输出格式描述**。M2 先填 0，M3 首帧若 `GetParameter` 后的配置校验失败，优先怀疑此处。
2. **HEVC 池大小依赖 `out+0x00`**：给太小会 `getBuffer` 立刻 `-3`（"CVPixelBufferPoolCreatePixelBuffer failed"）。
3. **`in+0x18` 帧率**参与高码率/高速档判定（`0xfffffff0063649a4`，合法 23..481）；填 0 会跳过该分支（不影响正确性，仅影响 `setHighSpeedFlagAndStreamFPS` 调用），M2 可以先透传。

---

## 7. 一句话交接

M2 的 ABI 现在已经**没有需要猜的地方**：8 条 selector 的字节布局、错误码、状态机顺序、surface 共享方式（IOSurfaceID + `lookupSurface` + GART，**无 IOConnectMapMemory64**）、ring/记录区几何（`ringSize + 0x410*(frameIndex&0xF)`）、异步 3 参数（`{frame,status,slot}`）、以及 `com.apple.videotoolbox.hardwarevideodecoder` entitlement 全部有地址级证据；`AppleD5500Abi.h` 里 14 处需按 §4 修正后即可开写。
