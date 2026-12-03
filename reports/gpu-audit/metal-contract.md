# metal-contract 模块审计报告（方向② Metal 衔接）

- 审计对象：`package/Gpu/service/`（A650Accelerator.cpp / AGXAccelerator.cpp / A650Abi.h），关联消费方契约（NativeAdrenoMetalPlugin.mm / NativeMetalBridge.rs / tu_knl_darwin.cc），对照参考实现（NativeAdrenoPublish.cpp / NativeAdrenoUserClient.cpp / GpuProbe.cpp）与 msm 内核。
- 审计性质：对抗式、证据驱动、只读。每条结论附亲自读到的 file:line，并标注 `code_fact`（读到的事实）或 `inference`（推断）。
- 结论编号格式：`MC-xx`。

---

## 0. 摘要（含与共享上下文的冲突点）

共享上下文（gpu-audit-context.md §5）与本模块实测源码的冲突点：

1. 上下文说"SMMU 只有一种叶子属性（writeback 被丢弃）"——**属实**（A650BoArena.cpp:149 显式 `(void)writeback; (void)shareability;`），但补充关键事实：该唯一叶子的实际属性是 **WBWA + Inner-Shareable（可缓存）**，不是"非缓存"：叶描述符 `kLeafUnpriv=0xE43`（A650SmmuPageTable.h:26）的 AttrIndx[4:2]=0，而 VTCR 默认 SH0=IS/ORGN0=WBWA/IRGN0=WBWA（A650Smmu.cpp:68-70）。**A650Accelerator.cpp:221 的注释"与 GPU 侧的 PTE 属性保持一致：非缓存"与事实相反**（code_fact）。
2. 上下文说"Turnip 发 contiguous=0"——属实（tu_knl_darwin.cc:1159），且我方 `Alloc` 无视该字段、恒用 `IOMallocContiguous`（A650BoArena.cpp:36 `(void)contiguous`），上下文已列为已知缺口，本报告补充硬件后果。
3. 上下文说"Submit 同步等 fence（Turnip 是异步语义）"——属实（A650Cp.cpp:641 `return WaitFence(seq)` 在 `SubmitIbs` 内），并补充：**同步 + 非 Busy 错误映射会直接触发客户端判 device lost**（tu_knl_darwin.cc:2251-2254，见 MC-12）。
4. 上下文 §5 的"chip_id/gmem/va/ubwc/macrotile/bank_bit"待核对项——本报告给出同 SoC 参考实测值（GpuProbe.cpp:1047-1048），发现 **gmem_bytes、ubwc_swizzle、macrotile_mode、uche_trap_base、chip_id 五处与参考不符**（MC-17）。
5. 上下文说"插件连接成功、10 个进程建出设备、方法集始终只有 Query/BoAlloc/BoMap/BoCpuMap/GetDeviceInfo/SetPriority"——与本报告读到的客户端代码链一致；"从未 Submit"的完整候选链见 §3。

---

## 1. 方法逐条差异表（20 方法，客户端期望 vs 我们返回）

客户端期望来源：tu_knl_darwin.cc（Turnip Darwin 后端）与 NativeAdrenoUserTest.h（插件 stage-1 测试）。我方实现：A650Accelerator.cpp runInner（行 411-668）。

| # | 方法 | 客户端期望（证据） | 我们返回 | 判定 |
|---|---|---|---|---|
| 1 | Query | 24 B Params；abi_version 必须==2（tu_knl_darwin.cc:285-287）；flags 读 OwnedCoherent/HostImport/SubmitManifest/StatusPage 决定后续路径 | 24 B，version=2，flags=OwnedCoherent（A650Accelerator.cpp:1141），input_bits=32/output_bits=36 | 匹配；flags 只宣告 OwnedCoherent 与实现一致（code_fact） |
| 2 | BoAlloc | bytes 4KiB 对齐 ≤max_bo；contiguous=0（tu_knl_darwin.cc:1159）；失败→OUT_OF_DEVICE_MEMORY（yIr 区 vk_errorf） | 校验 bytes/contiguous，Arena.Alloc；**bytes 被 AlignUp 到 16 KiB**（A650BoArena.cpp:47）；contiguous 被无视恒物理连续（:36）；槽满→NoMemory | 部分匹配；两处偏差见 MC-2/MC-7 |
| 3 | BoMap | iova 客户端自选（kDeviceClientIova）；writeback=0/share=2 恒发（tu_knl_darwin.cc:1176-1181）；失败→BoFree 回滚+OUT_OF_DEVICE_MEMORY（:1062-1072） | 校验 perms/reserved/窗口/属性后 Map；writeback/shareability **丢弃**（A650BoArena.cpp:149）；reply.iova 原样回（A650Accelerator.cpp:497） | 我们做了但方式不同：属性维度坍缩（MC-4） |
| 4 | BoFree | 缓存淘汰/清理时发（tu_knl_darwin.cc:1062、bo_finish→retire 队列） | Arena.Free：先 Unmap 再释放物理；**不检查活动 CPU 映射**（A650BoArena.cpp:188-216 Free 无 mapping_leases 概念） | 部分匹配；参考有 leases 保护（NativeAdrenoUserClient.cpp:318-320） |
| 5 | Submit | 异步：回 fence 立即返回；ring 无空间回 **kIOReturnBusy** 并重试（tu_knl_darwin.cc:2245-2254）；queue 恒 0（:2223）；非 Busy 错误→device lost | **同步等 fence**（A650Cp.cpp:641）；超时映射为 kIOReturnTimeout（A650Accelerator.cpp:527）；**从不返回 Busy** | 我们做错了（MC-12/MC-13） |
| 6 | WaitFence | 0 超时=只查一次；100ms 切片轮询（tu_knl_darwin.cc:499-508）；fence=0 合法路径（wait 前先看 status_page） | WaitFenceTimeout：`mp[fence]>=seq`；timeout=0 单次轮询；**无符号 `>=` 比较，32 位回绕不处理**（A650Cp.cpp:546-560） | 匹配主路径；回绕语义差（MC-14） |
| 7 | GetTimestamp | 校准用连读两次，要求 ticks!=0 且单调（tu_knl_darwin.cc:2662-2668） | 读 CP_ALWAYS_ON_COUNTER 0x980/0x981 一次（A650Cp.cpp:571-580），无轮询 | 匹配（code_fact） |
| 8 | GetStatus | faults/suspends 单调计数；**kIOReturnUnsupported 视为"未接线、恒健康"**（tu_knl_darwin.cc:2478-2480）；变化→重启记账 | **恒 0/0**（A650Cp.cpp:583-589），返回 Success | 我们做错了：恒 0 还返回 Success，客户端会一直信"健康"（MC-15） |
| 9 | SetMetadata | 伪 handle 也接受（先记文本后验 handle，NativeAdrenoUserTest.h:13-14） | 先记日志再验 handle（A650Accelerator.cpp:582-587） | 匹配（code_fact） |
| 10 | GetMetadata | 容量<已存长度要拒绝（NativeAdrenoUserClient.cpp:404 `asked<metadata_bytes → BadArgument`） | 截断返回 got=min(cap,stored)（A650BoArena.cpp:245-250） | 语义偏差：参考拒绝、我们截断（P3） |
| 11 | CreateQueue | 参考实现才用；Turnip 后端**从不调用**（全文件无 CreateQueue 调用点，queue 恒 0，tu_knl_darwin.cc:2223） | 全局 gQueues[8] 记账（A650Accelerator.cpp:592），跨客户端共享 | 冗余 + 跨客户端命名空间（MC-19） |
| 12 | CloseQueue | 同上 | 同上 | 同上 |
| 13 | BoCpuMap | 返回 token+bytes；随后 IOConnectMapMemory64(token, **kIOMapCopybackCache**，因 OwnedCoherent 已宣告，tu_knl_darwin.cc:1322-1326） | 返回 token（slot+1）；clientMemoryForType 里 `*options \|= kIOMapInhibitCache`（A650Accelerator.cpp:221） | **契约矛盾**（MC-5） |
| 14 | BoCpuUnmap | token 必须与 map 返回一致、reserved=0（参考 NativeAdrenoUserClient.cpp:350-353 校验 token） | **只查 reserved，handle/token 全不校验**，恒 Success（A650Accelerator.cpp:616-623） | 我们做错了（MC-16，P3） |
| 15 | GetDeviceInfo | 64 B；va_start/va_size=客户端窗口；ubwc 三字段（highest_bank_bit/swizzle/macrotile）进 ubwc_config（tu_knl_darwin.cc:2615-2622） | 64 B；字段值见 §6 | 结构匹配；5 个字段值与同 SoC 参考不符（MC-17） |
| 16 | BoImport | HostImport 未宣告→客户端直接拒（tu_knl_darwin.cc:1249-1250），不调用 | 未实现返回 Unsupported（A650Accelerator.cpp:650-653） | 一致（都不宣告），但能力缺失（missing_nodes #1） |
| 17 | SetPriority | {1,3}；foreground==3 非法（tu_knl_darwin.cc:353-355） | 只记账恒 Success，**不校验 0..5/3 拒绝**（A650Accelerator.cpp:625-632） | P3 偏差 |
| 18 | Note | kind 1/2，count≤30 | 校验 count，记日志（:635-641） | 匹配 |
| 19 | SubmitManifest | SubmitManifest 位未宣告→客户端走纯 Submit（tu_knl_darwin.cc:2227-2230 条件） | 未实现（:650-653） | 一致；能力缺失（missing_nodes #2） |
| 20 | GetSurfaceGen | 同上，Seed 未宣告则不调用 | 未实现 | 一致；能力缺失（missing_nodes #2） |

---

## 2. 核心谜题："设备建出来了但从未 Submit"——客户端预提交候选点全列表

以下每个候选点都给出"未满足即不提交"的完整链条与证据等级。客户端源码事实：

- **stage-1 模式（本设备现状）**：插件无 `NativeAdrenoMetal.publish` 标记 → `initWithAcceleratorPort:` 返回 nil，系统用软渲染（NativeAdrenoMetalPlugin.mm:791 `if (publish::requested()) return publish::deviceForPort(port);` → 否则跑测试线程）。**系统中唯一的 Submit 来源就是插件测试线程的 `adrenoUserTest` 与其 `turnipPhase`**（:885-905），渲染服务器不会发任何 Metal 提交。code_fact。
- `adrenoUserTest` 的门禁链（NativeAdrenoUserTest.h）：
  1. `runTest(gpu, 0x101)` 与 `runTest(gpu, 0x401)` 各跑一遍（ASa/cDS 区），**两次都 verified==4 且 replay 通过，才调用 `turnipPhase`**（3t3 `if (verified == 4 && verifiedWc == 4 && replayed) turnipPhase(gpu)`）。code_fact。
  2. `runTest` 内部顺序：Query→GetDeviceInfo→BoAlloc×2→BoMap×2→BoCpuMap×2→`map(token,0x101/0x401)`→写 IB→**Submit**→WaitFence→verify→GetTimestamp→BoCpuUnmap→BoFree（EKA-MoV 区）。code_fact。
  3. 任一 BoMap/BoCpuMap/map/Submit/WaitFence 失败 → `runTest` 提前返回 → verified<4 → turnipPhase 不执行 → **该进程永不 Submit**。code_fact。
- Turnip 设备创建路径（dw_open_connection）本身只调 Query/GetDeviceInfo/SetPriority + BoAlloc/BoMap/BoCpuMap（tu_knl_darwin.cc:285-313、1159-1184、1311-1326），**与观测方法集完全吻合**——观测到的方法集正是"设备已建、提交未发"的指纹。code_fact。

按"未满足即不提交"列候选点：

| # | 候选点 | 证据 | 等级 |
|---|---|---|---|
| C1 | **BoCpuMap 后的缓存模式被改写，0x401 写组合 run 失败 → 双 run 门禁关闭**：clientMemoryForType 对 BO 路径执行 `*options \|= kIOMapInhibitCache`（A650Accelerator.cpp:221）。XNU 的 `mapClientMemory64` 用调用后 options 建映射时，客户端的 0x401（anywhere+WriteCombine）变 0x501（CopybackInner，缓存化）；测试注释明确 WC run 依赖 memcpy/非对齐写（NativeAdrenoUserTest.h:296-299）。缓存化 + 同 SoC 参考 int-147 实测"cacheable+WB → IB 执行全零、GPU 挂死"（NativeAdrenoUserClient.cpp:198-207）→ 第二次 run 的 verify 失败 → 门禁关。若按客户端注释"调用方 flags 覆盖驱动返回值"的另一解读（tu_knl_darwin.cc:1320-1322），则我们的 `\|=` 是死代码，0x401 生效，此点不成立——两种解读都证明 `\|= kIOMapInhibitCache` 要么有害要么无用，必须删 | **inference（最强候选）** |
| C2 | **BO 无归属、clientClose 不清场 → kMaxBo=128 耗尽 → BoAlloc NoMemory → 命令流 BO 建不出 → 无提交**：观测"BoAlloc 85 成功、0 次 BoFree"。clientClose 只 terminate（A650Accelerator.cpp:227-238），不清 arena；参考 clientClose→releaseAll 逐 BO 释放（NativeAdrenoPublish.cpp:307-311 / NativeAdrenoUserClient.cpp:210-231）。Turnip 的 BO 进 retire+size-class 缓存，无内存压力/无 trim 时不发 BoFree（tu_knl_darwin.cc:1059-1063 缓存启用、1384-1448 bo_finish 入队）；槽满后每次新 BoAlloc 都 NoMemory（A650BoArena.cpp:44）→ VK_ERROR_OUT_OF_DEVICE_MEMORY → 提交前分配失败 | **inference（并列最强候选，与上下文阻塞①一致）** |
| C3 | **同一进程多 BO 的 iova 相邻 <16 KiB 时静默互覆**：客户端按请求大小（4 KiB 粒度）分配 iova（tu_knl_darwin.cc:1145 darwin_allocate_iova 用 alloc_size），我们映射 16 KiB 对齐的物理段（A650BoArena.cpp:47），PTE 无占用检查直接覆写（A650SmmuPageTable.cpp:188）→ CP 取到的 IB/描述符内容错乱 → 提交后挂死或错误执行 | inference（与 MC-3 同根因） |
| C4 | **Submit 同步 + 超时→kIOReturnTimeout → 客户端判 device lost 立即断送**：只要首笔 Submit 发生且 CP 在 1000×100µs 内没完成（A650Cp.cpp:90-91、641），返回 Timeout（A650Accelerator.cpp:527）；客户端对非 Busy 非 Success 一律 `vk_device_set_lost`（tu_knl_darwin.cc:2251-2254）→ 设备丢失 → 后续永不提交。观测到"从未 Submit"说明此点尚未触发，但它是"第一笔提交就会炸"的形态 | code_fact（风险前置，非当前主因） |
| C5 | **GetTimestamp 校准失败不阻断提交**（只是不宣 calibrated_timestamps 扩展，tu_knl_darwin.cc:2662-2671），排除 | code_fact（排除项） |
| C6 | **队列/资源绑定**：submitqueue_new 恒用 kernel queue 0、不调 CreateQueue（tu_knl_darwin.cc:518-526），排除 | code_fact（排除项） |
| C7 | **缓存目录**：设备已建成 → 目录已满足（bridge open() 需要可写 pipeline_cache_dir，NativeMetalBridge.rs:229-237），排除 | code_fact（排除项） |
| C8 | **能力位**：OwnedCoherent 已宣告、floor 已绕过（上下文确证 vkCreateDevice 已发生），排除 | code_fact（排除项） |

**最可能排序（inference）**：C2（arena 无归属累积 + 单 slot 门禁放大，与上下文阻塞①同源）≈ C1（缓存模式改写破坏测试的第二条腿，直接关上 turnipPhase 门）＞ C3（重叠映射，挂死而非不提交）＞ C4（首笔提交的即时风险）。C1/C2 都指向同一观测指纹：方法集停在 BoCpuMap、Submit/WaitFence/GetTimestamp/BoFree 全部缺席——`runTest` 恰好死在 Submit 前的一步（BoCpuMap 计数 66 < BoMap 80 < BoAlloc 85 的递减漏斗与之吻合：越靠近 Submit 的方法调用数越少，且观测到 BoCpuMap 失败 14 次、BoMap 失败 5 次）。

---

## 3. BoCpuMap → clientMemoryForType 的映射属性契约（kIOMapInhibitCache 与 OwnedCoherent 的矛盾）

三个互相矛盾的代码事实：

1. **宣告**：`gInfo.params.flags = abi::kParamsOwnedCoherent`（A650Accelerator.cpp:1141）；ABI 注释定义该位="BO 对 CPU 可缓存、对 GPU 写回共享"（A650Abi.h:64）。
2. **实现注释与动作**：clientMemoryForType 对 BO 路径 `*options \|= kIOMapInhibitCache` 且注释称"与 GPU 侧的 PTE 属性保持一致：非缓存"（A650Accelerator.cpp:221）。
3. **GPU 侧真实属性**：叶 0xE43 AttrIndx=0（A650SmmuPageTable.h:26）→ 落到 VTCR 默认 SH0=IS/ORGN0=WBWA/IRGN0=WBWA（A650Smmu.cpp:68-70）→ **WBWA-IS 可缓存**，不是非缓存。code_fact。

客户端契约（tu_knl_darwin.cc:1320-1326）原文事实：OwnedCoherent 宣告时客户端以 `kIOMapCopybackCache` 映射并假设"GPU maps the pages write-back inner-shareable"。位运算推演（code_fact）：0x300(copyback) | 0x100(inhibit) = 0x300（不变，inhibit 位已在 copyback 内）；0x401(WC) | 0x100 = **0x501(CopybackInner)**。即该 `|=` 对 copyback 是 no-op、对 WC 是把"非缓存 Normal"扭成"缓存化"——两个方向都错或无效。

同 SoC 硬证据（参考 NativeAdrenoUserClient.cpp:197-207，SM8250 实测记录）："int-147 kept them cacheable under IO coherence and mapped the GPU side write-back: the first Turnip IB executed zeros and the GPU hung"。我们当前组合（CPU copyback + GPU WBWA-IS 恒对一切 BO）与 int-147 同构。inference：首笔真实 Turnip 提交（copyback 映射写 IB）面临 IB 读零/挂死风险；自测通过是因为内核自写 IB 走非缓存内核 VA（A650BoArena.cpp:20 `map(kIOMapAnywhere|kIOMapInhibitCache)`）。

结论：`|= kIOMapInhibitCache` 必须删除；GPU 侧应按 BoMap 的 writeback/shareability 分化（参考 NativeAdrenoUserClient.cpp:279-282：自属 BO 非缓存+WC，仅导入内存且只读才 coherent）。

---

## 4. scanout 客户端 type 0x4148 契约（参考 NativeAdrenoPublish 里的 handoff）

参考实现（code_fact）：

- `NativeAdrenoHandoffOpenType=0x4148`：只服务 handoff 的连接，**不挂 GPU core、不占连接槽**（NativeAdrenoPublish.cpp:52-55、662-666 `if(type==NativeAdrenoHandoffOpenType){connection->setHandoffOnly();...}`）。
- 方法 0x7000..0x7003 转发给 `native_gop_handoff_call`（mode/wait-frame/complete），不碰 GPU（:47-52、:614-616）。
- 内存类型 `NativeAdrenoScanoutType=0x5343`（'SC'）：clientMemoryForType 返回 `native_gop_handoff_memory()`，`*options=kIOMapAnywhere|kIOMapInhibitCache`（固件帧缓冲，设备内存，CPU 永不缓存）（:51、330-336）。

我方（code_fact）：

- MakeUserClient 对 type 0x4148 **没有专门分支**：非 0x4147 的 type 只记日志，仍创建完整 AGXDeviceUserClient（A650Accelerator.cpp:216-219 的 `if (type != abi::kPluginOpenType)` 分支 + 无条件 `new AGXDeviceUserClient`）。
- clientMemoryForType 无 0x5343 分支 → 对 scanout 类型走 BO token 反查 → kIOReturnBadArgument（A650Accelerator.cpp:210-224）。
- runInner 无 0x7000-0x7003 转发。

判定：**他们有我们没有**（显示 handoff 整条链缺失）。后果：GopFramebuffer 无法通过 GPU 呈现（方向③ missing_nodes #4）。

---

## 5. DeviceInfo 逐字段核对（同 SoC SM8250 参考实测值）

参考值来源：GpuProbe.cpp:1047-1048（真机 SM8250）与 :1041-1046 注释；msm 内核 X 校验：adreno_a6xx.c:450-453 写 UCHE_TRAP_BASE=0x1fffffffff000。

| 字段 | 我方值（A650Accelerator.cpp） | 同 SoC 参考值（GpuProbe.cpp:1047） | 判定 |
|---|---|---|---|
| chip_id | 0x060500ff（:1148） | **0x06050002**（Linux adreno_device.c 实际值） | 都能让 Turnip 算出 gpu_id=650（tu_knl_darwin.cc:2597-2601 只看高 3 字节），但 0x…ff 不是硬件 ADRENO_CHIPID；若未来后端像 0x43050a01 那样精确匹配 chip_id 会失配（:2602-2604 已有此模式）。P3 |
| gmem_bytes | 512 KiB（:1150） | **0x120000 = 1 MiB+128 KiB**（"Linux 对 a650 家族的报告值"） | **不符**（P1）：gmem 尺寸错 → tile 预算错 → GMEM 渲染路径错误。我方注释引用的 a620 组 512K 张冠李戴 |
| gmem_base | 0（:1151） | 0（默认；A650 不编程 UCHE GMEM base，GpuProbe.cpp:1071、adreno_a6xx.c:456-463） | 匹配 |
| uche_trap_base | 0（:1152） | **0x1fffffffff000**（hw_init 写入值；adreno_a6xx.c:450-453） | **不符**（P1/P2）：Turnip 读进 device->uche_trap_base（tu_knl_darwin.cc:2604），0 会破坏依赖该窗口的路径 |
| va_start/va_size | 0x70000000 + 128 MiB（:1155-1156） | 0x20000000 + 1.5 GiB（每个客户端再切窗，NativeAdrenoPublish.cpp:99-102） | 内部自洽（与 arena 窗口一致），但 128 MiB 对渲染服务器过小：参考渲染服务器峰值 934 MiB（:95-98 注释）。P2 |
| highest_bank_bit | 16（:1159） | 16 | 匹配 |
| ubwc_swizzle | 0（:1160，"无实证"） | **6（level2+level3，Linux 对除 A610 外所有 A6XX 的默认）** | **不符**（P1）：bank_swizzle_levels=0 会生成错误 UBWC 布局 |
| macrotile_mode | 0 四通道（:1162） | **1 八通道**（该硬件 RBBM_NC_MODE_CNTL 复位即 1，2026-10-24 实测；SM8250 Linux ubwc_config macrotile 置位） | **不符**（P1）：UBWC 图块布局错 → 颜色错乱 |
| ubwc_version | 0（:1163） | 4（UBWC 4.0） | Turnip 后端确实不消费（tu_knl_darwin.cc:2615-2622 只取三字段）→ P3，但应填真实值 |
| flags | kDeviceClientIova（:1164） | kDeviceClientIova | 匹配 |

---

## 6. 逻辑缺陷清单（真实 bug）

- **MC-1（P1）BoMap 任意 handle → 内核越界读**：A650BoArena.cpp:135 `iova + entries_[HandleSlot(handle)].bytes` 在校验 `handle` 是否合法**之前**执行；`HandleSlot` = `(UINT32)handle-1`（:21）无上界。用户传 handle=0xDEADBEEF → 读 entries_[0xDEADBEEE]（每项 ≥64 B → 偏移 ~178 GB）→ 内核 OOB 读（可致错判或读敏感内存）。DAGU_MAP_REFUSE 宏里同样的读有 `HandleSlot(handle) < kMaxBo` 保护（:121-122），但 :135 这一处没有——**同函数内两处处理不一致**。code_fact。
- **MC-2（P1）Alloc 恒 16 KiB 对齐 + 无视 contiguous**：A650BoArena.cpp:15/47。Turnip 按 4 KiB 粒度给 iova（tu_knl_darwin.cc:1145），相邻 BO 间隔可 <16 KiB；我们映射 16 KiB 段 → 同一客户端内合法布局也会重叠（见 MC-3）。且物理连续对 `contiguous=0` 是纯浪费/碎片化（6 MiB BO 分配依赖 IOMallocContiguous 找到连续物理）。code_fact。
- **MC-3（P1）SMMU 页表无占用检查，静默覆写叶子**：A650SmmuPageTable.cpp:188 无条件 `l3->virt[...] = ...|leaf_bits`；Map 不查"该 iova 是否已映射给别的 BO"。参考（vm_->map 有对象表与 span 审计，NativeAdrenoUserClient.cpp:284-285 返回错误、失败记 native_adreno_map_fail）。后果：重叠映射静默让 GPU 读错物理页（数据破坏），且跨进程必然发生——每个进程的 darwin_process_va 都从 va_start 起分（tu_knl_darwin.cc:194-196 每进程独立分配器 + 全局单页表 + 客户端期望内核"拒绝重叠 map"（:194-196 注释：kernel refused the map → cleanup lost the device）——**客户端把"内核会拒绝重叠"当契约**，我们反而静默接受。code_fact + inference（后果）。
- **MC-4（P1）writeback/shareability 丢弃 + OwnedCoherent 组合 = 同 SoC 参考的已证实挂死配置**：见 §3。code_fact（丢弃）+ inference（后果，参考 int-147 记录）。
- **MC-5（P1）BoFree 不查活动用户映射**：A650BoArena.cpp Free 直接 IOFreeContiguous，无 mapping_leases；参考 freeBo 在 leases 非零时回 Busy（NativeAdrenoUserClient.cpp:318-320）。若客户端在未 unmap 时 BoFree（异常路径），用户 PTE 指向已释放物理页 → 参考里同样场景触发过 pmap_assert_free panic（NativeAdrenoPublish.cpp:178-183 的注释记录）。code_fact（我方缺失）+ inference（后果）。
- **MC-6（P2）RingSubmit/wptr 无锁竞态**：A650Cp.cpp:407-430 写 ring、推进 wptr_、写 CP_RB_WPTR 全程无锁；gDevice/gFenceSeq/gQueues 全为全局单例（A650Accelerator.cpp:39-41、:305）。多进程并发 Submit（每进程一个 device、各自 submit_mutex 只保护进程内，tu_knl_darwin.cc:2258-2263 注释确认锁是 submit_mutex 级别）→ ring 内容交错、wptr 错乱 → CP 执行损坏包。code_fact（无锁）+ inference（后果）。
- **MC-7（P2）Submit 同步 + 错误码映射**：A650Cp.cpp:641 `return WaitFence(seq)`；超时→A650Accelerator.cpp:527 `r==Argument?BadArgument:Timeout`；客户端非 Busy 即 device lost（tu_knl_darwin.cc:2251-2254）。RingSubmit 的 100ms 消费超时（A650Cp.cpp:90-91）与 WaitFence 的 100ms 都会变成 device lost——首笔提交稍有延迟就判死。且同步语义使客户端 inflight[8]/Busy 重试机制（tu_knl_darwin.cc:2144-2155）完全失效。code_fact。
- **MC-8（P2）fence 复位竞态**：SubmitIbs 先把共享 `memptrs.fence` 清 0 再提交（A650Cp.cpp:628），并发第二笔提交会再次清 0，依赖 `>=` 比较侥幸兜底（:538-539 注释自认"旧 fence 精确值再也读不到"）。32 位 seq 回绕时无符号 `>=` 直接失效（WaitFenceTimeout :548）。code_fact。
- **MC-9（P2）clientClose 不清 arena + 单客户端槽位**：A650Accelerator.cpp:227-238（clientClose 仅 terminate）；BO/映射/iova 全滞留 → 128 槽耗尽（C2）。参考：close 必须 releaseAll 后才清槽（NativeAdrenoPublish.cpp:307-322 `releaseAll(&g.clock,2000000)`）。code_fact。
- **MC-10（P2）隧道头误判**：runInner 对**所有** depth=0、input≥8 的调用无条件查前 8 字节（A650Accelerator.cpp:404-411）。任一合法方法的输入前 4 字节恰为 0x4e544e4c（如 WaitFence 的 fence 低 32 位、BoMap 的 handle 低 32 位被恶意构造）→ 被当作隧道调用，inner=第二 4 字节 → 走错方法或 Unsupported。当前 handle 值域小（≤128）不触发，但该分支本应只在"本连接确认为隧道连接"时启用（参考 NativeAdrenoPublish.cpp:648-652 同为无条件判断，但参考有 dispatch 表兜底）。code_fact。
- **MC-11（P3）其余**：BoCpuUnmap 恒 Success 不校验（§1 表 14）；SetPriority 不校验 3（§1 表 17）；GetMetadata 截断 vs 参考拒绝（§1 表 10）；gQueues 全局跨客户端（队列 ID 命名空间污染 + gNextQueue 回绕到 0）；mailbox 页无轮询线程、任何人可拿（参考只给 backboardd slot0，NativeAdrenoPublish.cpp:255-268、338-347）。

---

## 7. 冗余与死代码

- `AGXDeviceUserClient` 的 `Depth/recordMethod/OpenRecord` 取证层：大量代码只服务于诊断（可接受，但注意 gOpenTable[12] 无锁并发复用槽位注释自认"最坏丢计数"）。
- `A650Cp::SelfTestFence/SubmitFence/WaitFence`（A650Cp.cpp:511-543）：SubmitFence 只在 SelfTestFence 用；SelfTest 系列在上电自检后不再被调用（PublishAccelerator 前）——保留但无运行时调用方（code_fact：全仓 grep 无 SubmitFence 其他调用点，仅内部）。
- `clientMemoryForType` 的 mailbox 分支（A650Accelerator.cpp:192-209）：探测恒成功（:406 无条件 Success），沙箱白名单放行后客户端永不落 mailbox；且内核不轮询该页 → 该分支是"半成品"死代码（参考有 poller，NativeAdrenoPublish.cpp:231-274）。
- `kMaxQueues=8` 队列记账（§1 表 11/12）：Turnip 不调用，纯为 ABI 完整性。
- `abi::SharedStatus` 常量与静态断言（A650Abi.h:232-255）：方法 21 未实现，布局断言保留给未来。
- `AGXAccelerator::copyProperty` 三重重载 + `NotePropertyRead`（AGXAccelerator.cpp:99-118）：与 A650Accelerator.cpp:724-743 的同名函数重复实现（两处 `static unsigned gPropertyReads` 各一份）。

---

## 8. 架构依赖与流程缺陷

- **依赖倒置**：service 层直接依赖全局单例 `gDevice/gArena/gFenceSeq/gQueues`（A650Accelerator.cpp:37-41、305），且 `AGXDeviceUserClient` 通过函数指针 `gNewUserClient`（AGXAccelerator.cpp:37-46）反向挂接——两个 TU 循环依赖靠弱符号/函数指针拆开，可运行但脆弱（`dagu_accelerator_create` 未链接时静默回落普通 IOService，Metal 发现静默失效，A650Accelerator.cpp:1050-1054）。
- **失败路径不可回滚**：BoMap 成功后 `e.iova` 在 smmu 失败路径未回滚（A650BoArena.cpp:150-162 先 Map 后置位，Map 失败返回前 iova 未写，OK；但 Map 成功后再 Unmap/Free 之外的任何失败无补偿）；PublishAccelerator 中 `dagu_accelerator_create` 与 personality 注册失败只打日志继续（:1037-1054），无降级裁决。
- **单客户端准入的自证陷阱**：`gPluginClientsLive` 门禁放在 MakeUserClient 尾部（A650Accelerator.cpp:766-775），但 Turnip 枚举 probe 与设备创建是**同一进程先后两次 open**（tu_knl_darwin.cc:2366-2371"枚举 probe 关闭连接；设备创建再占单槽"）。若枚举连接尚未 close 时设备创建 open 到达 → kIOReturnBusy → VK_ERROR_INITIALIZATION_FAILED（tu_knl_darwin.cc:283-284）→ 该进程无设备。观测到 10 个进程建出设备说明时序通常错开，但这是竞态窗口（inference）。
- **中断/完成通知依赖倒置**：Submit 用 `kEventCacheFlush | kEventIrq`（A650Cp.cpp:622）写 fence 并**发中断**，但本模块没有 GIC SPI 消费者（上下文 §5：无接线）——事件写了 IRQ 位却无处理者，等于"发了没人收的牌"；等待侧全靠 CPU 轮询（:546-560）。msm 流程中 fence 中断→kgsl dispatcher→irq work（adreno_dispatch.c）→唤醒等待者，我们是"有发出、无接收"的半套。code_fact。

---

## 9. 与 msm 开源流程的偏差（逐条 file:line）

| # | msm 流程 | 我们 | 判定 |
|---|---|---|---|
| D1 | kgsl 提交前 `kgsl_context` 切换 + `CP_WAIT_FOR_ME`（adreno_pm4types.h:339 的 cp_wait_for_me，我司注释自引 A650Cp.cpp:68-71 的 FT8 区） | 每次 SubmitIbs 包前 CP_WAIT_FOR_ME(0x13)+3 个 UCHE/CCU invalidation（A650Cp.cpp:597-611），与参考 prologue 对齐（A650Cp.cpp:80-84 注释引 NativeAdrenoRing.cpp:175-190） | 匹配（code_fact） |
| D2 | kgsl 上电写 UCHE_TRAP_BASE_LO/HI=0xfffff000/0x0001ffff（adreno_a6xx.c:450-453）；A650 不编程 UCHE_GMEM_RANGE（:456-463） | hwInit 未写 UCHE_TRAP_BASE；DeviceInfo.uche_trap_base=0 | **我们有缺口**（与 MC-17 uche 行同源） |
| D3 | kgsl 每 BO 按用户请求分页/连续分配（页段池，kgsl_sharedmem） | 恒物理连续（A650BoArena.cpp:36/47） | 我们做了但方式不同（更差） |
| D4 | kgsl ring 空→`kgsl_ringbuffer_issuecmds` 等空间或 EBUSY（adreno_ringbuffer.c） | 同步提交、无空间概念、无 Busy | 我们做错了（MC-7） |
| D5 | kgsl fence 经 IRQ 完成（adreno_dispatch.c dispatcher） | 轮询 + 发 IRQ 事件无人收 | 我们做了但方式不同（MC-§8 第 4 条） |
| D6 | kgsl `a6xx_ubwc_config`：SM8250 macrotile_mode 置位、swizzle level2/3、hbb=16（GpuProbe.cpp:1041-1046 转述 + 659-660 实测） | macrotile 0 / swizzle 0 / hbb 16 | **我们做错了**（MC-17） |
| D7 | kgsl BO CPU 映射：自属 BO=WC + GPU 非缓存；导入内存只读才 coherent（参考 NativeAdrenoUserClient.cpp:197-207、279-282） | 全部 WBWA-IS + copyback | **我们做错了**（MC-4） |
| D8 | kgsl 关闭连接排空本客户端的 job 与 BO（releaseAll，NativeAdrenoUserClient.cpp:210-231） | clientClose 不清任何东西 | **我们做错了**（MC-9） |

---

## 10. 硬件契约风险

- **H1**：强制物理连续（MC-2）——6 MiB BO 的 IOMallocContiguous 在碎片化后期必然失败；SM8250 有 SMMU，本无必要。
- **H2**：忽略 writeback 且把一切 BO 做成 WBWA-IS（MC-4）——同 SoC 参考实测挂死形态；CPU copyback 写 IB 无 flush（参考依赖 WC 免维护，我们组合需要维护却没有）。
- **H3**：轮询代替中断（D5）——WaitFence 每 100µs 忙等（A650Cp.cpp:91），渲染服务器的等待线程长期烧 CPU；参考用 SPI 中断+睡眠（NativeAdrenoPublish.cpp:511-522 的 wait 外挂 100µs 睡眠+中断唤醒注释）。
- **H4**：`kEventIrq` 位随每次 fence 事件发出但无 GIC SPI 接线——若后续接线 GIC，历史挂起中断会一次性爆发；当前无接线时该位是无效动作（A650Cp.cpp:622）。
- **H5**：GetStatus 恒 0 返回 Success——客户端 `darwin_device_check_status` 以此判"无上下文丢失"（tu_knl_darwin.cc:2487-2493）；GPU 真挂死时我们仍报健康，客户端不会触发 restart 记账。返回 Unsupported 反而会让客户端按"未接线"跳过（:2478-2480）。code_fact。

---

## 11. 三分类汇总

**他们有我们没有**
1. 每客户端 VM/地址窗口（NativeAdrenoVm.cpp 602 行 + kClientWindows，NativeAdrenoPublish.cpp:99-102；per-client context `useContext(context_)`，NativeAdrenoUserClient.cpp:346）。
2. mailbox 轮询线程（NativeAdrenoPublish.cpp:231-274）。
3. 0x4148 scanout handoff + 0x5343 内存（§4）。
4. BoImport/HostImport 页固定（NativeAdrenoUserClient.cpp:238-297 importBo + query flags :157）。
5. 真中断 + Timer（上下文 §6 行 4）。
6. 页段池/散布 BO 支持（reference memory 模块 320 行）。
7. 强制拆用户映射（dropViews/removeMappingForDescriptor，NativeAdrenoPublish.cpp:285-300）。
8. 提交异步 + ring 空间管理 + Busy 语义（NativeAdrenoSubmit.cpp 422 行）。

**我们做了但方式不同**
1. 隧道/mailbox 双通道——我们隧道恒可用、mailbox 半成品（A650Accelerator.cpp:404-411、192-209）。
2. 单地址空间 + 单 arena + 单 ring（上下文 §6 行 1-3）——语义等价性依赖单客户端门禁，而门禁有竞态窗口（§8）。
3. 提交 prologue 与 msm 对齐但同步执行（D1/D4）。
4. 设备发布方式：运行时元类 staging + personality 注入（A650Accelerator.cpp:950-1044）vs 参考静态继承——功能性相同，依赖构建脚本 `.set` 钉符号（AGXAccelerator.cpp:15-22 注释），脆弱性见 §8。
5. 沙箱放行：我们 XNU 补丁按进程白名单（上下文 §6 行 5），参考驱动内 setProperty("NativeSandboxGrant") + 自跑 macf/resolver（NativeAdrenoPublish.cpp:676-686）。

**我们做错了**
1. MC-1 越界读（A650BoArena.cpp:135）。
2. MC-2/MC-3 对齐膨胀 + PTE 无占用检查静默覆写（A650BoArena.cpp:47 + A650SmmuPageTable.cpp:188）。
3. MC-4 OwnedCoherent 三元矛盾 + int-147 同构挂死风险（§3）。
4. MC-7 同步 Submit + 无 Busy + 超时即 device lost（A650Accelerator.cpp:527 + tu_knl_darwin.cc:2251-2254）。
5. MC-9 clientClose 不清场 → BO 无归属耗尽（A650Accelerator.cpp:227-238 vs NativeAdrenoPublish.cpp:307-322）。
6. MC-15/H5 GetStatus 恒 0 却返回 Success（A650Cp.cpp:583-589）。
7. MC-17 DeviceInfo 五字段与同 SoC 实测不符（§5 表）。
8. BoCpuUnmap 恒 Success / SetPriority 不校验 / GetMetadata 截断（§1 表 14/17/10）。

---

## 12. missing_nodes（方向③：本模块缺失的系统节点）

1. **BoImport(16) + kParamsHostImport**：Turnip 无拷贝导入（IOSurface）路径（tu_knl_darwin.cc:1249-1250 gate）、桥 selftest 的 import() 步骤（NativeMetalBridge.rs:300-327）都需要；缺它 → VK_ERROR_INVALID_EXTERNAL_HANDLE / 0x6505。
2. **SubmitManifest(19)/GetSurfaceGen(20) + kParamsSubmitManifest(+Seed)**：M4.8 访问审计/预取路径（tu_knl_darwin.cc:2168-2224）。
3. **共享状态页（方法 21/kParamsStatusPage/'STAT'）**：WaitFence 用户态快路径 + IRQ retire + Preempt/Poisoned 标志（tu_knl_darwin.cc:318-333、470-496）；没有它每次 wait 都走 syscall、无 IRQ retire 通知。
4. **0x4148 scanout handoff 连接 + 0x5343 scanout 内存**：显示链（GopFramebuffer→插件 presenter）缺（§4）。
5. **每客户端 VM/页表/地址窗口**：解除单客户端准入与跨进程 PTE 覆写（MC-3）的前提（参考 NativeAdrenoVm.cpp + kClientWindows）。
6. **mailbox 内核轮询线程**：沙箱全拒 selector 时的兜底通道（参考 NativeAdrenoPublish.cpp:231-274）。
7. **GIC SPI 中断接线 + fence 中断唤醒**：替代 100µs 轮询（D5/H3）。
8. **fault/suspend 记账（GetStatus 数据源）**：CP/RBBM 中断里的 fault epoch、suspend 计数，当前恒 0（A650Cp.cpp:583-589）。
9. **BoFree 的映射租约与强制 unmap（dropViews）**：防"释放后用户 PTE 存活"（参考 NativeAdrenoPublish.cpp:285-300）。
10. **ring 空间管理与 Busy 语义 + 异步提交队列**（参考 NativeAdrenoSubmit.cpp）。

---

## 13. 证据表

| 结论 | 证据 file:line | 标注 |
|---|---|---|
| writeback/shareability 丢弃 | A650BoArena.cpp:149 | code_fact |
| 叶属性实为 WBWA-IS | A650SmmuPageTable.h:26 + A650Smmu.cpp:68-70 | code_fact（推断链路：AttrIndx=0→VTCR 默认） |
| 注释称"非缓存"与事实相反 | A650Accelerator.cpp:221 | code_fact |
| OwnedCoherent 宣告 | A650Accelerator.cpp:1141；A650Abi.h:64 | code_fact |
| 客户端 copyback/WC 选择 | tu_knl_darwin.cc:1322-1326 | code_fact |
| 0x401|0x100=0x501 | IOTypes.h 位定义（kIOMapInhibitCache=0x100、CopybackInner=0x500） | code_fact（推演） |
| int-147 cacheable+WB 挂死记录 | NativeAdrenoUserClient.cpp:197-207 | code_fact（参考实测记录） |
| HandleSlot 越界读 | A650BoArena.cpp:21、135 vs :121-122 有保护 | code_fact |
| Alloc 16KiB 对齐/无视 contiguous | A650BoArena.cpp:15、36、47 | code_fact |
| PTE 无占用检查覆写 | A650SmmuPageTable.cpp:188 | code_fact |
| 客户端把"内核拒绝重叠"当契约 | tu_knl_darwin.cc:194-196 注释 | code_fact |
| Submit 同步 | A650Cp.cpp:641；错误映射 A650Accelerator.cpp:527 | code_fact |
| 非 Busy 即 device lost | tu_knl_darwin.cc:2251-2254 | code_fact |
| RingSubmit 无锁 | A650Cp.cpp:407-430（无锁原语）；kPoll 常量 :90-91 | code_fact |
| clientClose 不清 arena | A650Accelerator.cpp:227-238 vs 参考 NativeAdrenoPublish.cpp:307-322 | code_fact |
| GetStatus 恒 0 | A650Cp.cpp:583-589；客户端语义 tu_knl_darwin.cc:2478-2493 | code_fact |
| DeviceInfo 参考值 | GpuProbe.cpp:1047-1048；注释 :1041-1046；msm adreno_a6xx.c:450-463 | code_fact |
| 我方 DeviceInfo 值 | A650Accelerator.cpp:1148-1164 | code_fact |
| 0x4148/0x5343 参考实现 | NativeAdrenoPublish.cpp:51-55、330-336、662-666 | code_fact |
| 我方无 0x4148 分支 | A650Accelerator.cpp:216-219、740-786 | code_fact |
| runTest 门禁链 | NativeAdrenoUserTest.h:126-137（runTest 顺序）、:376-384（turnipPhase 门禁） | code_fact |
| 观测方法集指纹 | tu_knl_darwin.cc:285-313、1159-1184、1311-1326 | code_fact |
| Turnip 每进程 VA 分配器 | tu_knl_darwin.cc:185-196 | code_fact |
| 单槽竞态窗口 | tu_knl_darwin.cc:2366-2371 + A650Accelerator.cpp:766-775 | inference |
| BoFree 无租约保护 | A650BoArena.cpp:188-216（Free 无 leases 检查）vs NativeAdrenoUserClient.cpp:318-320 | code_fact |
| IRQ 位发出无人收 | A650Cp.cpp:622 + 上下文 §5"无 GIC SPI 接线" | code_fact |
| 隧道头无条件判定 | A650Accelerator.cpp:404-411 | code_fact |
