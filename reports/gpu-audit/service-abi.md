# GPU 架构审计 —— service-abi（IOCtl 服务 / ABI / 隧道 / mailbox）

> 模块：`package/Gpu/service/`（A650Accelerator.cpp 1196 行、AGXAccelerator.cpp 241、A650BoArena.cpp 303、A650Abi.h 291、IOAcceleratorESBase.h 35）
> 审计对象：我方 5 文件 vs 参考实现 `refs/other/SM8250_UniXNU-tb371fc/drivers/Adreno650/{NativeAdrenoPublish,NativeAdrenoUserClient,NativeAdrenoABI}.*`
> 客户端契约：`UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc`、`UniXNU/drivers/AdrenoMetal/NativeAdrenoUserTest.h`
> 内核补丁（已应用）：`out/dagu/…/tree/.cache/xnu-work/iokit/Kernel/IOUserClient.cpp`（zzw-native-adreno-sandbox-grant）
> 证据规则：所有 file:line 均经本人读取；code_fact = 读到的事实，inference = 推断；置信度按 高/中 标注。

## 0. 与共享上下文"已确证事实"的核对（冲突点）

| 上下文结论 | 我方核实 | 结论 |
|---|---|---|
| 客户端从不调 BoFree | tu_knl_darwin.cc:751 有 `dw_call(BoFree)`，但平时 BO 进 retire 缓存不释放（tu_knl_darwin.cc:78-91，缓存只在内存压力/分配失败时 flush） | **表述不精确**：客户端会调 BoFree，只是被缓存大幅延迟；"arena 128 槽会耗尽"的后果判断成立 |
| Submit 同步等 fence | A650Cp.cpp:641 `return WaitFence(seq)` | 一致 |
| Alloc 强制物理连续、忽略 contiguous=0 | A650BoArena.cpp:36 `(void)contiguous` + :52 `IOMallocContiguous` | 一致 |
| writeback/shareability 被丢弃 | A650BoArena.cpp:149 `(void)writeback; (void)shareability` + :151 `MapUnpriv(iova, pa, bytes)`（无属性/权限参数） | 一致，且**权限位也被丢弃**（上下文未提，见 §6） |
| 第二个插件 client 返回 Busy | A650Accelerator.cpp:767-774 | 一致 |
| Status() 恒 0 | A650Cp.cpp:583-589 | 一致 |
| SetPriority 只记账 | A650Accelerator.cpp:635-642 | 一致 |
| Query.flags 只宣告 OwnedCoherent；16/19/20 未实现未宣告 | A650Accelerator.cpp:1141（flags=2）、:650-656（16/19/20 → Unsupported） | 一致 |
| "10 个进程建出设备" 与单客户端门共存 | tu_knl_darwin.cc:42-43 注释："the kernel service has a single connection slot"，客户端按单槽设计 | 不冲突：10 进程为**串行** open；并发渲染场景仍被门挡住（§4.5） |

## 1. 结论总览（top_issues，P0→P2）

| # | 严重度 | 结论 | 核心证据 |
|---|---|---|---|
| 1 | P0 | BoMap 用用户可控 handle 直接索引 `entries_[HandleSlot(handle)]`，slot ≥ 128 时越界读内核内存（可 panic） | A650BoArena.cpp:135 |
| 2 | P1 | Submit 同步 + 固定 100 ms 轮询上限（kPollCount=1000×kPollDelayUs=100µs）；客户端把非 Busy 错误一律判为 device lost，重负载必然误判 | A650Cp.cpp:90-91、641；tu_knl_darwin.cc:628-629 |
| 3 | P1 | BoFree 无 CPU 映射租约检查、无 in-flight 检查即摘 PTE、释放物理内存 → 用户 PTE 悬垂（参考实现 int-087 同型 pmap_assert_free panic） | A650BoArena.cpp:194-201；对照 NativeAdrenoUserClient.cpp:294-317 |
| 4 | P1 | 整个 service 模块无任何锁；任意非 0x4147 type（含进度打点 0x4147xxxx）都被授予完整 GPU 客户端；RingSubmit 无 ring 空间检查直接覆写 → 并发提交破坏 ring/页表 | grep 无 IOLock；A650Accelerator.cpp:163-166、766；A650Cp.cpp:413 |
| 5 | P1 | 单客户端门与多进程并发渲染冲突：第二进程 IOServiceOpen → Busy → VK_ERROR_INITIALIZATION_FAILED（参考实现 4 槽 + 每客户端窗口，int-196 前正是黑壁纸症状） | A650Accelerator.cpp:767-774；tu_knl_darwin.cc:196-197；NativeAdrenoPublish.cpp:112-114 |
| 6 | P1 | BO 无归属：handle 无 owner 字段、全局单 arena，任何客户端可 Free/Map/CPU-map 任何 BO → 跨客户端数据破坏 | A650BoArena.h:77-90；A650Accelerator.cpp:482-485 |
| 7 | P1 | WaitFenceTimeout 单位混用：`mach_absolute_time()/1000`（毫 tick）与 `timeout_ns`（纳秒）直接相加，截止时间错位（24 MHz 时基下每请求 1 ns 实等 ~41.67 µs）；GPU 挂起时一次 100 ms 切片等待可阻塞数十分钟 | A650Cp.cpp:554-558（code_fact）；时基影响为 inference |
| 8 | P2 | mailbox 只有被动页、无轮询线程：沙箱不放行任何 selector 时，客户端回退 mailbox 并在 3 s 后 -2 失败（官方契约 NativeAdrenoUserTest.h:55-71），我们这条后备通道是死的 | A650Accelerator.cpp:196-211；对照 NativeAdrenoPublish.cpp:183-212 |

## 2. 三分类对比

### 2.1 他们有我们没有（缺失）

| # | 参考实现 | 证据（参考） | 我方现状 | 证据（我方） |
|---|---|---|---|---|
| 1 | mailbox 轮询线程 `nativeAdrenoMailboxPoller`（1 kHz，读 seq→加锁→runCore→写 status/响应 seq，dmb sy） | NativeAdrenoPublish.cpp:183-212 | 只发一页、写 magic，无人消费请求 | A650Accelerator.cpp:191-211 |
| 2 | 多客户端连接槽（4）+ 每客户端 VA 窗口 + 每客户端队列区间 | NativeAdrenoPublish.cpp:112-114、223-274 | 全局单槽 + 单地址空间 + 全局队列表 | A650Accelerator.cpp:68、329-330、766-776 |
| 3 | 每客户端 BO 句柄表（find/publish/clear，句柄私有） | NativeAdrenoUserClient.cpp:35-61 | 全局 arena，句柄无归属 | A650BoArena.h:77-90 |
| 4 | BO CPU 视图租约计数（mapping_leases）+ 关闭时强制拆视图（dropViews→removeMappingForDescriptor） | NativeAdrenoUserClient.cpp:595-596、NativeAdrenoPublish.cpp:277-290 | 无租约、无强制拆视图 | A650BoArena.cpp:101-110（仅 token 反查） |
| 5 | 提交前自检沙箱两道门（mac_iokit_check_open + io_filter_resolver）并记录裁决；per-client `NativeSandboxGrant` 授权 | NativeAdrenoPublish.cpp:645-652、683-686 | 从不调用这两道门；白名单进程直接跳过全部裁决且不记录 | A650Accelerator.cpp:746-749（注释自述）；全文件无调用点 |
| 6 | fault/suspend 计数器挂接（attachStatus，来自 IRQ 模块），无挂接时 GetStatus 返回 Unsupported | NativeAdrenoUserClient.cpp:383-398 | Status 恒 0 且返回 Success | A650Cp.cpp:583-589 |
| 7 | 进度打点协议：0x4147<value> 打开被**计数并拒绝**（不建连接），0x8000/0xC000/0x7fff 文本流解码进遥测表 | NativeAdrenoPublish.cpp:577-623 | 打点 open 被当完整客户端创建（每个 mark() 一个真 client） | A650Accelerator.cpp:163-166、757-778 |
| 8 | 显示交接：open type 0x4148（handoff-only 连接）、方法 0x7000-0x7003、scanout 内存 type 0x5343、export 0x7100 | NativeAdrenoPublish.cpp:47-62、461-476、330-336 | 全部无 → 任何 >20 的方法返回 Unsupported | A650Accelerator.cpp:650-656 |
| 9 | WaitFence 在锁外睡眠等待（GPU 中断 ≤100 µs 唤醒），锁内只做零超时轮询 | NativeAdrenoPublish.cpp:403-443 | 全程 IODelay 忙等（A650KernelIo.cpp:49-52 → IODelay） | A650Cp.cpp:534-540、554-558 |
| 10 | BoImport（钉住调用进程自己的页，IOSurface 零拷贝路径） | NativeAdrenoUserClient.cpp:218-248 | 未实现（不宣告，客户端侧能力存在） | A650Accelerator.cpp:650-651；tu_knl_darwin.cc:430-446 |
| 11 | 每进程名打开上限（非渲染服务进程 8 次/启动）防崩溃循环 | NativeAdrenoPublish.cpp:687-695 | 无 | — |

### 2.2 我们做了但方式不同

| # | 事项 | 参考做法 | 我方做法 | 评估 |
|---|---|---|---|---|
| 1 | 沙箱放行 | 驱动内自查两道门 + 记录裁决 + per-client grant 属性（内核补丁按 provider 类白名单 + client 属性放行） | 内核补丁按 **service 属性 `NativeSandboxGrantProcess` 的进程名清单** 跳过 MACF 与 resolver（xnu-work IOUserClient.cpp:4339-4346、4390、4550、4559）；驱动侧写死清单 | 见 §4.2 优劣 |
| 2 | 连接类名 | 故意叫 `AGXDeviceUserClient`（沙箱档案只认此名；注释 NativeAdrenoPublish.cpp:10-12） | 同名（A650Accelerator.cpp:93），同样享受档案放行 | 一致 |
| 3 | externalMethod 校验 | 建 16 项 `IOExternalMethodDispatch` 表，交给 `IOUserClient::externalMethod` 统一按表校验入/出长度 | 完全绕过表机制，逐方法手写 `DAGU_ABI_IN/OUT` 严格等长校验 | 语义等价；副作用见 §4.4（部分方法忽略 output 校验） |
| 4 | 队列 | 每客户端 8 槽，queue id = 槽号 1..7 | 全局 8 槽、id 单调递增（gNextQueue++），跨客户端共享 | 语义偏离：queue id 可跨客户端重放 |
| 5 | 服务发布 | 单服务 `NativeAdrenoGpuPublished`，板级注入 vm/submit/ring/clock/timer/info | 双服务（普通 IOService + 真 IOAcceleratorES 子类）+ 元类 staging + personality 登记 + addInstance 手工补登记 + 通知探针 | 后者是为 Metal 发现流程的补丁堆（§7） |
| 6 | BoMap 校验 | 参考在 core 里校验 permissions/writeback/shareability/iova（NativeAdrenoUserClient.cpp:254-256） | 我方在 arena.Map 校验，但**缺 permissions 高位检查、且校验后丢弃全部属性**（A650BoArena.cpp:133-138、149-151） | 我方校验更弱且属性不生效 |
| 7 | SetMetadata | runCore 先记文本（report/report2 分槽），再走 core 校验 handle | runInner 先打日志，再 gArena.SetMetadata 校验 | 契约一致（伪 handle 文本先落地） |
| 8 | 客户端缓存 | 每次 core 调用包 `IOLock(g.lock)` | 无锁（依赖单客户端门） | 门只拦 0x4147，外来 type 可并发 → 不安全 |

### 2.3 我们做错了（真实缺陷）

见 §6 逐条（P0/P1/P2 明细）+ §1 top_issues。

## 3. 20 方法 dispatch 完整性核对

dispatch 位于 A650Accelerator.cpp:414-657；方法号定义 A650Abi.h:33-54；Query.flags 宣告 A650Accelerator.cpp:1141。

| 方法 | 实现 | 返回 | 客户端是否会调用（按当前 flags） |
|---|---|---|---|
| 1 Query | ✅ gInfo.params 回拷 | Success | 是，dw_open_connection（tu_knl_darwin.cc:206-216） |
| 2 BoAlloc | ✅ | NoMemory/BadArgument | 是 |
| 3 BoMap | ✅ | BadArgument | 是 |
| 4 BoFree | ✅（无租约检查） | Success/BadArgument | 是（缓存 flush 时） |
| 5 Submit | ✅（同步） | Success/BadArgument/Timeout/NotReady | 是 |
| 6 WaitFence | ✅ | Success/Timeout | 是 |
| 7 GetTimestamp | ✅（读 0x980/0x981） | Success/NotReady | 是 |
| 8 GetStatus | ✅（恒 0） | Success/NotReady | 是 |
| 9 SetMetadata | ✅（先记后验） | Success/BadArgument | 是 |
| 10 GetMetadata | ✅（静默截断） | Success/BadArgument | 是 |
| 11 CreateQueue | ✅（全局槽） | Success/NoSpace | 是 |
| 12 CloseQueue | ✅ | Success/BadArgument | 是 |
| 13 BoCpuMap | ✅ | Success/BadArgument | 是 |
| 14 BoCpuUnmap | ✅（恒 Success） | Success | 是 |
| 15 GetDeviceInfo | ✅ | Success | 是 |
| 16 BoImport | ❌ Unsupported（:650-651） | Unsupported | 否——flags 未宣告 HostImport（tu_knl_darwin.cc:430-431 前置检查） |
| 17 SetPriority | ✅（只记账，foreground==3 不拒绝） | Success | 是（默认 {1,3}） |
| 18 Note | ✅（只日志） | Success | 是 |
| 19 SubmitManifest | ❌ Unsupported（:651-652） | Unsupported | 否——flags 未宣告（tu_knl_darwin.cc:570-572） |
| 20 GetSurfaceGen | ❌ Unsupported（:652-653） | Unsupported | 否——需 SubmitManifestSeed（tu_knl_darwin.cc:487） |

**结论**：16/19/20 返回 Unsupported 且未在 Query.flags 宣告，**与客户端 gating 一致，不会触发误调用**；但代价是丢失 IOSurface 零拷贝导入、manifest 提交与 status page 三项能力（客户端侧均已支持）。方法 21（status page）同理未宣告。code_fact + inference（一致性成立）。

## 4. 七个重点问题逐答

### 4.1 mailbox 轮询线程：差距与必要性
- 参考：`nativeAdrenoMailboxPoller`（NativeAdrenoPublish.cpp:183-212）1 kHz 轮询，读 request seq（+4）、方法（+12）、长度（+20/+24），输入 +0x40 / 输出 +0x800，加全局锁执行 runCore，写 status（+16）与 response seq（+8），dmb sy 屏障；页面只在渲染服务连接（slot 0，backboardd）mount 时创建/清零（:255-270），只发给 owner 且要求 live_（:338-346）。
- 我方：clientMemoryForType(0xC0DE) 只分配一页、写 magic 'MAIL'、缓存描述符、`kIOMapInhibitCache`（A650Accelerator.cpp:191-211）。**没有任何消费方**。
- 必要性：官方测试 `openMailbox()`（NativeAdrenoUserTest.h:82-88）在 `probe()` 找**不到任何被放行的 selector** 时才启用；`mailboxMethod` 等 response seq 最多 3 s（:55-71）。当前白名单进程（backboardd 等）在内核补丁里跳过 resolver（xnu-work IOUserClient.cpp:4559 的条件短路），probe 恒成功、mailbox 不启用；但**任何未进白名单的 Metal 进程**（沙箱档案放行 AGXDeviceUserClient 类、selector 过滤生效）一旦无 selector 被放行即回退 mailbox → 我方 3 s 超时 -2，插件挂死。
- 分类：他们有我们没有。必要性：当前白名单路径下 dormant，但属于沙箱契约的后备通道，缺失即违反官方 ABI 契约；且我方页面 cache 模式（InhibitCache）与参考（普通缓存，:342）不一致（coherent 性在 ARM64 上无差异，属性能/语义偏差）。code_fact + inference（触发条件）。

### 4.2 主动调 mac_iokit_check_open 与故意叫 AGXDeviceUserClient：与进程白名单方案对比
- 参考两个设计点的原文动机：类名 AGXDeviceUserClient 因"原始沙箱档案只放行该 user client 类名，且系统里没有别的实体能创建它"（NativeAdrenoPublish.cpp:10-12）；驱动在 newUserClient 里**亲自执行**两道沙箱门（mac_iokit_check_open + io_filter_resolver）只为**记录谁被哪道门拒绝**（:80-84、645-652），再由补丁按 client 属性 `NativeSandboxGrant` 授予（:675-686）。
- 我方：类名相同（A650Accelerator.cpp:93），享受档案放行；但**从不执行两道门**（全文件无调用），改由内核补丁按 service 属性 `NativeSandboxGrantProcess` 的**进程名**列表放行（xnu-work IOUserClient.cpp:4339-4346、4390、4550-4559），列表由驱动写死（A650Accelerator.cpp:985-986、AGXAccelerator.cpp:111-112）。
- 优劣对比：
  - 我们方案更简单、无 KPI/entitlement 依赖，且顺带覆盖 set-properties 门（xnu-work :4092-4096）；
  - 缺点①：裁决从未被执行/记录 → 丢失"哪个进程被哪道门拒绝"的取证（我方注释自己承认，A650Accelerator.cpp:746-749）；
  - 缺点②：放行判据是一个**用户可写注册表属性**——同一补丁对 `native_sandbox_grant(entry)` 的进程放行 io_registry_entry_set_properties（xnu-work :4092-4096），白名单内进程（含 Preferences）可改写 `NativeSandboxGrantProcess` 给自己名单外进程提权（inference，P2）；
  - 缺点③：grant 粒度是进程名而非"client 属性 + provider 类"，任何以该进程名运行的新服务自动获得 GPU 全权，且我方言 driver 又接受任意 open type（§4.5），比参考（逐 client 授予 + 拒绝外来 type）宽。
- 分类：我们做了但方式不同（粒度更粗、取证更弱、有一个可写提权面）。

### 4.3 kIOReturn ↔ 客户端预期逐一核对（tu_knl_darwin.cc）

| 方法 | 客户端处理 | tu_knl_darwin.cc | 我方返回 | 一致？ |
|---|---|---|---|---|
| Query/GetDeviceInfo | 非 Success → VK_ERROR_INITIALIZATION_FAILED | 206-216 | Success | ✅ |
| SetPriority | 忽略返回值；foreground==3 由客户端自拒 | 313、347-348 | Success（不校验 3） | ⚠️ 服务端不执行"3 拒绝"契约 |
| GetStatus | Unsupported → 视为"无计数器"成功；Success 且 faults 变化 → restart 计数 | 2479-2491 | Success 恒 0 | ⚠️ 语义偏差：永远无法发现上下文丢失（当前无害，有提交后是隐患） |
| BoAlloc | 任何失败 → VK_ERROR_OUT_OF_DEVICE_MEMORY | 参考注释 :160-162 | NoMemory/BadArgument | ✅（BadArgument 也被当 OOM，与参考一致） |
| BoMap | 失败 → darwin_map_failure | 1184 附近 | BadArgument | ✅ |
| BoCpuMap | 失败 → 映射失败 | 1313 | Success/BadArgument | ✅ |
| BoCpuUnmap | 忽略返回值 | 745 | 恒 Success | ⚠️ 参考会校验 token/租约（NativeAdrenoUserClient.cpp:600-610） |
| BoFree | **Busy → 重试**（-retire 循环） | 751-753、1063 | Success/BadArgument（从无 Busy） | ⚠️ 参考的 Busy 语义（租约未清）在我方不存在 → 客户端重试分支永不可达；我方在租约存在时也直接释放（§6） |
| Submit | Success → 取 fence；**Busy → 等待最老 inflight fence 后重试**；其它 → **vk_device_set_lost** | 617-641（628-629 为 lost 分支） | Success / **Timeout**（同步等待 100 ms 上限）/ BadArgument / NotReady；**从不返回 Busy** | ❌ 核心偏差：客户端期待的"ring 满 → Busy → 重试"协议不存在；我方同步模型超时即 device lost |
| WaitFence | Success/Timeout 之外 → device lost；分片 ≤100 ms | 486-495 | Success/Timeout | ✅（但 Timeout 的时标受 §6.7 单位 bug 扭曲） |
| GetTimestamp | 非 Success → -1 | 2434-2438 | Success/NotReady | ✅ |
| GetMetadata | 非 Success → false | 1364 | Success（静默截断）/BadArgument | ⚠️ 容量不足时参考回 BadArgument（:660），我方截断成功 |

### 4.4 隧道协议 + mailbox + SetMetadata 伪 handle 与官方 NativeAdrenoUserTest.h 的契约
- 隧道：官方契约 `{kTunnelMagic, method}`，probe 方法 0xffffffff 必须返回 0，且**每个被沙箱放行的 selector 上 probe 都要成功**（NativeAdrenoUserTest.h:76-101）；我方实现一致（A650Accelerator.cpp:392-412，深度 0 时剥离 8 字节递归）。✅
- mailbox：官方契约要求响应 seq +8 由内核回写（:65-69）；我方无 poller → **契约不满足**（§4.1）。❌
- SetMetadata 伪 handle：官方契约"驱动先记录文本、再校验 handle"（NativeAdrenoUserTest.h:104-107）；我方先打日志、后 `gArena.SetMetadata`（A650Accelerator.cpp:558-573），与参考 runCore 先记后验（NativeAdrenoPublish.cpp:406-417）一致。✅（注意 handle=1 恰好是我方 slot 0 首个 BO 的合法句柄，与参考 next_handle_=1 相同，行为一致。）
- 差异点：我方隧道 probe 分支**不检查 output 长度**（probe 无 output，客户端按此发），与参考一致；但我方 `externalMethod` 绕过 IOUserClient 表校验后，BoFree/WaitFence/BoCpuUnmap/SetMetadata/Note/CloseQueue 六种方法**完全忽略 `structureOutputSize`**（参考 dispatch 表给它们 out=0，由 IOKit 拒绝非零输出），属校验弱化（code_fact：A650Accelerator.cpp:482-484、532-538、626-633、558-573、643-649、601-609 均无 DAGU_ABI_OUT）。

### 4.5 单客户端准入与"10 个进程各自建设备"
- 事实：门只对 `type == kPluginOpenType` 生效（A650Accelerator.cpp:766）；第二插件 client → `kIOReturnBusy`（:773）。
- "10 进程建设备"与门并存的解释：客户端连接是每进程独立（tu_knl_darwin.cc:42-43 注释明言内核单连接槽），10 进程各自 open→query→建设备→close 是**串行**完成的（boot 期时序），门从未触发。
- 正确性判断：**与参考实现冲突**。参考是 4 槽 + 每客户端窗口 + 每客户端队列区间，专门支持"每 Metal 进程一个连接"（NativeAdrenoPublish.cpp:4-8、112-114、223-274）；其 int-196/int-198 注释记录了并发渲染进程（PosterBoard 壁纸、iconservicesagent 图标、WidgetRenderer 小组件）同时需求。我方门生效时，第二个并发进程 IOServiceOpen → Busy → `VK_ERROR_INITIALIZATION_FAILED`（tu_knl_darwin.cc:196-197，无重试）→ 壁纸/小组件黑屏（参考 int-196 同款症状）。同时门**不拦**任意非 0x4147 type 的并发完整客户端（A650Accelerator.cpp:163-166），他们可同时进入、覆写同一页表——门给了"单客户端"幻觉却没有真正单客户端。
- 分类：我们做错了（把全局单地址空间的权宜之计做成了与多进程渲染硬冲突的准入策略；参考按客户端隔离来解决同一底层限制）。

## 5. msm 开源流程对照（逐条）

| # | 我方行为 | 我方证据 | msm 对照 | msm 证据 |
|---|---|---|---|---|
| 1 | Submit 同步等 fence（RingSubmit 等 CP 消费 + WaitFence 等 fence 值） | A650Cp.cpp:407-431、528-544、641 | kgsl 提交只写 ring 即返回（异步），完成靠中断处理函数退休时间戳 | adreno_ringbuffer.c:618-800 提交路径无等待；adreno.c:633 `adreno_irq_handler`（IRQ 退休） |
| 2 | 等待一律忙等（IODelay） | A650KernelIo.cpp:49-52（IODelay）；A650Cp.cpp:430、539、558 | waittimestamp 走睡眠等待（drawctxt wait，中断唤醒），fault 经 -EPROTO 上报 | adreno.c:3641-3675 |
| 3 | 提交前奏 CP_WAIT_FOR_ME + UCHE/CCU depth/CCU color 三个 CP_EVENT_WRITE | A650Cp.cpp:600-608 | a6xx 提交路径无 per-submit UCHE 事件；CCU depth/color 事件 24/25 由 `a6xx_ccu_invalidate` 提供 | adreno_a6xx.c:2426-2438；adreno_ringbuffer.c:590-800 无 UCHE 事件（UCHE 出现在 a3xx 的 type0 路径，adreno_a3xx.c:195）——我方 UCHE 事件的必要性未确认（未确认/待核） |
| 4 | 收尾 CACHE_FLUSH_TS + IRQ 位写 fence 到 memptrs，但**没有中断接线消费 IRQ**，靠轮询内存 | A650Cp.cpp:621-625、528-544 | CACHE_FLUSH_TS 同样是收尾事件，但由 IRQ 处理函数结算 | adreno_ringbuffer.c:739-743（CACHE_FLUSH_TS）；adreno.c:633 |
| 5 | fence 语义"至少到"（>= 比较） | A650Cp.cpp:530-535 | kgsl 时间戳为单调 memstore 值，等待语义相同 | adreno.c:3692-3699（memstore timestamp 读取） |
| 6 | ring 无空间检查、直接覆写 wptr | A650Cp.cpp:413-414 | `adreno_ringbuffer_allocspace` 先保证空间再写，不足则睡眠等待 | adreno_ringbuffer.c:618-620 |
| 7 | IB 直给 CP_INDIRECT_BUFFER（type 0x3F） | A650Cp.cpp:615-618 | kgsl a6xx 用 CP_INDIRECT_BUFFER_PFE + IB2 链式，每 IB 有前导标识 | adreno_ringbuffer.c:929、1119（CP_INDIRECT_BUFFER_PFE） |
| 8 | 提交前 `dsb sy` 排空 IB | A650Cp.cpp:635-637 | kgsl 无对应维护（BO 走 IOMMU 无缓存映射时不需要） | 全树无对应（未确认语义差异） |

## 6. 真实缺陷明细（对抗式）

### 6.1 P0 — BoMap 句柄越界读（崩溃）
- A650BoArena.cpp:135：`iova + entries_[HandleSlot(handle)].bytes` 在**句柄存在性校验之前**用 `HandleSlot(handle)`（= 低 32 位 -1，:24）索引 `entries_[128]`（A650BoArena.h:92）。
- 用户可控：BoMap 的 handle 由客户端任意填（A650Accelerator.cpp:455-463 只查输入长度）。handle=0xFFFFFFFF → slot=0xFFFFFFFE → 越界读 ~256 GiB 偏移 → 内核 panic。宏 DAGU_MAP_REFUSE 内部却加了 `HandleSlot(handle) < kMaxBo` 的防御（A650BoArena.cpp:121-122），说明作者知道这个坑，但 :135 漏加。code_fact（P0），修复前任何客户端可崩内核（对已放行进程是本地 DoS；对沙箱来说是远程面）。

### 6.2 P1 — 同步 Submit 与 100 ms 轮询上限 → 误判 device lost
- A650Cp.cpp:90-91：kPollCount=1000、kPollDelayUs=100 → SubmitIbs 尾部 `WaitFence(seq)`（:641）固定最多忙等 100 ms；RingSubmit 自身还先等一次最多 100 ms（:424-431）。
- tu_knl_darwin.cc:628-629：Submit 返回非 Success 非 Busy → `vk_device_set_lost`。重负载帧 GPU 执行 >100 ms 时（或 ring 因诊断开销短暂停滞时）→ Timeout → 设备丢失，且是**确定性的**——Submit 内等待的对象就是刚提交的帧本身。
- 对照：参考 Submit 异步只排队（NativeAdrenoUserClient.cpp:319-352）；msm 同样异步（§5.1）。分类：我们做错了（语义 + 客户端协议双错配）。

### 6.3 P1 — BoFree 无租约/无 in-flight 检查
- A650BoArena.cpp:188-212：Free 不检查"是否有存活 CPU 映射"与"是否有在途提交"，直接 Unmap PTE、release descriptor/map、`IOFreeContiguous`。客户端若未先 BoCpuUnmap/IOConnectUnmapMemory64（崩溃残留、外来客户端、或 retire 缓存与内存压力竞态），用户 PTE 悬垂指向已释放物理页 → pmap_assert_free panic。
- 参考的防护：freeBo 有 `mapping_leases` → Busy（NativeAdrenoUserClient.cpp:302），close 时 dropViews 强制拆映射（NativeAdrenoPublish.cpp:277-290），且注释明确记录了不这么做的同型事故（int-087，"BoFree hang"，:156-158）。分类：他们有的护栏我们没有。

### 6.4 P1 — 全模块无锁 + 外来 type 无限客户端 + ring 无空间检查
- 无锁：service 目录四个 cpp 无任何 IOLock/锁调用（grep 0 命中）；参考每次 core 调用都持 g.lock（NativeAdrenoPublish.cpp:435-451）。
- 外来 type：A650Accelerator.cpp:163-166 接受任意非 0x4147 type 建完整客户端（参考：拒绝，NativeAdrenoPublish.cpp:667-673；进度打点也拒绝，:577-623）。门的豁免理由（:64-67）是为打点通道，但实现上把打点与"任意 type"混为一谈。
- ring 覆写：A650Cp.cpp:413 直接写 `ring[(wptr_+i)%ring_dwords]`，仅校验 `dwords < ring_dwords`（:412），无 rptr 空间检查 → 两个并发提交（外来客户端 + 插件客户端，或未来 mailbox poller）互相覆写未消费包。
- 组合后果：绕过单客户端门的并发方可在同一全局页表/arena/ring 上竞态 → PTE 覆写、ring 损坏、BO 归属破坏。分类：我们做错了。

### 6.5 P1 — BO 无归属（跨客户端句柄窃取/破坏）
- Entry 无 owner（A650BoArena.h:77-90）；BoFree/BoMap/BoCpuMap 直接用全局句柄（A650Accelerator.cpp:482-485、475-477、616-618）。任何客户端可 Free/重映射他人 BO（参考：句柄在每客户端 entries_ 表内，天然隔离，NativeAdrenoUserClient.cpp:35-61）。配合 §6.4 的外来 type 准入，任何被放行进程（含白名单进程内被注入的代码）可破坏渲染服务的 BO。分类：我们做错了。

### 6.6 P2 — WaitFenceTimeout 单位混用
- A650Cp.cpp:554-558：`deadline = mach_absolute_time()/1000u + timeout_ns`，循环比较 `mach_absolute_time()/1000u >= deadline`。mach_absolute_time 返回 tick（须经 absolutetime_to_nanoseconds 换算——同仓 A650Accelerator.cpp:368 就是正确用法），/1000 后是"毫 tick"，与纳秒直接相加。以 24 MHz 时基（ARM64 常见 CNTFRQ）计算，每 1 ns 请求量对应 ~41.67 µs 实等 → 客户端 100 ms 切片在 fence 不完成时（GPU 挂起）变成 ~69 分钟阻塞；Submit 的 wait_fence 前置（A650Accelerator.cpp:498-501）同函数同 bug。code_fact（算式），量级为 inference（依赖 CNTFRQ）。
- 顺带：WaitFence(fence=0) 我方 `mp>=0` 恒真即成功（A650Cp.cpp:549-551），参考回 BadArgument（NativeAdrenoUserClient.cpp:670）。

### 6.7 P2 — 权限/属性位在 SMMU 层被整体丢弃
- A650BoArena.cpp:133 只查 `permissions & 1`（缺参考的 `&~3u` 高位检查，NativeAdrenoUserClient.cpp:254）；:149-151 `(void)writeback; (void)shareability`，:151 `MapUnpriv(iova, e.pa, e.bytes)` 无权限参数 → 只读请求（perm=1）得到可写 PTE；writeback=1 请求得到非写回叶子。上下文已确认 writeback 被丢弃；权限位被丢弃是新增确认（code_fact）。

### 6.8 P2 — Query 宣告 OwnedCoherent 但交付非缓存映射
- A650Accelerator.cpp:1141 flags=OwnedCoherent（语义：BO 对 CPU 可缓存、对 GPU 写回共享，A650Abi.h:69）；A650BoArena.cpp:59 内核视图 `kIOMapInhibitCache`、:263-264 用户描述符原样物理范围（clientMemoryForType 再 | InhibitCache，A650Accelerator.cpp:221）。客户端因此建立 HOST_CACHED|HOST_COHERENT 内存类型预期（tu_knl_darwin 依赖该 flag 过 floor，我方注释自述 :1130-1139），实际得到非缓存 → 性能契约偏差（功能可用）。code_fact + inference（性能影响）。

### 6.9 P3 级细节（清单）
- BoAlloc 不校验 4 KiB 对齐（A650BoArena.cpp:37-39 无 `&4095`；参考 :189），且 AlignUp 到 16 KiB 静默多分配（:47）。
- align_log2 12..24 只校验不实施，实际恒 16 KiB（A650BoArena.cpp:39、47-52）。
- token=slot+1 不含代际：BO 释放复槽后旧 token 指到新 BO（A650BoArena.cpp:65、101-110）；参考同款 token 机制但靠"有租约不允许释放"兜底（:45 + :302），我方无兜底。
- gFenceSeq++ 回绕：UINT32 无防护（A650Accelerator.cpp:524），回绕后 seq=0 与 `mp>=seq` 比较（A650Cp.cpp:535）恒真、且违反 SubmitReply.fence"非零"契约（A650Abi.h:119 注释）。
- BoCpuUnmap 恒 Success（A650Accelerator.cpp:626-633）：不校验 token 是否匹配（参考 NativeAdrenoUserClient.cpp:604-608 校验并回 Busy）。
- GetMetadata 静默截断（A650BoArena.cpp:295），参考回 BadArgument（:660）。
- mailbox 页 `kIODirectionOutIn` vs 参考 `kIODirectionInOut`（A650Accelerator.cpp:200 vs NativeAdrenoPublish.cpp:257）；只写 magic、不清零其余（参考挂载时 memset，:258-262）。
- clientMemoryForType 容忍 options==NULL（A650Accelerator.cpp:206、221），参考回 BadArgument（NativeAdrenoPublish.cpp:328）。
- gNextQueue 单调递增不回收（A650Accelerator.cpp:330、592），CloseQueue 后 id 不再复用，回绕后可撞存活 id（UINT32，4G 次）。
- CreateQueue 满时回 NoSpace（:599），参考回 NoResources（NativeAdrenoUserClient.cpp:621）——客户端不区分。

## 7. A650Accelerator.cpp（1196 行）职责混杂清单与拆分建议

单文件内混合 9 类职责：

| 职责 | 行 | 参考实现归属 | 拆分建议 |
|---|---|---|---|
| 取证（OpenRecord/方法位图/属性读计数/addon 全局计数） | 30-40、70-90、247-305、348-382、706-736、1170-1182 | NativeAdrenoPublish.cpp 的 diag 结构（:27-104） | 独立 `service/A650Diag.cpp`（或并入 DaguTrace） |
| 隧道协议 | 392-412 | NativeAdrenoPublish.cpp:539-555 | 留在 client 层（薄） |
| 20 方法 dispatch（ABI 核心） | 414-657 | NativeAdrenoUserClient.cpp:443-585（独立 core） | 独立 `A650UserClientCore.cpp`（参考的 NativeAdrenoUserClient） |
| mailbox 页 | 185-211 | NativeAdrenoPublish.cpp:64-78、183-212、338-346 | 独立 mailbox 子模块（页 + poller 线程 + owner） |
| 单客户端准入 | 68、740-780 | NativeAdrenoPublish.cpp:570-711（多槽 mount） | 并入"连接管理"，改多槽 |
| 服务发布（双服务） | 931-1194 | NativeAdrenoPublish.cpp:736-752（单服务，10 行） | 拆 `A650Publish.cpp`；诊断探针移出 |
| IOAcceleratorES 元类 staging/personality/addInstance/通知探针 | 964-1120 | 无（参考直接继承编译期绑定） | 留在 AGXAccelerator.cpp 或独立 `AGXAcceleratorStage.cpp` |
| 内核自测（SelfTestSubmitPath） | 805-929 | 板级 GpuProbe.cpp | 移入 diag/自测模块（kernel 侧，非 service） |
| 队列记账（全局 8 槽） | 329-330、586-609 | NativeAdrenoUserClient.cpp:612-635（每客户端） | 并入 user client core（每客户端） |

冗余/死代码：
- NotePropertyRead 在两 TU 重复（A650Accelerator.cpp:706-736 vs AGXAccelerator.cpp:71-82）；匹配探针循环重复（A650Accelerator.cpp:1077-1104 vs AGXAccelerator.cpp:120-142）——两处漂移风险。
- 文档漂移：A650Accelerator.h:11 仍写"第 2 步再实现 16 个方法"（现 20 方法）；:25-28 写自测"空 IB（只有 fence 包）"（实际是 CP_MEM_WRITE IB，A650Accelerator.cpp:810-882）。
- `kMaxManifestLegacy`（A650Abi.h:27）、`SubmitAccessLegacy`、`kManifestFlagKnownMask` 等仅用于 19 号方法，未实现亦未宣告，属"为日后对齐保留"的规格性代码，非缺陷。
- 主机构建路径（gHostPublished 等，:791-793、1188-1192）与 gpu_host_tests.cpp:218 配套，非死代码。

## 8. 硬件契约风险（逐条）

| # | 操作 | 风险 | 证据 |
|---|---|---|---|
| 1 | 每 BO 强制 IOMallocContiguous（忽略 contiguous=0） | 与 A650/SMMU 实际需求相悖：SMMU 页表逐页翻译，无需物理连续；大 BO 分配失败率随碎片化急剧上升（Turnip 明确发 contiguous=0） | A650BoArena.cpp:36、52 |
| 2 | 轮询代替中断：Submit/WaitFence 全部 IODelay 忙等 | 渲染线程在内核忙转 100 ms 级/帧，功耗与调度灾难；无 IRQ 退休意味着 fence 通知延迟上限 = 轮询周期 | A650Cp.cpp:90-91、430、539、558；A650KernelIo.cpp:49-52 |
| 3 | 忽略 writeback/shareability/permissions（单一叶子） | UBWC/写回一致性契约未兑现：客户端要求 writeback=1 的 BO 按非缓存处理 → 语义偏离官方 ABI 字段定义 | A650BoArena.cpp:149-151 |
| 4 | 宣告 OwnedCoherent 但交付非缓存 | CPU 侧缓存一致性性能契约未兑现（功能可用） | A650Accelerator.cpp:1141 vs A650BoArena.cpp:59 |
| 5 | gmem_base=0、uche_trap_base=0、ubwc_version=0、ubwc_swizzle=0 | 客户端按 A650 真实 UCHE GMEM 窗口/UBWC 配置推导渲染路径的输入缺失；0 值是否被当作"未启用 GMEM"取决于 Turnip 对字段的消费（tu_knl_darwin.cc:2626-2629 只用前三字段——已核对注释，但 gmem_base 是否被桥接层单独使用未确认） | A650Accelerator.cpp:1151-1163（code_fact）；消费面未确认 |
| 6 | CP_EVENT_WRITE 带 kEventIrq 位但无 GIC 接线 | CP_IRQ 状态位只累积、无消费者（超时路径顺带 W1C 清掉）；若未来接中断，历史位语义混乱 | A650Cp.cpp:622、466-467 |
| 7 | Timestamp 直读 0x980/0x981 寄存器 | AHB 挂死时 CPU 卡死风险由注释自述规避（单次读）；无 Timer 抽象（参考 NativeAdrenoTimer 挂接、可回 Unsupported） | A650Cp.cpp:571-581 |

## 9. missing_nodes（方向③：本模块缺失的系统节点）

1. **mailbox 轮询线程**（nativeAdrenoMailboxPoller 等价物 + owner 绑定 + dmb 协议）——沙箱无 selector 场景的生存通道。
2. **多客户端连接槽 + 每客户端 VA 窗口 + 每客户端队列区间**（参考 mount/setScope/kClientWindows）——并发多进程 Metal 渲染的前提。
3. **每客户端句柄表（BO 归属）**——句柄隔离 + 每客户端资源回收（releaseAll/dropViews）。
4. **CPU 映射租约 + 强制拆视图**（mapping_leases、dropViews/removeMappingForDescriptor）——pmap_assert_free 防护。
5. **fault/suspend 计数器挂接点**（IRQ 模块 → Status；无挂接回 Unsupported）——上下文丢失检测。
6. **共享状态页（方法 21 / 'STAT' type）**——客户端已支持（tu_knl_darwin.cc:318-335），降低等待延迟与锁竞争。
7. **显示交接节点**：open type 0x4148、方法 0x7000-0x7003、scanout 内存 type 0x5343、export 0x7100——display/GOP 集成依赖。
8. **进度打点协议节点**：0x4147<value> 计数+拒绝 + 文本流解码（0x7fff/0xC000/0x80xx）——插件遥测与无连接崩溃取证。
9. **BoImport（钉调用者页）**——IOSurface 零拷贝/外部内存。
10. **SubmitManifest/GetSurfaceGen（+StatusPage）**——客户端侧能力已存在，kernel 侧节点缺失。
11. **沙箱裁决自查节点**（mac_iokit_check_open + io_filter_resolver 记录 + per-client grant）——取代现进程名属性白名单（含其可写提权面）。

## 10. 证据表（抽样，全部 code_fact 除非注明）

| 事实 | 位置 |
|---|---|
| 隧道 magic 'NTNL'、probe 0xffffffff 返回 Success | A650Accelerator.cpp:400-406 |
| mailbox 页只写 magic，无 poller | A650Accelerator.cpp:191-211 |
| 参考 poller 循环与响应协议 | NativeAdrenoPublish.cpp:183-212 |
| 官方 mailbox 契约（3 s 超时） | NativeAdrenoUserTest.h:55-71 |
| 外来 type 接受为完整客户端 | A650Accelerator.cpp:163-166 |
| 参考拒绝外来 type / 打点 | NativeAdrenoPublish.cpp:667-673、577-623 |
| 单客户端门（仅 0x4147） | A650Accelerator.cpp:766-776 |
| 参考 4 槽 + 窗口 + 队列区间 | NativeAdrenoPublish.cpp:112-114、223-274 |
| 客户端单槽假设 | tu_knl_darwin.cc:42-43 |
| 客户端 open 失败 → INITIALIZATION_FAILED | tu_knl_darwin.cc:196-197 |
| Submit 非 Busy 错误 → device lost | tu_knl_darwin.cc:628-629 |
| 同步 Submit（WaitFence(seq)） | A650Cp.cpp:641 |
| 100 ms 轮询上限 | A650Cp.cpp:90-91 |
| ring 无空间检查直接写 | A650Cp.cpp:412-413 |
| WaitFenceTimeout 单位混用 | A650Cp.cpp:554-558 |
| BoMap 越界索引 | A650BoArena.cpp:135（对照防御写法 :121-122） |
| BoFree 无租约检查直接释放 | A650BoArena.cpp:188-212 |
| 参考 freeBo 租约 → Busy | NativeAdrenoUserClient.cpp:302 |
| 参考 dropViews 强制拆映射 | NativeAdrenoPublish.cpp:277-290 |
| 属性丢弃（writeback/shareability/permissions） | A650BoArena.cpp:133、149-151 |
| 物理连续强制 + 16 KiB 对齐 | A650BoArena.cpp:36、47-52 |
| Query flags 只宣告 OwnedCoherent | A650Accelerator.cpp:1141 |
| 16/19/20 → Unsupported | A650Accelerator.cpp:650-656 |
| 客户端 gating：import/manifest/surfacegen 依 flags | tu_knl_darwin.cc:430-431、487、570-572 |
| Status 恒 0 | A650Cp.cpp:583-589 |
| 客户端 Unsupported=无计数器 | tu_knl_darwin.cc:2480-2481 |
| 内核补丁：进程名清单放行 + set-properties 放行 | xnu-work IOUserClient.cpp:4339-4346、4390、4550-4559、4092-4096 |
| 参考自查两道门并记录 | NativeAdrenoPublish.cpp:645-652 |
| msm 异步提交 + IRQ 退休 | adreno.c:633；adreno_ringbuffer.c:618-800 |
| msm a6xx CCU 事件 24/25 | adreno_a6xx.c:2426-2438 |
| msm 睡眠等待 + fault 上报 | adreno.c:3641-3675 |
| msm allocspace 先保证空间 | adreno_ringbuffer.c:618-620 |
| 无锁（service 目录 grep 0 命中 IOLock） | 本审计实测 |
| 参考每次调用持 g.lock | NativeAdrenoPublish.cpp:435-451 |
| 冗余：NotePropertyRead 双份 | A650Accelerator.cpp:706-736 vs AGXAccelerator.cpp:71-82 |
| 文档漂移 | A650Accelerator.h:11、25-28 |
