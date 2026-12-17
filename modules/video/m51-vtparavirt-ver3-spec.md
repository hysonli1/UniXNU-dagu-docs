# M5.1 — `AppleVideoToolboxParavirtualizationDriver` (`VtParavirt`, `,ver=3`) 逐字节协议规范

> 目标：为 iPadOS **17.7.11 (21H461)** 的硬件视频编码接入给出零歧义蓝图。
> 对端权威 = `/tmp/vtdyld/VideoToolboxParavirtualizationSupport`（37.8 MB，`AppleParavirtGPU-1`，**整个 guest 传输层只有 1564 B 代码**）+
> `/tmp/vtdyld/VideoToolbox`（42.2 MB，`VideoToolbox-3115.7.1.101.6`，`ParavirtualizedVideoEncoder_*` 全部实现）。
> 参考实现 = `refs/.../SM8550_UniXNU-sheng-UniXNU/drivers/QcomIris/kernel/{VtParavirt.cpp,VtHost.cpp,VtWire.h}`（iPadOS 27 / `,ver=6`）。
>
> 标注约定：**[F]** = 反编译/源码实证（给出函数+虚拟地址或 file:line）；**[I]** = 推论（给出推理链）；**[U]** = 未决。

---

## 0. 结论速览（先看这 11 条）

1. **[F] 传输层与 `,ver=6` 逐字节相同**：服务名、`IOUserClient` 类型 0、5 个 selector、6 个 scalar 输入的 selector 3、notification port type 0 + `IODataQueue`、首次 16 KiB 发送缓冲——21H461 的 1564 B 传输层与 `sheng/VtParavirt.cpp` 一一对应（见 §2）。
2. **[F] 唯一的版本差异是 `,ver` 的数值：21H461 发 `,ver=3`**（`encs`、`decs`、`+enc` 三处都是立即数 3）。`sheng` 发 6。
3. **[F] `encs` / `,enc` 能力表 schema 在 ver=3 与 ver=6 完全一致**（5 个键，见 §5），但 21H461 **不读** `,hin` / `VTHostBuildVersion`（ver=6 才读；缺了不影响）。
4. **[F] `+enc` 回复的 `,ver` 不是装饰**：它被存进 session 结构 `+0x50`，随后作为参数传给 `VTParavirtualizationMessageCopyCMSampleBuffer()`（样本缓冲反序列化）。**必须回 3**，回 6 有解析风险。
5. **[F] 输出码流必须是 AVCC（每 NAL 4 字节大端长度前缀），不是 Annex-B**；SPS/PPS/VPS **不内联**，走 `Efds` 的 `,ext`（`avcC`/`hvcC`）。v155 实测 IRIS2 输出是 Annex-B ⇒ 必须做 AnnexB→AVCC 转换（§6）。
6. **[F] 输入帧载体**：`Epba` 下发 `CVPixelBufferPool` 属性（`420v`/`420f` NV12，两个都要列，§7.1），guest 建池；`efrm` 携带 **IOSurfaceID**（selector 3 的第 1 个 surface）与像素缓冲 UUID `,uui`；分辨率来自 `esta` 的 `,vdi`。
7. **[F] 防回归关键**：`decs` 必须**回一个空数组**（`{",dec":[], ",ver":3}`），不能沉默。VT 的 decoder loader 是同步等待，不回会挂住 `videocodecd` 的解码路径。
8. **[F] 能力注册完全由服务存在与否驱动**：guest 侧 `_vtLoadParavirtualizedVideoEncoders/Decoders` 都是 `dispatch_once`，找到 `AppleVideoToolboxParavirtualizationDriver` 才会发 `encs`/`decs`；每个进程只问一次 ⇒ 服务必须在 `videocodecd` 启动前发布。
9. **[F] 一次 `efrm` 只允许 1 个 IOSurface**（`mov w2,#1`），`efrm` 立即回 `,err` + `,inf`，编码结果异步走 `Eemt`。
10. **[F] 所有 host→guest 请求必须置 flag=2（host request）**；guest 用 `flags bit1` 判断“必须回一条 reply”。分片用 `0x10`（只有非末片），末片置 2。
11. **[F] 首个 `efrm` 之前必须回 `epfr ,err=0`（`v159` 根因）**：H.264 的 `WK_RTCVideoEncoderH264::configureCompressionSession`（`0x1e11751cc`）不预热，首帧 `i=0` 才懒触发 `'epfr'`；回非 0（含 `v158` 把它当未知消息回的 `-12908`）⇒ 该帧 `efrm` 被跳过 ⇒ WebCodecs 丢 `ts=0` 并报 `EncodingError: Encoding task failed`。HEVC 因 `configureCompressionSession`（`0x1e1177050`）显式预热并忽略返回值而 10/10 无感（§4.1）。失效/未知会话回 `-12903`。

---

## 1. 证据锚点

| # | 二进制 | 符号 / 地址 | 用途 |
|---|---|---|---|
| E1 | `VideoToolboxParavirtualizationSupport` | `_VTParavirtualizationGuestSupportSetUpWithHandlers` @ `0x219bff784` | 匹配服务、`IOServiceOpen`、通知端口、selector 0 |
| E2 | 同上 | 局部发送路径 @ `0x219bff93c` | selector 3 输入形状、缓冲增长、`IOSurfaceGetID` |
| E3 | 同上 | `RegisterGuestUUID` @ `0x219bffb78` / `Deregister` @ `0x219bffba4` | selector 1 / 2，16 字节 struct |
| E4 | 同上 | `SendRawMessageToHost` @ `0x219bffbd0` | 消息组装（iovec 求和、≥48B、≤5 surface） |
| E5 | `VideoToolbox` | `_vtLoadParavirtualizedVideoEncoders` @ `0x197ac7800` | `encs` + `,ver=3`、`,enc` 解析、5 个键 |
| E6 | 同上 | `_vtLoadParavirtualizedVideoDecoders` @ `0x197abe860` | `decs` + `,ver=3`、`,dec` |
| E7 | 同上 | `_ParavirtualizedVideoEncoder_CreateInstanceWithSpecification` @ `0x197ae3db8` | `+enc`（`,cod`/`,ver`/`,cid`）、`,err`/`,ver` 回复、handler 注册 |
| E8 | 同上 | `_ParavirtualizedVideoEncoder_StartSession` @ `0x197ae54ac` | `esta`（`,vdi`） |
| E9 | 同上 | `_ParavirtualizedVideoEncoder_EncodeFrame` @ `0x197ae557c` | `efrm`（`,frm`/`,pts`/`,dur`/`,fpr`/`,uui`）+ 1 surface |
| E10 | 同上 | `_ParavirtualizedVideoEncoder_CompleteFrames` @ `0x197ae5844` | `ecfr`（`,pts`） |
| E11 | 同上 | `_ParavirtualizedVideoEncoder_SetProperty` @ `0x197ae53b8` | `eset`（`,key`/`,val` plist） |
| E12 | 同上 | `_ParavirtualizedVideoEncoder_CopyProperty` @ `0x197ae52a8` | `ecop`（`,key`→`,val`） |
| E13 | 同上 | `_ParavirtualizedVideoEncoder_CopySupportedPropertyDictionary` @ `0x197ae5924` | `esup`→`,sup` |
| E14 | 同上 | `_ParavirtualizedVideoEncoder_Invalidate` @ `0x197ae5054` / `Finalize` @ `0x197ae50f8` | `einv` / `-enc` |
| E15 | 同上 | 会话 handler（block invoke）@ `0x197ae406c` | host→guest：`Eemt`/`Epba`/`Efds`/`TEcc`/`TEem`/`TEsc`/`TE` / `Bye!` |
| E16 | 同上 | `_vtParavirtualizationGuestDispatchOneMessageFromHost_block_invoke` @ `0x197bdd60c`；队列 drain block @ `0x197bdd2d8` | IODataQueue 出队与分发 |
| E17 | 同上 | `_VTParavirtualizationCreateMessageAndByteStream` @ `0x197bda7a4` | 48 字节 `vtpv` 头（立即数 `0x76747076`） |
| E18 | 同上 | `_VTParavirtualizationCreateSampleBufferFromSerializedAtomDataBlockBuffer` @ `0x197acdb70` | `,sbf` 原子树（`sbuf/nsmp/opts/sary/aray/sdat/ssiz/stia/fdsc/dict` 全部命中） |
| E19 | kernelcache 21H461 | `strings` 命中 `AppleVideoToolboxParavirtualizationDriver` / `…UserClient` | 内核侧两个类名确实存在（每串前有 1 字节类型前缀 `h`/`l`） |
| E20 | 参考实现 | `VtParavirt.cpp:9-15, 187-312`；`VtHost.cpp:1539-1548, 1660-1810, 2197-2290, 2020-2125`；`VtWire.h` | ver=6 对照与语义 |
| E21 | `VideoToolbox` | `_ParavirtualizedVideoEncoder_PrepareToEncodeFrames` @ `0x197ae5a78` | `epfr`：flags=`kFlagRequest(1)`、带会话 UUID、空负载、同步读 `,err` |
| E22 | `WebKit`（WebCodecs 侧） | `WK_RTCVideoEncoderH264::configureCompressionSession` @ `0x1e11751cc`；`WK_RTCVideoEncoderH265::configureCompressionSession` @ `0x1e1177050` | 前者不预热（首帧懒触发 `epfr`）；后者显式调用准备接口并忽略返回值 |
| E23 | `VideoToolbox` | `_vtCompressionSessionPrepareToEncodeFramesInternal` @ `0x1978b4b50`；错误回调 @ `0x1978b5814` | 该函数**失败也会置 `[session+0x60]=1`**；H.264 首帧错误经此回调 `status=-12908` |

> **[F] `encs` 的 3 是立即数**：`0x197ac7864 mov w0,#0x6373 "sc"; movk 0x656e "en"` ⇒ `0x656e6373` = `"encs"`；`0x197ac7884 mov w2,#3` ⇒ `,ver 3`。
> **[F] `,enc` 键名解析链**（`__DATA_CONST.__cfstring` + `__cstring`）：`0x1e73e79f0 → 0x1e742b990 → chars@0x197c015ae len 11 = "VTCodecType"`；`0x1e73e7a30 → … = "VTRating"(len 8)`；`0x1e73e7a10 → … = "VTCodecName"(len 11)`；`0x1e742d250 → "CMClassImplementationName"(len 25)`；`0x1e742d1d0 → "CMClassImplementationID"(len 23)`；`0x1e742bdb0 → "VTHostEncoderID"(len 15)`；`0x1e742d6b0 → "paravirtualized:%@"(len 18)`。

---

## 2. 传输层契约（IOService / IOUserClient）

### 2.1 发现与打开

```
IOServiceMatching("AppleVideoToolboxParavirtualizationDriver")
IOServiceGetMatchingService(kIOMainPortDefault, matching)         // 按类名匹配，任意父节点
IOServiceOpen(service, mach_task_self(), /*type*/ 0, &conn)
port = IODataQueueAllocateNotificationPort()
queue = dispatch_queue_create("com.apple.videotoolbox.paravirtualization.host-to-guest", NULL)
src   = dispatch_source_create(DISPATCH_SOURCE_TYPE_MACH_RECV, port, 0, queue)
dispatch_source_set_event_handler(src, ^{ drain via IODataQueueDequeue })
dispatch_resume(src)
IOConnectSetNotificationPort(conn, /*type*/ 0, port, 0)
buffers(0x4000)                                                   // selector 0
```

**[F]** E1：`0x219bff83c` 起 `IOServiceMatching`；`0x219bff858` `IOServiceGetMatchingService`；`0x219bff87c` `IOServiceOpen(type=0)`；`0x219bff894` `IODataQueueAllocateNotificationPort`（无参、返回 mach port）；`0x219bff90c` `IOConnectSetNotificationPort(conn,0,port,0)`；`0x219bff914/918` `buffers(0x4000)`。

**实现要求**
- 内核侧 `start()` 必须 `setProperty("IOUserClientClass","AppleVideoToolboxParavirtualizationUserClient")` 并 `registerService(kIOServiceSynchronous)`（**[F]** 类名见 E19；**[F]** sheng `VtParavirt.cpp:115-117` 已在 iPadOS 27 验证）。
- 挂载父节点：`IOService::getResourceService()`（**[F]** sheng `:331-341`）。框架用名字匹配，不挑父节点 ⇒ **[I]** 任一同期可用的 `IOService` 均可。
- 客户端 `initWithTask` 必须拒绝 `type != 0`（**[F]** sheng `:151`）。
- 若同名服务已存在（例如 Apple 自身的），`IOServiceOpen` 会打开那一个；我们的 `start()` 必须先于任何 `videocodecd` 进程的首次 `encs`。

### 2.2 selector 表（**[F]** E1/E2/E3/E4，与 ver=6 完全一致）

| sel | scalarInputCount | structureInputSize | scalarOutputCount | structureOutputSize | 语义 | 备注 |
|---|---|---|---|---|---|---|
| 0 | **1** (`size`) | — | **必须 ≥3**，成功时回写 3 | — | 返回 `{capacity, sendAddr, queueAddr}` | 首次调用 `size=0x4000`；`size<0x4000` 取 0x4000；否则 `(size+page-1)&~(page-1)`；上限 64 MiB |
| 1 | — | **16** (guest UUID) | — | — | 注册 UUID | 只校验长度，无回复体 |
| 2 | — | **16** | — | — | 注销 UUID | 同上 |
| 3 | **恒为 6** | — | **≥1** | — | `[length, surf0, surf1, surf2, surf3, surf4]`；未用项 = 0 | 成功回 `status=0`；`length<48` 或 `>capacity` ⇒ `kIOReturnBadArgument`；`surfaceCount>5` guest 侧就拒绝（`-12902`） |
| 4 | 0 | — | 0 | — | 队列已排空（keepalive） | 直接成功 |
| 其它 | — | — | — | — | `kIOReturnUnsupported` | |

**注意**：selector 3 的 6 个 scalar 是**固定数量**（`0x219bffd30 mov w3,#0x6`），即使 0 个 surface 也是 6 个（后 5 个为 0）。内核侧必须接受 `scalarInputCount == 6`；`sheng` 写成 `1..1+MaxSurfaces` 的宽容判断，可直接照抄（`VtParavirt.cpp:280`）。

**selector 0 的映射顺序 [F]**：`out[0]=capacity; out[1]=sendMap->getAddress(); out[2]=queueMap->getAddress()`（sheng `:214-216`）。框架把 `out[1]` 当“写消息的缓冲基址”、`out[2]` 当 `IODataQueue` 基址。
**增长语义 [F]**：框架在 `length > capacity` 时用 `page_size` 向上取整再次调用 selector 0；“旧缓冲在框架取走应答后就不再使用”（sheng `:185-186`）。因此内核侧**可以**销毁旧映射并新建，但必须保证同一 `queue` 映射地址不变。

### 2.3 通知与队列

- `registerNotificationPort(port, type=0, refCon)`：**必须先创建 queue**（sheng 在 `type==0` 分支里惰性调用 `buffers(FirstSendBytes)` 再 `setNotificationPort`，`:299-309`）。框架在 selector 0 **之前**就调用了它。
- 队列容量：`sheng` 用 256 KiB（`VtParavirt.cpp:55`）。**[F]** 框架单次 `IODataQueueDequeue` 最多取 16 KiB（E16 的 drain block 先分配 0x4000）。⇒ **单条发往 guest 的消息 ≤ 16 KiB**，超过必须分片（§6.3）。
- 出队后框架回调 selector 4（`0x219bffaa8` 一带：`IOConnectCallScalarMethod(conn,4,...)`，至少 4 个 scalar 入参全 0）——**可以忽略参数**，但必须成功返回，否则 drain 循环会中断。

### 2.4 错误码约定

| 场景 | 返回 |
|---|---|
| selector 非法/参数不合法 | `kIOReturnBadArgument` |
| 缓冲申请失败 | `kIOReturnNoMemory` |
| 消息长度 <48 / >capacity | `kIOReturnBadArgument`（并计入 refused） |
| 默认分支 | `kIOReturnUnsupported` |
| 协议层错误（guest 看到） | `-12902`（参数）、`-12903`/`-12906`/`-12908`（能力）、`-12911`（设备）、`-12904`（资源）——**[F]** E8/E9/E15 立即数 |

### 2.5 客户端拆除

`clientClose()` → 关闭 host 会话 → `terminate()`；`free()` 释放 `sendMap/send/queueMap/queue/lock/sendLock`（**[F]** sheng `:165-183`）。框架侧 `IOObjectRelease` 后不再访问映射。

---

## 3. 线格式

### 3.1 消息头（48 字节，全大端，**[F]** E17 + `VtWire.h:63-70`）

| off | size | 值 |
|---|---|---|
| 0x00 | 4 | 常值 **48** |
| 0x04 | 4 | `'vtpv'`（`0x76747076`）**[F]** `0x197bda848` |
| 0x08 | 4 | 消息类型（FourCC） |
| 0x0C | 4 | flags |
| 0x10 | 16 | guest UUID（= 会话 ID） |
| 0x20 | 8 | request ID |
| 0x28 | 8 | reserved = 0 |

### 3.2 参数原子（`para`，全大端）

```
uint32 size;      // = 16 + valueLen
uint32 'para';
uint32 key;       // ',xxx'
uint32 type;      // '=s32' '=u32' '=s64' '=uui' '=uu+' '=dat' '=pls' '=fds' '=sbf'
uint8  value[valueLen];
```

### 3.3 flags **[F]**（`VtWire.h:27`，与 E7/E9/E13/E15 的立即数一致）

| 值 | 含义 |
|---|---|
| 1 | guest 的请求（guest→host） |
| 2 | host 的请求（host→guest，**guest 会回一条 reply**，判据 `flags bit1`） |
| 4 | host 的应答 |
| 8 | guest 的应答（`CreateReplyAndByteStream(msg, 8, …)`，**[F]** E7/E15 `mov w1,#8`） |
| 0 | 单向（不回） |
| 0x10 | **分片未完**（仅 `Eemt` 用；与 2 互斥，末片用 2） |

### 3.4 CFPropertyList

`bplist00`（`kCFPropertyListBinaryFormat_v1_0`）。参考实现 `VtWire.h:134-225` 有完整 writer（整数一律 `0x13`+8B、字符串 `0x5n`/`0x5F 0x10 n`、数组 `0xAn`、字典 `0xDn`、偏移表 2 B、trailer 32 B）。**[F]** 21H461 guest 侧用 `_VTParavirtualizationMessageCopyCFPropertyList` 解析，键 `,enc`/`,dec`/`,sup`/`,val`/`,key`/`,ext`/`,pba` 均为 CFPropertyList（不是 `=pls` 之外的私货）。

---

## 4. 编码器完整生命周期（ver=3 实测消息表）

> 方向：**G→H** = guest 请求（我们收）；**H→G** = host 请求（我们发）；`reply` 指 guest 的应答。

| 阶段 | 方向/type | 参数（顺序 = 线上顺序） | 应答 | 证据 |
|---|---|---|---|---|
| 能力枚举 | G→H `encs` | `,ver` u32 = **3** | H→G `,enc` plist(数组) + `,ver` u32(**3**) | E5、`0x197ac7884` |
| 解码器枚举 | G→H `decs` | `,ver` u32 = **3** | H→G `,dec` plist(数组) + `,ver` u32(**3**) | E6、`0x197abe8e8` |
| 建会话 | G→H `+enc` | `,cod` s32(编解码器 FourCC) + `,ver` u32=**3** + *(可选)* `,cid` plist(规格里的 `VTHostEncoderID`) | H→G `,err` s32 + `,ver` u32=**3** | E7 |
| 会话属性 | G→H `eset` | `,key` plist(属性名) + `,val` plist(值) | H→G `,err` s32 | E11 |
| 启动 | G→H `esta` | `,vdi` = CMVideoDimensions（2×s32 大端 = w,h） | H→G `,err` s32 | E8 |
| 首帧前准备 | G→H `epfr` | **无参数**（48 B 头，空负载） | H→G `,err` s32，flags=`2`：有效会话 `0`，失效/未知会话 `-12903` | E21、`0x197ae5a78` |
| 输入池 | H→G `Epba` | `,pba` plist(CVPixelBuffer 属性) | G→H(flag2 触发) 空/err 应答，忽略 | E15 |
| 提交帧 | G→H `efrm` | `,frm` s64 + `,pts` CMTime(24B) + `,dur` CMTime(24B) + *(可选)* `,fpr` plist + *(可选)* `,uui` CFUUID(16B)；**selector 3 带 1 个 IOSurfaceID** | H→G `,err` s32 + `,inf` u32(必须=1，异步) | E9 |
| 参数集下发 | H→G `Efds` | `,cod` s32 + `,wdt` s32 + `,hgt` s32 + `,ext` plist(格式扩展：`{"avcC"|"hvcC": <dat>}`) | G→H `,err` s32 + **`=fds`**（序列化 CMFormatDescription），flags 8，异步 | E15、`0x197ae487c` |
| 输出帧 | H→G `Eemt` | `,frm` s64 + `,err` s32 + `,efl` u32 + **`,ui+`（`=ui+`，首片必发）** + `,uui` + `,sbf`（样本缓冲原子流，可分片；丢帧不发 `,ui+`） | G→H `,err` s32（`VTEncoderSessionEmitEncodedFrame` 的返回） | E15 |
| 排空 | G→H `ecfr` | `,pts` CMTime(24B，排空到该时间) | H→G `,err` s32 + *(每条挂起帧一条 Eemt)* | E10 |
| 失效 | G→H `einv` | 无 | H→G `,err` s32 | E14 |
| 注销 | G→H `-enc` | 无（flags 0/1，**不等应答**） | — | E14、`0x197ae512c mov w1,#0` |
| 支持属性 | G→H `esup` | 无 | H→G `,err` + `,sup` plist（实测 **10 个键**，§5.5） | E13 |
| 查询属性 | G→H `ecop` | `,key` plist | H→G `,err` + `,val` plist | E12 |
| 主机消失 | H→G `Bye!` | 无 | — | `0x197ac7ff4` 比较立即数 `0x42796521` |

**顺序契约（[F] 由代码路径确定，[I] 由 sheng 实测顺序补充）**
1. `+enc` 成功后 session 存在（UUID 由 VT 分配，`session+0x40`）。
2. `eset*` 可在 `esta` 前/后；`VTCompressionSession` 的属性在 `PrepareToEncodeFrames` 前设完。
3. `esta` 成功 ⇒ 设备会话已开、`OutputBuffers` 已排队、**随后立刻发 `Epba`**（sheng `startEncoder` 末尾 `:2087`）。
4. **首个 `efrm` 之前必须先应答 `epfr ,err=0`**（G→H 空负载、flags=1）：HEVC 在 `configureCompressionSession` 里提前触发，H.264 在首帧懒触发（§4.1）。
5. 第一帧 `efrm` 前若参数集未知，host 必须先发 `Efds` 并等 `=fds`（sheng `describeToGuest`）；21H461 在此之后才允许 `Eemt`。
6. `ecfr` 只回一次 `,err`，但排空期间可以为每条挂起帧发 `Eemt`。
7. `einv` 之后设备停流；`-enc` 释放 session（并 `VTParavirtualizationGuestRemoveHandlerForUUID`）。

**[F] `einv` 无参数**（`0x197ae5078 mov w0,'vn'; movk 'ie'` ⇒ `"einv"`，随后直接 `CreateMessageAndByteStream` + 同步发送 + 读 `,err`）。

### 4.1 `epfr`：首帧前的准备握手（`v158` → `v159` 的唯一回归点）

| 项 | 值 |
|---|---|
| 触发点 | **[F]** `_ParavirtualizedVideoEncoder_PrepareToEncodeFrames` @ `0x197ae5a78`（E21） |
| 方向 / flags | G→H，`kFlagRequest(1)`，带 16 B 会话 `uuid`，**空负载**（48 B 头 + 无任何 `para`） |
| 应答 | H→G，同 type `epfr`，`kFlagReply(2)`，**强制** `,err`（`SInt32`）：有效会话 `0`，失效/未知会话 `-12903`（`kVTInvalidSessionErr`） |
| 时机 | 首个 `efrm` 之前；H.264 是**首帧懒触发**，HEVC 在 `configureCompressionSession` 里提前触发（两条路径都必须回 0） |

**[F] 两条客户端路径的差异（“HEVC 正常、H.264 丢首帧”的全部原因）**

- HEVC：`WK_RTCVideoEncoderH265::configureCompressionSession` @ `0x1e1177050` 在初始化时**显式**调用准备接口，**忽略返回值**；且 `_vtCompressionSessionPrepareToEncodeFramesInternal` @ `0x1978b4b50` **即使失败也会置 `[session+0x60]=1`** ⇒ 之后所有 `efrm` 照常进编码器 ⇒ 漏接 `epfr` 时 HEVC 依然 `10/10`（这就是这个问题一直没被发现的掩护）。
- H.264：`WK_RTCVideoEncoderH264::configureCompressionSession` @ `0x1e11751cc` **不调**它，准备发生在首帧 `i=0` 的懒触发里。此时 `epfr` 若回非 0（`v158` 把它当未知 fourcc，走 `default:` 回 `-12908`），这一帧直接跳过 `efrm`，错误经 `0x1978b5814` 回调成 `status=-12908` ⇒ WebCodecs 丢 `ts=0` 并报 `EncodingError: Encoding task failed`；`[session+0x60]` 已被失败路径置 1，所以**后续帧全部正常**（症状因此极具误导性）。

**[F] 实现要点（本仓 `services/VtParavirtCore.cpp::HandleEpfr`）**

- 必须在消息路由里**显式**接 `'epfr'`（`kCCEpfr`），不能靠 `default:`；`default:` 只兜 `TEcc/TEem/TEsc/TEdc/TE/Efdr` 这类非主路径，且**同样必须回一条 `,err`**（否则 guest 的同步等待会挂住）。
- `HandleEpfr` 不碰编码器、不动帧计数：真机日志里只有一条 `epfr st=0`（失效会话是 `epfr st=-12903`）。
- 保留 `default:` 的限频 `unknown %c%c%c%c` 日志（≤16 条）：任何漏接的 fourcc 都能在验收日志里被抓到，这是 `v158` 教训的直接产物。

---

## 5. 能力协商：`encs` → `,enc`

### 5.1 请求

`{type:'encs', flags:1, uuid, request}` + `para(',ver','=u32', 3)`。

### 5.2 应答 **[F] E5 逐键**

`{type:'encs', flags:4, uuid, request}` + `para(',enc','=pls', <CFArray of CFDictionary>)` + `para(',ver','=u32', 3)`。

每个字典（顺序即 guest 读取顺序）：

| 键 | 类型 | 21H461 取值 | 说明 |
|---|---|---|---|
| `VTCodecType` | CFNumber(int32) | `'avc1'` / `'hvc1'` | **编码器这里是数字**（解码器 `,dec` 里是字符串数组，勿混） |
| `VTRating` | CFNumber | 400 | 高于内置硬件（sheng 同值） |
| `VTCodecName` | CFString | `"H.264"` / `"HEVC"` | VT 显示名 |
| `CMClassImplementationName` | CFString | `"UniXNU Video Encoder - AVC (iris)"` 等 | 描述 |
| `CMClassImplementationID` | CFString | `com.unixnu.videoencoder.iris.avc` / `.hevc` | 注册名 = `"paravirtualized:<ID>"`（格式串 `0x197c02dae`）**[F]** |

**[F]** guest 拿到这 5 个值后调用 `_vtRegisterVideoEncoderWithSpecificationArgumentWithInfoKeysAndValues(type, rating, name, …, id, key="VTHostEncoderID", value=<CMClassImplementationID>)`（`0x197ac7a44`-`0x197ac7a60`）。即 `VTHostEncoderID` 的值就是我们的 ID 字符串；应用若在 `VTSpecification` 里指定它，`+enc` 会带 `,cid`。

### 5.3 `,ver` 的处理

- `encs`/`decs` 的回复 `,ver` 只校验“存在”，不比较（`0x197ac78ec` 之后 `cbnz w20`）。
- `+enc` 的回复 `,ver` 被写入 `session+0x50`，再作为 `CopyCMSampleBuffer` 的一个入参（`0x197ae41d8 ldr w2,[x23,#0x50]`）⇒ **必须 3**。

### 5.4 防回归：如何只暴露编码器

**[F]** `decs` 与 `encs` 是同一个服务上的两条独立同步消息，由 `_vtLoadParavirtualizedVideoDecoders`（`0x197abe860`）与 `…Encoders`（`0x197ac7800`）各自 `dispatch_once` 触发。因此：

- **必须实现 `decs`**，回 `{",dec": <空 CFArray>, ",ver": 3}`。空数组 ⇒ `CFArrayGetCount==0` ⇒ 一个 paravirt 解码器都不注册 ⇒ `AppleD5500` + `H264H8.videodecoder`/`AppleHEVCDecoder` 路径不受影响。
- **不要**回 `,err≠0` 就完事：`0x197abe8fc` 之后先 `CopyCFPropertyList(",dec")`，失败会走错误分支并可能让 VT 认为 paravirt 整体不可用（连带编码）；空数组是 sheng 在“无解码设备”时的既有行为（`VtHost.cpp:2241` 的 count 0 分支）⇒ 最安全。
- 同理只回 `encs` 里真实存在的编码器；HEVC 是否列出由 boot-arg 控制（建议 `dagu-video-enc-hevc=0` 可关）。

### 5.5 `esup`：10 个键（`v158` 实测，缺一个就被客户端本地拦回 `-12900`）

**[F]** 21H461 `VideoToolbox` 的 `_vtCompressionSessionIsPropertyHandledByVideoEncoder` 只做 `CFDictionaryContainsKey(esup_dict, key)`：**没在 `esup` 里列出的键，客户端根本不会把 `eset` 发到 host**。所以必须一次列全 10 个：

| 键 | `PropertyType` | `ReadWriteStatus` |
|---|---|---|
| `UsingHardwareAcceleratedVideoEncoder` | Boolean | ReadOnly |
| `RealTime` | Boolean | ReadWrite |
| `ProfileLevel` | String | ReadWrite |
| `AllowFrameReordering` | Boolean | ReadWrite |
| `BaseLayerFrameRateFraction` | Number | ReadWrite |
| `AverageBitRate` | Number | ReadWrite |
| `ExpectedFrameRate` | Number | ReadWrite |
| `MaxKeyFrameInterval` | Number | ReadWrite |
| `MaxKeyFrameIntervalDuration` | Number | ReadWrite |
| `MaxFrameDelayCount` | Number | ReadWrite |

- 应答形态：`{type:'esup', flags:8}` + `,err` + `,sup` plist（`{ key: {PropertyType, ReadWriteStatus} }`）。
- 子字典按「类型×状态」复用 4 份（Boolean/RO、Boolean/RW、Number/RW、String/RW）：7 个字符串 + 4 子字典 + 10 键 + 1 顶层 = **22 个 bplist 节点**，离 `BplistWriter::kMaxNodes = 64` 还有余量，但别再往这个字典里塞东西。
- 缺键的典型症状不是“报错”，而是**属性静默不生效**（例如 `AverageBitRate`/`MaxKeyFrameInterval` 永远不下发），排查时先打 `esup` 的键表。

---

## 6. 输出码流契约（本 Wave 最关键结论）

### 6.1 结论

| 问题 | 结论 | 依据 |
|---|---|---|
| 回传格式 | **AVCC/HVCC：每 NAL 前置 4 字节大端长度** | **[F]** `Eemt`→`,sbf`→`sdat` 原样进 `CMSampleBuffer`；`fdsc` 里是 `avcC`/`hvcC`（lengthSizeMinusOne=3） |
| SPS/PPS/VPS | **不内联**，走 `Efds` 的 `,ext` 字典（`{"avcC": <dat>}` / `{"hvcC": <dat>}`） | **[F]** E15 `Efds` 分支：`,cod ,wdt ,hgt ,ext` → `_VTEncoderSessionCreateVideoFormatDescription` |
| 起始码 | **不得出现** `00 00 00 01` | 同上；Annex-B 会污染 AVCC 长度域 |
| 参数集何时发 | 参数集“新/变化”时，在相关帧之前发 `Efds` 并等 `=fds` | **[F]** `0x197ae4130` 的 `session+0x30` 挂起缓冲与 `describedToGuest` 语义（**[F]** sheng 同名变量 `VtHost.cpp:2494-2503`） |
| PTS/DTS/Duration | `opts`=PTS(24B)、`stia`=72B（duration, presentation, decode；无重排时 decode 填 invalid/0） | **[F]** 样本缓冲原子（E18） |
| 同步帧标志 | `fdsc` 的 `sary`→`aray`→`dict` 附件：关键帧**不含 `NotSync`**；非关键帧 `NotSync=true`；两者都有 `DependsOnOthers` | **[F]** `VtHost.cpp:1730-1750`；**[I]** 21H461 用同一 `CMSampleBuffer` 反序列化器 |
| `,efl` | 恒 `1`（`kVTEncodeInfo_Asynchronous`）；丢帧 `3` | **[F]** E15 读 `,efl` 传给 `VTEncoderSessionEmitEncodedFrame` |

### 6.2 为什么不是 Annex-B（推理链，标 **[I]** 但很强）

1. `fdsc` 携带的是 `avcC`（E15 用 `,ext` 建 `CMFormatDescription`），CoreMedia 对 `avcC` 描述要求样本数据是长度前缀格式。
2. `sdat` 直接成为 `CMBlockBuffer` 的数据，VT 不做 NAL 重打包（21H461 handler 只调用 `VTEncoderSessionEmitEncodedFrame`）。
3. 应用（`AVAssetWriter`/`VTDecompressionSession`/`ReplayKit`）拿到的是未改写的字节。
4. 对照实现：sheng 在 `handleCoded`（`VtHost.cpp:1863-1910`）明确把设备 Annex-B **转成 4 字节长度前缀的 AVCC**，并把 SPS/PPS/VPS 抽走送 `Efds`。
⇒ **v155 的 IRIS2 Annex-B 输出必须转换**（同时去掉 AUD/起始码，见 §6.4）。

### 6.3 `Eemt` 与分片

- 单条消息 ≤ **16 KiB**（§2.3）。sheng 的算法：首片 `room = 16384-48-24-20-20-32-16`，后续 `room = 16384-48-16`（`VtHost.cpp:1755-1760`）。**21H461 实测（`v158` 起）首片还要多一个 `,ui+`（16 B para 头 + 16 B UUID = 32 B 整）** ⇒ 首片 `room = 16384-48-24-20-20-32-32-16 = 16192`，后续仍 `16320`（本仓 `kEmtFirstPayload`/`kEmtNextPayload`）。漏扣这 32 B 会让 `BuildEmtMessage` 因总长超 `kMaxSingleMsgBytes` 返回 0，表现为分片器恒失败、调用方死循环。
- flags：非末片 `0x10`，末片 `2`（`VtHost.cpp:1766`）。**[F]** 21H461 `0x197ae4138 tbnz w8,#4` ⇒ 该位表示“还有下一片”，会追加到 `session+0x30` 挂起缓冲；末片才 `CreateReplyAndByteStream` 并解析。
- 首片必须带 `,frm ,err ,efl`（缺一即硬错：`0x197ae4194/41b8/41d0` 三处 `cbnz` 直接跳错误）。
- `,sbf` 是 `para(',sbf','=sbf', <原子流>)`；原子流可在 `para` 值中间被切开，guest 负责拼接后再按 `FigAtom` 解析。

### 6.4 `,sbf` 原子树（**[F]** E18 命中 `sbuf/nsmp/opts/sary/aray/sdat/ssiz/stia/fdsc/dict`；**[F]** sheng 生成器 `VtHost.cpp:1689-1760` 为同构实现）

```
sbuf{
  opts  = <CMTime pts, 24B LE>                     // CMSampleBufferGetPresentationTimeStamp
  stia  = <72B: duration(24) + pts(24) + dts(24)>  // CMSampleTimingInfo 三段；无重排 dts = invalid
  sdat  = <AVCC 码流>                               // 长度前缀 NAL 串
  nsmp  = u32 = 1
  ssiz  = u32 = <sdat 长度>
  fdsc{ mdia='vide'; vdim=(w,h) u32 LE; codc='avc1'|'hvc1' LE;
        extn{ dict{ keyv{ strk='SampleDescriptionExtensionAtoms'; dict{ keyv{ strk='avcC'|'hvcC'; datv=<配置记录> } } } } } }
  sary{ aray{ dict{ keyv{strk='NotSync'; bulv=false}   // 仅非关键帧
                    keyv{strk='DependsOnOthers'; bulv=<bool>} } } }
}
```
- 注意 `fdsc`/`dict` 内部是**小端**（CoreMedia 的 FourCC 内存表示），外层原子头是大端。
- `datv`/`bulv`/`strk` 的值是“单对象 bplist（`bplist00`）”，不是裸数据（sheng `tinyPlist()`，`VtHost.cpp:1575-1597`）。

### 6.5 `Efds` 的 `,ext`

`CFDictionary{ "SampleDescriptionExtensionAtoms" : CFDictionary{ "avcC"|"hvcC" : CFData(配置记录) } }`（**[F]** sheng `describeToGuest` `VtHost.cpp:1660-1690` 与 21H461 的 `,ext`→`CreateVideoFormatDescription` 完全对上）。
`Efds` 的应答是 `=fds`（`CFData`? 实为序列化的 `CMFormatDescription`，`_VTParavirtualizationMessageAppendCMFormatDescription`）——**host 可以忽略内容**，但必须把它当“已送达”继续；若 2 s 内没回，按失败处理（sheng 2000 ms 超时）。

---

## 7. 输入帧载体（未压缩）

### 7.1 `Epba` 属性（**[F]** sheng `encoderPixelBufferAttributes` `VtHost.cpp:2002-2019`；**[F]** 21H461 handler `0x197ae4484`→`CopyCFDictionary(",pba")`→`CVPixelBufferPoolCreate`→`_VTEncoderSessionSetPixelBufferAttributes`）

```
CFDictionary{
  "Width"  : w, "Height" : h,
  "PixelFormatType" : CFArray{ '420v', '420f' },  // 875704438 / 875704422（v158 实测：两个都要声明）
  "BytesPerRowAlignment" : 64,
  "PlaneAlignment" : 64,
  "IOSurfaceProperties" : {}
}
```
**`420v` = NV12 biplanar**（plane0 = Y，plane1 = CbCr 交织）。guest 用这个池分配 `CVPixelBuffer`，VT 把应用的像素缓冲绑到池上，`efrm` 传其 `IOSurfaceID`。

**[F] 只声明 `420v` 不够（`v158` 实测修正）**：21H461 `RTCVideoEncoderH264::resetCompressionSessionIfNeededWithFrame:` 会拿帧的实际 pixelFormat 与这里 `PixelFormatType` 数组比对，Safari Canvas 的 `VideoFrame` 是 `420f`（875704422，video-range NV12），不命中就**拆毁重建整个压缩会话**。两种格式在 surface 绑定里都按 plane0/plane1 几何处理，所以两个都列。

### 7.2 取帧几何

- 尺寸：`esta ,vdi`（2×s32 大端）。
- 步长/平面偏移：**从 IOSurface 自身读**（不要假设 = `Width`）。`AppleD5500.cpp` 已有的 `MakeKernelSurfaceOps()` / `DaguVideoSurface` 路径可复用（`AppleD5500.cpp:61-62`、`:1250` 起 SMMU 映射）。
- 每次 `efrm` 的 surface 数是 **1**（`mov w2,#1`，`0x197ae570c`）；随后 selector 3 的 `surfaces[0]`。
- 需要在 **guest 进程的上下文**里 lookup（`IOSurfaceRootUserClient` + 该 task 的 mapping），与解码输出方向相反但机制相同。

### 7.3 到 IRIS2 的拷贝

IRIS2 编码输入需要 NV12、步长 512（v155 结论）。IOSurface 的 `BytesPerRow` 通常 64 对齐（我们自己在 `Epba` 里指定），因此**大概率需要逐行 repack 到 512 步长**；只有 `bytesPerRow==512` 且 plane1 偏移连续时才能直接 SMMU 映射零拷贝（建议：运行时判断，两条路径都实现，日志区分）。**[I]** 因为 `BytesPerRowAlignment` 只是"最小对齐"，CoreVideo 可能给 64/128 的倍数。

---

## 8. `,ver=3`（21H461）vs `,ver=6`（sheng/iPadOS 27）全量 diff

| # | 项 | 21H461 `,ver=3` | sheng `,ver=6` | 影响 |
|---|---|---|---|---|
| D1 | `encs`/`decs`/`+enc` 请求的 `,ver` | **3** | 6 | 必须回 3（见 D2）；不要照抄 sheng 的 6 |
| D2 | `+enc` 回复 `,ver` | 存入 `session+0x50`，喂给样本缓冲解析 | 同位置（=6） | **回 3**；回 6 有解析分歧风险 |
| D3 | `,hin` / `VTHostBuildVersion` | **不存在**（21H461 无该字符串） | 有（`,hin` plist） | ver=3 host **可以省略**；omit 更省事 |
| D4 | `encs` 条目 | 5 键（§5.2） | 同 5 键 | 相同 |
| D5 | `decs` 条目 `VTCodecType` | **[U]** 未展开（我们回空数组，不涉及） | CFArray of CFString | 无影响 |
| D6 | `decs`/`encs` 的 `,err` | **不读**（只读 `,dec`/`,enc` + `,ver`） | 不读 | 可省略 |
| D7 | `esta` | `,vdi` only | `,vdi` only | 相同 |
| D8 | `efrm` | `,frm ,pts ,dur [,fpr] [,uui]` + **1** surface | `,frm ,pts ,dur ,uui` + surfaces | `,fpr` 是 ver=3 独有的“帧属性字典”，可省略 |
| D9 | `efrm` 回复 | **`,err` + `,inf` 都必须有** | `,inf` 同 | `,inf` 必须 =1 |
| D10 | 输出消息 | **`Eemt`**（`,frm ,err ,efl ,uui ,sbf`，可 0x10 分片） | **`Eemt`** 同 | 相同（sheng 即按 21H461 家族录制） |
| D11 | 参数集 | **`Efds`**（`,cod ,wdt ,hgt ,ext`）→ 回 `=fds` | **`Efds`** 同 | 相同 |
| D12 | 属性读写 | `eset/ecop/esup` 全用 **CFPropertyList**（名字也是 plist） | 同 | 相同 |
| D13 | 属性白名单 `esup` | **10 个键**（§5.5，`v158` 实测）：`UsingHardwareAcceleratedVideoEncoder`（Bool/RO）+ `RealTime`/`AllowFrameReordering`（Bool/RW）+ `ProfileLevel`（String/RW）+ 6 个 Number/RW | sheng 只列 `UsingHardwareAcceleratedVideoEncoder` 一个 | 少列 = 客户端本地拦回 `-12900`，`eset` 根本不会到 host |
| D14 | 额外消息 | **`TEcc` / `TEem` / `TEsc` / `TEdc` / `TE` / `Efdr`**（tile/多图/安全编码路径） | sheng 不实现（`TEem` 走 `EmitEncodedTile`） | **我们全部回 `kIOReturnUnsupported`/不实现即可**：主路径 `Eemt` 不受影响；但 handler 必须不崩 |
| D15 | 分片 | 支持 `flags&0x10` | 支持 | 相同 |
| D16 | `,ui+`（UUID 数组） | **`Eemt` 首片必发**：`,frm ,err ,efl` 之后先 `,ui+`（`=ui+`，16 B×n 裸 UUID 首尾相接）再 `,uui`；丢帧（无 pixel buffer）时不发 `,ui+`、`,uui` 写全 0 | sheng 不发 | 两者语义相同（数组通用形态 / 单值快路径）；首片容量要同步扣 32 B（§6.3） |
| D17 | selector / 队列 / 缓冲 | 完全一致（E1-E4） | 一致 | 可直接复用 `VtParavirt.cpp` 传输层 |
| D18 | 服务挂载点 | **[U]**（无 21H461 内核侧反编译） | `IOResources` | 用 `IOResources`；名字匹配不挑父节点 |
| D19 | `epfr`（首帧前准备） | **主路径必须实现**：G→H 空负载、flags=1 带会话 UUID；H→G 回 `,err=0`（失效会话 `-12903`） | sheng 把 `eset`/`emul`/`epfr` 一起回 0（`VtHost.cpp:2863`） | 漏接 = H.264 丢首帧（`v158`→`v159` 的唯一回归点），HEVC 无感（§4.1） |

---

## 9. 并发、OPP 与锁序

### 9.1 现状（本仓事实）

- **一把全局硬件锁** `g_hw_lock`：跨所有 session 串行化 Iris2 硬件操作；锁序恒为 `lock_ → g_hw_lock`，无环（`AppleD5500.cpp:47-52`）。
- 会话池 `sessions[kDevMaxSessions]`，`kDevMaxSessions = 6`（`Iris2Device.h:310`）。编码/解码**共享**这 6 槽；`FindFreeSessionSlot()` 返回 6 表示满（`Iris2Device.h:742`）。
- OPP：`AutoOppOnSessionOpen(w,h,fps)` / `AutoOppOnDecodeFrame(w,h,fps,bytes)` / `AutoOppOnSessionClose(remaining)`（`DaguVideoEntry.h:119-121`，`DaguVideoEntry.cpp:476-505`）。v155 已证实：**编码不投 OPP 会被锁在 240 MHz ≈ 11.7 fps**。

### 9.2 M5.1 设计要求

1. **编码会话必须走 `AutoOppOnSessionOpen(w,h,fps)`**（在 `esta` 成功、拿到 `,vdi` 后立刻调用）；`CloseSessionOn` 后 `AutoOppOnSessionClose(ActiveSessionCount())`。
2. 需要**编码专用每帧钩子**（现有 `AutoOppOnDecodeFrame` 的语义是“按码流字节数估算”，编码侧应按 `w*h`+帧率）：建议新增 `AutoOppOnEncodeFrame(w,h,fps,frame_bytes)`，内部仍用 `CalcKonaDecoderOppLevel()` 但 `frame_bytes=0`（与 `AutoOppOnSessionOpen` 一致），或新增 `CalcKonaEncoderOppLevel()`。**在 `g_hw_lock` 持有的同一临界区内调用**，与解码侧一致（`AppleD5500.cpp:1145`、`:1210`）。
3. 并发上限：**编码 ≤2 路**（4K 时 1 路）建议硬限；6 槽池里解码优先级更高。`ExternalMethod` 的 selector 3 在 `lock_` 下：先入队（memcpy 到内核缓冲/复制 IOSurface 引用），**真正的 V4L2 提交与等待放到工作线程**（sheng 的 worker 模式），不要在 `externalMethod` 里等 FBD——VT 的发送线程会持框架锁（`VtHost.cpp` 头部注释明确警告过）。
4. 锁序：`user client lock_ → g_hw_lock`（禁止反向）；消息队列的 `sendLock` 与二者独立。
5. 编码与解码可同时开（各占槽）；但 `AppleD5500` 的 `g_hw_lock` 会让 4K 编码阻塞解码 ≤ 一帧，需在日志里可度量。

---

## 10. 发布时机、boot-arg 与构建门禁

### 10.1 发布

- 位置：`dagu_video_module_init()` 内，`BringUp()` 成功后（`DaguVideoEntry.cpp:608-613` 已有 `if (&dagu_video_service_publish) dagu_video_service_publish();` 的同一处），新增 `dagu_video_enc_service_publish()`（weak_import，同样的写法）。
- **必须早于 `videocodecd` 启动**：guest 侧 `dispatch_once`，每个进程只问一次（`_vtLoadParavirtualizedVideoEncoders` 入口 `0x197ac7820-0x197ac782c` 的 once 检查）。`bsd_init` 阶段发布即可满足。
- 同步注册：`registerService(kIOServiceSynchronous)`，让 `video.encpublish` 等控制台命令写入后立刻可见（sheng `:116-117`）。

### 10.2 boot-arg

| 参数 | 默认 | 语义 |
|---|---|---|
| `dagu-video` | 0 | 现有总开关（不 BringUp 就不发布） |
| **`dagu-video-enc`** | **1**（当 `dagu-video≠0`） | 0 = 不发布 `AppleVideoToolboxParavirtualizationDriver`（VT 回落软件/`videocodecd` 内置） |
| `dagu-video-enc-hevc` | 1 | 0 = `encs` 只列 `avc1` |
| `dagu-video-enc-max` | 2 | 并发编码会话上限（1..6） |

**建议默认开启**（`=1`）：它只在 `dagu-video` 已经 BringUp 的前提下生效，且“回空 `decs`”不会碰解码；出问题时可 `dagu-video-enc=0` 一键回归。

### 10.3 构建门禁

- 归档：`libDaguVideoService.a`（`scripts/dagu/dagu-media-video-service.py`，`ARCHIVE_NAME`）。
- 该脚本的硬门禁：
  - `SOURCES = [("services","AppleD5500.cpp")]` —— **单一 TU 拥有 metaclass + 三个入口点**；
  - `INITIALIZER = "__GLOBAL__sub_I_AppleD5500.cpp"`，`MOD_INIT_ENTRY = 8`（**恰好 1 个 8 字节 `__mod_init_func` 槽**）；
  - gate 3「archive 成员合计恰好一个注册批次（8 字节）」。 
  ⇒ **新增一个带 `OSDefineMetaClassAndStructors` 的 TU 会多出第二个 `__GLOBAL__sub_I_*.cpp` 和第二个 8 字节槽，gate 2/3 必然失败。**
- **两种落地方式**（推荐 B）：
  - **A（最低风险）**：把 `AppleVideoToolboxParavirtualizationDriver`/`…UserClient` 两个类放进 `AppleD5500.cpp` 同一 TU（保持 1 个初始化器、1 个槽），入口点新增 `dagu_video_enc_service_publish()`。缺点：TU 变大。
  - **B（推荐）**：新增 `services/VtParavirtService.cpp`，同时把脚本升级为**显式清单**：`SOURCES` 增至 2 项、`INITIALIZERS = ["__GLOBAL__sub_I_AppleD5500.cpp","__GLOBAL__sub_I_VtParavirtService.cpp"]`、`MOD_INIT_ENTRIES = 16`、`METACLASSES += ["AppleVideoToolboxParavirtualizationDriver","AppleVideoToolboxParavirtualizationUserClient"]`。**门禁依然是“恰好 N 个槽 + 每个初始化器都在”**，不会退化成“越多越好”。
- `dagu-media-video.py` 对 `build/dagu-video/libDaguVideo.a` 的**零条目**门禁不变（新类不进那个归档，仍进 `libDaguVideoService.a`）。
- **[F]** `AppleD5500.cpp:1717` 的 `dagu_video_service_publish()` 与 `DaguVideoEntry.cpp:52/612/1224` 的 weak_import 模式，就是新入口点的模板。

---

## 11. 真机端到端验证方案（iPadOS 21H461）

按可靠性排序：

1. **系统录屏（ReplayKit）**：控制中心 → 屏幕录制。ReplayKit 在 iPad 上走 `VTCompressionSession`（H.264，`com.apple.videotoolbox.videoencoder.ave.avc` 的 paravirt 替代）。最可靠、无需签名工具。观察到 `encs`→`+enc`→`eset*`→`esta`→`(Epba)`→**`epfr`**→`efrm*`→`Eemt*` 即成功（`epfr` 是 `v158` 唯一漏项，位置在 `Epba` 前或后都合法，必须回 `,err=0`）。
2. **相机录像**：`AVCaptureMovieFileOutput`，同样走 VT 硬编。
3. **相册裁剪/导出**：`AVAssetExportSession`（H.264/HEVC），会走 `VTCompressionSession`（可能有 `AllowFrameReordering`、B 帧）。
4. **自签命令行工具**（若有开发者证书/ TrollStore 类环境）：直接 `VTCompressionSessionCreate` + 喂 `CVPixelBuffer`，可控性最好。
5. 宿主侧同时开 `video.status` / 新增 `video.enc` 控制台命令看计数（opens/messages/bytes/first-frame）。

**通过判据**：`encs` 返回后 VT 注册了 `paravirtualized:com.unixnu.videoencoder.iris.avc`；`efrm` 的 `,vdi` = 录制分辨率；`Eemt` 的 `sdat` 首帧含 IDR；系统相册能播放录制的文件（=AVCC 正确、参数集正确）。

**失败定位锚点**：`-12902` 参数、`-12911` 设备、`-12904` 资源、`encfr`/`Efds` 超时（2 s）、**`-12908` = 未知 fourcc（先查是不是漏接了某个消息 —— `v158` 的 `epfr` 就是这样暴露的）**、`epfr ,err≠0` ⇒ 首帧必丢。

---

## 12. M5.1 Wave 拆解（可直接派发）

| Wave | 交付物（写入范围） | 内容 | 验收 |
|---|---|---|---|
| **W1 核心纯逻辑** | `package/drivers/Video/core/VtParavirtWire.{h,cpp}`、`VtParavirtCore.{h,cpp}`、`tests/test_vtparavirt_{wire,core}.cpp` | FigAtom 读写、`vtpv` 头、`para` 原子、bplist writer、消息路由表（type→handler，含 `epfr`；`default:` 也必须回 `,err`）、会话表（UUID→session）、能力表构造、AVCC 分帧 + SPS/PPS/VPS 抽取、`Eemt` 分片 | `tests/run-host-tests.sh` 全绿；**零 IOKit 依赖、零静态构造器**（不产生 `__mod_init_func` 槽）；含 `epfr` 首帧回归用例（`test_vtparavirt_core.cpp` §17） |
| **W2 薄 IOKit 壳** | `package/drivers/Video/services/VtParavirtService.cpp`（+ 脚本门禁升级） | `IOService`/`IOUserClient`、selector 0-4、`IOSharedDataQueue`、`registerNotificationPort`、缓冲增长、`IOSurfaceGetID` 反向（ID→surface） | `dagu-media-video-service.py --check-config` 通过；真机 `IOServiceOpen` 成功、selector 0 返回 3 个值 |
| **W3 编码引擎绑定** | `package/drivers/Video/services/VtParavirtEncode.cpp`（或 core 侧 `VtParavirtJob.cpp`） | `+enc/eset/esta/epfr/efrm/ecfr/einv/-enc` → `OpenEncodeSessionOn/ConfigureEncodeOn/PrepareEncodeBuffersOn/Submit*/EncodeFrameOn/Stop/Flush/CloseSessionOn`；IOSurface→NV12→512 步长 repack；AnnexB→AVCC；`Efds` 参数集 | `video.enctest` 在真机出码；码流 `ffprobe` 可解 |
| **W4 OPP/并发/发布** | `core/DaguVideoEntry.{h,cpp}`、`services/VtParavirtService.cpp`（publish 入口） | `AutoOppOnEncodeFrame`、并发上限、boot-arg、`video.enc*` 控制台、发布时机 | 4K 编码 ≥ 30 fps（OPP 生效）、6 槽不互踩 |
| **W5 真机端到端** | `_work/modules/video/m51-*.md`、验证记录 | §11 场景 + 日志取证 | ReplayKit 录制文件可播放 |

写入范围互不重叠：W1 只碰 `core/VtParavirt*`+`tests/`；W2 只碰 `services/VtParavirtService.cpp`+`scripts/`；W3 只碰 `services/VtParavirtEncode.cpp`；W4 只碰 `DaguVideoEntry.*`+`scripts/`（与 W2 的脚本改动需串行，或由 W2 一次改完）。

---

## 13. 未决项 / 风险

| # | 项 | 状态 | 处置 |
|---|---|---|---|
| U1 | 21H461 内核侧 `externalMethod` 派发表（Apple 自己的 driver） | **[U]** 未反编译（kernelcache 只有类名字符串） | 不需要：guest 传输层已经固定了 selector 编号与参数形状 |
| U2 | `TEcc`/`TEem`/`TEsc`/`TEdc`/`TE`/`Efdr` 的语义 | **[U]** | 不实现；返回 unsupported，主路径不经过 |
| U3 | `decs` 空数组时 21H461 的确切行为 | **[I]** 依 `CFArrayGetCount==0` 分支 | W2 先真机验证“只列 encs 不影响解码”，作为回归门禁 |
| U4 | `,ui+` 的精确键名（由 `,uui` 减 `0xc3e` 得到 `',ui+'`） | **[F]** 立即数算术；**`v158` 起实测首片必发** | 与 `,uui` 同时发（数组形态 + 单值快路径），见 §6.3、§8 D16 |
| U5 | `stia` 三段顺序（duration/presentation/decode） | **[F]** 依 `VtHost.cpp:1725-1740` 的录制实现 | W1 单测按此固定；真机用 `ffprobe` 校 PTS |
| U6 | IOSurface `bytesPerRow` 是否为 512 | **[U]** | W3 运行时判断；两条路径 |
| U7 | 21H461 是否在 `eset` 里下发 `AllowFrameReordering`（B 帧） | **[I]** 会（VT 常规属性） | 支持 B 帧需在 `stia` 填真实 DTS；否则忽略该属性并回 `kVTPropertyNotSupportedErr`（让 VT 回落无 B 帧） |
| U8 | `AppleVideoToolboxParavirtualizationDriver` 挂载父节点 | **[I]** `IOResources` | 若真机匹配失败，改挂 `gIOServiceRoot`/`getPlatform()` 做二分 |
| U9 | `latencyMode:'realtime'` 的 WebCodecs 编码请求被 Apple `VideoProcessing` 私有 `ftvc` 路由接走 | **[U]** `v159` 实测未通（paravirt 会话收不到请求） | 不影响默认 `quality` 路径；需要时再逆 `ftvc` |
| U10 | 连续 25 s 1080p `VideoDecoder` 无限循环回放 → Jetsam（`WebKit.GPU` 3.0 GB + `videocodecd` 1.27 GB） | **[U]** 疑似 `IOSurface`/`CVPixelBuffer` 未及时释放 | 暂不阻塞验收；复现与堆栈待补（§14.3） |

---

## 14. `v159` 真机验收记录（M5.1 `VtParavirt` 全绿，2026-12-15）

镜像 **`boot-v159-vtpv-epfr-20261215-0756.img`**，SHA-256 `37fe42d1940864f330174e42293269dccc327039e79c36144c42e8444b4998c3`，协议版本 `,ver=3`。

### 14.1 回归根因与修复（`v158` → `v159`）

- **唯一症状**：WebCodecs `VideoEncoder` 首帧（`i=0` / `ts=0`）丢帧并报 `EncodingError: Encoding task failed`，其后各帧正常；HEVC 从不出问题 —— 极具误导性。
- **根因**：漏接 `'epfr'`（`0x65706672`）。H.264 的 `WK_RTCVideoEncoderH264::configureCompressionSession`（`0x1e11751cc`）不做预热，首帧才由 `_vtCompressionSessionPrepareToEncodeFramesInternal`（`0x1978b4b50`）懒发 `'epfr'`；`v158` 的 `default:` 把它当未知消息回 `-12908` ⇒ 该帧 `efrm` 被跳过，错误经 `0x1978b5814` 回调成 `status=-12908`。
- **HEVC 为何一直好**：`WK_RTCVideoEncoderH265::configureCompressionSession`（`0x1e1177050`）在初始化时显式调用准备接口且**忽略返回值**；`_vtCompressionSessionPrepareToEncodeFramesInternal` **失败也置 `[session+0x60]=1`** ⇒ 后续 `efrm` 不再被拦。
- **修复**：`HandleEpfr` 回 `,err=0`（有效会话）/ `-12903`（失效或未知会话，`kVTInvalidSessionErr`）；`default:` 增加限频 `unknown` 日志（≤16 条）留证据。

### 14.2 验收矩阵（真机 `iPad7,1` / 21H461）

| 项 | 结果 |
|---|---|
| WebCodecs H.264 & HEVC `quality` 对照（7/7 用例） | **全 10/10，`ts=0` 零丢帧** |
| WebCodecs 长序列 H.264 1080p | **90/90**，~13.8 fps |
| WebCodecs 长序列 HEVC 1080p | **90/90**，~13.6 fps |
| `VideoDecoder` 硬解闭环（编码 → 解码回 90 帧） | **90/90** |
| MediaRecorder 720p / 1080p H.264 | 全通 |
| 内核 `VtParavirt` 计数 | `frames=504 err=0` |
| 内核 `AppleD5500`（编码期间解码并存） | `frames=2136 err=0` |
| `HFI timeouts` | `0` |

### 14.3 已知遗留观察点（不阻塞本次验收）

1. **`latencyMode: 'realtime'` 未通**：该模式下的 WebCodecs 编码请求被 Apple `VideoProcessing` 私有 `ftvc` 路由接走，我们的 paravirt 会话收不到任何消息 ⇒ `realtime` 场景仍需后续逆 `ftvc`（对应 §13 U9）。默认 `quality` 路径不受影响。
2. **长时循环回放 Jetsam**：连续 25 s 1080p `VideoDecoder` 无限循环回放后，`WebKit.GPU` 峰值 **3.0 GB** + `videocodecd` **1.27 GB** 被 Jetsam。疑似 `IOSurface`/`CVPixelBuffer` 未及时释放（`Eemt` 分片与 `,sbf` 原子树里引用的 pixel buffer），待确有需要时再查是否 `IOSurface` 泄漏（对应 §13 U10）。

---

### 附：内核侧 selector 伪代码（与 E1-E4 一一对应）

```cpp
IOReturn externalMethod(uint32_t sel, IOExternalMethodArguments *a, ...) {
  IOLockLock(lock_);
  switch (sel) {
  case 0:
    if (a->scalarInputCount != 1 || a->scalarOutputCount < 3) return kIOReturnBadArgument;
    r = buffers(a->scalarInput[0], a->scalarOutput);   // {capacity, sendVA, queueVA}
    if (!r) a->scalarOutputCount = 3;
    return r;
  case 1: case 2:
    if (a->structureInputSize != 16) return kIOReturnBadArgument;
    /* 1 = register guest UUID (session id), 2 = deregister */ return kIOReturnSuccess;
  case 3: {
    if (a->scalarInputCount != 6 || a->scalarOutputCount < 1) return kIOReturnBadArgument;
    uint64_t len = a->scalarInput[0];
    const uint64_t *surfaces = a->scalarInput + 1;     // 5 slots, 0 = unused
    if (!send_ || len < 48 || len > capacity_) return kIOReturnBadArgument;
    r = message(len, surfaces, 5, a->scalarOutput);    // 复制到内核缓冲 + 记录 surface id
    if (!r) a->scalarOutputCount = 1;
    return r;
  }
  case 4: return kIOReturnSuccess;                      // 队列已排空
  default: return kIOReturnUnsupported;
  }
}
```

*（本文件是 M5.1 的协议底账；`v155`–`v159` 的实现与真机验收矩阵见 §14。）*
