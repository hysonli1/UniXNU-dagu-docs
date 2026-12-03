# 参考项目 vs 我们：从 user client 连通到 vkCreateDevice 之间的逐项对照

只读审计，未改任何仓库、未构建。参考 = `refs/other/SM8250_UniXNU-tb371fc`（下称 **REF**）；
我们 = `unixnu-dagu`（下称 **OUR**，驱动 `UniXNU-dagu/package/Gpu/`）。
Turnip/ash/floor 侧结论与 `mesa-enum.md`、`driver-evidence.md` 交叉引用，不重复。

## 0. 先说三条前提（代码事实，决定本文怎么读）

- F1 **观测到的那段 trace 是"枚举成功"**：`Query → GetDeviceInfo → SetPriority → GetTimestamp×2 → clientClose`
  正是 `dw_open_connection`（`mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc:265-341`）+ `tu_knl_darwin_load`
  的尾部（`:2662-2671` 的两次 GetTimestamp 只在 `tu_physical_device_init` 返回 SUCCESS 后才执行，`:2679` 关闭，`:2686-2687` 入链返回 SUCCESS）。
- F2 **`vkCreateDevice` 必然产生第二次 open**：`darwin_device_init` `tu_knl_darwin.cc:2345-2353` 第一件事就是 `dw_open_connection`。
  所以"没有第二次 open" ⟺ `vkCreateDevice` 从未被调用（与 `mesa-enum.md` §1 一致）。
- F3 因此，任何"REF 做了、我们没做"的差异，只有在**枚举之前**或**枚举→`Device::new` 之间**生效的，才可能解释当前阻塞；
  其余差异（UBWC/GMEM 等）属于"过了这一关之后才会炸"的坑。下面表格里逐项标注。

## 1. service 属性对照表（`AGXAccelerator` 实例上的全部属性）

| 属性 | REF（设置处） | OUR（设置处） | 差异影响 |
|---|---|---|---|
| MetalPluginName | `"NativeAdrenoMetal"` `GpuProbe.cpp:1227` | 有 `A650Accelerator.cpp:716`、`:746`、`AGXAccelerator.cpp:109` | 一致 |
| MetalPluginClassName | `"NativeAdrenoMetalDevice"` `GpuProbe.cpp:1229` | 有 `A650Accelerator.cpp:717`、`:747`、`AGXAccelerator.cpp:110` | 一致 |
| NativeSandboxGrantProcess | `"backboardd,iconservicesagent,Preferences,MobileSlideShow"` `GpuProbe.cpp:1228` | 有 `A650Accelerator.cpp:748-749`、`AGXAccelerator.cpp:111-112` | 一致（这是 XNU `zzw` 补丁读的那条，见 §4） |
| **NativeTurnipDebug** | `"sysmem,nocb"`（boot-arg `tb371fc-turnip-debug`/`tb371fc-tu=1..12` 覆盖）`GpuProbe.cpp:1235-1256` | **无** | REF 插件 `applyBoardTurnipDebug()` 读它→`setenv("TU_DEBUG",…)`（REF `drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm:238-268`）。我们的插件**根本没有这个读取函数**（全仓无 `NativeTurnipDebug`），TU_DEBUG 只来自 `/private/var/ngpu/tu_debug` 与 boot-arg `tu-debug=`（OUR `NativeAdrenoMetalPlugin.mm:337-362`），且**没有 `nocb` 默认值**（REF 插件在 `:280-281` 有 `setenv("TU_DEBUG","nocb",0)`）。⇒ A650（无 concurrent binning）在我们这边会走 Turnip autotune 的 GMEM/binning 路径。**只影响建出设备之后的渲染模式，不解释 F2。**注意：只加内核属性无效，还得插件侧有读取代码。 |
| **NativeMetalWithhold** | `"apple-families"`（boot-arg `tb371fc-metal-withhold`）`GpuProbe.cpp:1263-1266` | **无** | REF 插件把它写成 `NMB_WITHHOLD`（`NativeAdrenoMetalPlugin.mm:255-261`）。缺它对 device 创建无影响（前端能力位），同样不解释 F2。 |
| NativeTurnipTrace | 未设 | 未设 | — |
| AGXAccelerator(=true) | 未设 | 有 `A650Accelerator.cpp:713`、`:750`、`AGXAccelerator.cpp:113` | 我们多设，无副作用 |
| （普通 IOService 上）NativeAdrenoAbiVersion/InputBits/OutputBits/IOClass | REF 不设（其服务只 `setName`，`NativeAdrenoPublish.cpp:749-750`） | 有 `A650Accelerator.cpp:709-712` | 只影响 `NativeAdrenoGpu` 这个普通服务的观测，插件走的是 accelerator |
| 属性设置时机 | **先 setProperty 再 attach/registerService**（`GpuProbe.cpp:1227-1229,1256,1266` → `:1268-1269`），`AGXAccelerator` 类里**没有 start() 覆写**（`drivers/AdrenoMetal/NativeAdrenoAccelerator.cpp:16-49`） | 两处都设：`start()` 里（`AGXAccelerator.cpp:108-113`）+ 发布时（`A650Accelerator.cpp:746-750`）；`:108` `setName` 会覆盖实例名 | 非阻塞，但启动期有窗口：`:751` 之后才 `registerService`，`start()` 里又重设一遍，属冗余 |

**结论（属性维度）**：除 `NativeTurnipDebug`/`NativeMetalWithhold` 外属性集合等价；这两条**不是**当前阻塞的原因（都不在 create 之前的判定链上）。

## 2. DeviceInfo（方法 15，64 B）逐字段对照

REF 的常量：`GpuProbe.cpp:1047-1048`（注释 `:1041-1046`）。OUR：`A650Accelerator.cpp:911-928`。消费点：`tu_knl_darwin.cc:2595-2630`。

| 字段 | REF | OUR | 谁消费（我们的 turnip） | 差异会不会挡在 create 之前 |
|---|---|---|---|---|
| chip_id | `0x06050002` | `0x060500ff` | `tu_knl_darwin.cc:2595-2602` 算 `gpu_id`；`tu_device.cc:1678` `fd_dev_name()` 查表；`:1687` `fd_dev_info()` | **不会**（事实：真机日志里 `tu_physical_device_init` 已通过，否则不会有两次 GetTimestamp）。两者 `gpu_id` 都算成 650（bits[15:8]=0）。REF 注释称"Turnip 由它得到 650" |
| gmem_bytes | `0x120000`（1 MiB+128 KiB） | `0x80000`（512 KiB） | `:2603` → `tu_device.cc:1720-1723` `fd6_calc_gmem_cache_offsets`；**无断言**，`fd6_gmem_cache.h:100-118` 是纯算术：给太小会下溢（`gmem->vpc_attr_buf_offset = gmemsize - size*num_ccu`） | 不会挡 create，但会让 GMEM pass 地址错乱（过了这关也必炸） |
| gmem_base | 0（`gmem16m=1` 时 0x1000000，`GpuProbe.cpp:1071`） | 0 | `:2604` | 一致 |
| uche_trap_base | `0x1fffffffff000` | **0** | `:2605` → hw_init 写 UCHE_TRAP | 不影响 create（用于 trap 诊断） |
| va_start | `0x20000000` | `0x70000000`（`A650BoArena.h:32`） | `:2607-2609`（`has_set_iova`/`va_start`/`va_size`） | 不影响 create（只约束 BO 地址） |
| va_size | `0x60000000`（1.5 GiB；REF 内核实际按 4 个 client 窗口切分，`NativeAdrenoPublish.cpp:112-114`） | `0x8000000`（**128 MiB**，`A650BoArena.h:33`） | 同上；Turnip 直接用 `va_size` 建 sparse VMA | 不影响 create，但 128 MiB 对整台渲染服务器（纹理+ring+staging）太小，会是过了 create 之后第 1 个炸点 |
| highest_bank_bit | 16 | 16 | `:2626`；`tu_device.cc:1803` 只在为 0 时回填 | 一致 |
| ubwc_swizzle | **6**（level2+level3） | **0** | `:2627` `bank_swizzle_levels`（进 UBWC 描述符与 cache UUID `tu_device.cc:1581-1582`） | 不影响 create；swizzle=0 会让 UBWC 寻址错，属渲染期数据损坏 |
| macrotile_mode | **1**（八通道；REF 依据 `RBBM_NC_MODE_CNTL` 复位读到 1） | **0** | `:2628-2630` | 同上，渲染期 |
| ubwc_version | **4** | **0** | **Darwin 后端不读**（只有 kgsl 读：`tu_knl_kgsl.cc:1823-1915`） | 无害（我们注释 `A650Accelerator.cpp:926` 的判断正确） |
| flags | `NativeAdrenoDeviceClientIova` = 1（`NativeAdrenoABI.h:129-132`） | `abi::kDeviceClientIova` = 1（`A650Abi.h:218`、`A650Accelerator.cpp:927`） | `:2607` | 一致 |
| reserved | 0 | 0 | — | — |

## 3. Query.flags 能力位（方法 1）

| 位 | REF | OUR |
|---|---|---|
| HostImport(1) | **宣告**，且**实现了 BoImport**（IOKit 层拦截：`NativeAdrenoPublish.cpp:489-510` → `NativeAdrenoUserClient::importBo` `NativeAdrenoUserClient.cpp:218`） | **不宣告**；方法 16 直接 `kIOReturnUnsupported`（`A650Accelerator.cpp:454-461`） |
| OwnedCoherent(2) | 该版本 ABI 里没有这一位（`NativeAdrenoABI.h:43-45`） | **宣告**（`A650Accelerator.cpp:904`） |
| StatusPage(32) | 无（16 方法 ABI） | 不宣告（`A650Abi.h:73` 只留常量） |
| max_bo_bytes | `1<<28` = 256 MiB（`NativeAdrenoUserClient.cpp:157`） | `1<<kMaxBoShift` = 256 MiB（`A650BoArena.h:31`、`A650Accelerator.cpp:905`）；真机日志 `max_bo=0x10000000` | 一致 |

**判定（重要，纠正一个常见猜测）**：`HostImport` 不是 floor 的前置条件。
- `has_host_import` 只用于开 `VK_EXT_external_memory_host`（`tu_device.cc:332`）和导入地址校验（`:3861`）；
- floor 要求的三类内存属性里 `SHARED_MEMORY = HOST_VISIBLE|HOST_COHERENT|HOST_CACHED`（`metal2vulkan-runtime/src/floor.rs:296-305`），
  而这个带 `HOST_CACHED` 的类型**只有 `has_cached_coherent_memory` 为真才会出现在 turnip 的内存类型表里**（`tu_device.cc:1766-1788`，由 `:2622` 的 `params.flags & OwnedCoherent` 决定）。
  ⇒ 我们宣告 `OwnedCoherent` 才让 floor 的 SHARED/RING 检查能过；REF 走 HostImport 是因为**它那份 turnip 版本的内存类型表不同**（REF 的 `drivers/Adreno650` 是 16 方法老 ABI，没有 OwnedCoherent 概念）。**照抄 REF 的 flags=1 反而更糟。**
- 真正的缺口是方法 16 未实现：既然我们不宣告 HostImport，`EXT_external_memory_host` 不会被宣告，Metal 侧"NoCopy/IOSurface 直接导入"会退化成拷贝——性能问题，不是 create 之前的失败。

## 4. REF 额外的 IOAcceleratorES 机制（我们有没有）

| 机制 | REF | OUR |
|---|---|---|
| **沙箱授予（关键）** | 驱动侧给 client 打 `connection->setProperty("NativeSandboxGrant", kOSBooleanTrue)`（`NativeAdrenoPublish.cpp:679-686`），XNU 打开路径**以它替代沙箱裁决**（`native-adreno-sandbox-grant.patch`）；裁决仍先取一遍并留审计行（`:645-651`） | XNU 侧已有**另一套**：`UniXNU/patches/xnu/zzw-native-adreno-sandbox-grant.patch:11-33` 读**服务**属性 `NativeSandboxGrantProcess` 名单（arch series 已启用：`UniXNU/profiles/arch/arm64/patches/xnu/series:50-51`），名单只有 4 个进程名（`A650Accelerator.cpp:748`）。**驱动侧"client 属性"这条按 REF 做法的补丁仍是草案**（`_work/patches-draft/native-sandbox-grant.patch`，README 自称"未在真机验证"）。⇒ 名单外的进程一律被拒 |
| open type 门 | 只服务 `0x4147`，其它（含原生 IOGPU 的 type 1 + API 高半）干净拒绝并记 `foreign_opens`（`NativeAdrenoPublish.cpp:669-676`） | 任何 type 都放行（`A650Accelerator.cpp:81-84` 只记日志；`:534` 直接建 client） |
| 每进程 VA 窗口/槽位 | 4 个槽、渲染服务器独占 1 GiB、其余各 170 MiB（`NativeAdrenoPublish.cpp:112-114,231-243`） | 无槽位概念，所有 client 共享 `gArena` + 一个 128 MiB 窗口（`A650Accelerator.cpp:53`） |
| mailbox `0xC0DE` | 有，含内核轮询线程 `nativeAdrenoMailboxPoller`（`NativeAdrenoPublish.cpp:56-63`） | 有半成品：`clientMemoryForType` 给一页带 `'MAIL'` 的缓存（`A650Accelerator.cpp:109-129`），**没有轮询线程解析请求** |
| tunnel selector `'NTNL'` | 有（`NativeAdrenoPublish.cpp:540-560`） | 有（`A650Accelerator.cpp:237-249`） |
| StatusPage / GetSurfaceGen / SubmitManifest / Note | REF 版本 ABI 里没有（16 方法） | 我们有方法号与结构（`A650Abi.h:52-53,178-214`），19/20 未实现（`A650Accelerator.cpp:454-461`）；StatusPage 位不宣告 |
| **用户态路径自检（"预热"）** | `ucRound()`：直接用 `newUserClient(kernel_task,…,0x4147)` + `externalMethod` 走一遍 Query/GetDeviceInfo/BoAlloc×2/BoMap×2/BoCpuMap/clientMemoryForType/Submit(CP_MEM_WRITE×3)/WaitFence/GetTimestamp/clientClose，**跑两轮**证明槽位与 IOVA 会回收（`GpuProbe.cpp:1104-1194`） | `SelfTestSubmitPath()`（`A650Accelerator.cpp:568-692`）**绕开 user client**，直接调 `gArena`/`gDevice->Cp()` ⇒ 16/20 条 ioctl 的 ABI 通路本身没有被验证过 |
| 保活/重试 | 无自动重试；靠 `heartbeat` 线程只读诊断（`GpuProbe.cpp:1308-1362`），失败后重试来自新进程重新初始化 | 同（无重试） |

**Metal 在 `physical_devices()` 阶段为什么能拿到设备（REF 的做法，代码事实）**：
1. 加速器在 **GPU 完全起来之后**才发布（`GpuProbe.cpp:1427-1429`：`publish()` 成功 + `selfTest()` 通过后 `metal()`）；
2. 发布前先把它自己的 16 条方法用 `ucRound()` 全走一遍（`:1181-1194`），ABI/IOVA/ring 全部已验证；
3. 渲染服务器的 open 由驱动授予（§4 第一行），不受沙箱影响；
4. `metal()` 里在 `attach()` 之前把属性全部设好，`registerService()` 之后立刻可被 `IOServiceMatching("IOAcceleratorES")` 命中（`GpuProbe.cpp:1227-1269`）。

## 5. 启动时序对照

| 事件 | REF | OUR |
|---|---|---|
| GPU 起来 | `gpuThread`：`IOSleep(5000)` 后按 `tb371fc-gpu=<mode>` 逐级（`GpuProbe.cpp:1395-1396,1400-1425`） | `dagu_gpu_start_run`：Probe→Init→StartGmu→StartEngine（`UniXNU-dagu/package/Gpu/kernel/DaguGpuEntry.cpp:99-115`） |
| 发布加速器 | `publish()`（`:1427`）之后 `metal()`（`:1428`）→ `:1269 registerService()`；**在自检全部通过之后** | `PublishAccelerator` 在 **StartEngine 内部**（`core/GpuDevice.cpp:256`），**在 `SelfTestSubmitPath`（`:260`）之前**，即"ring 还没被验证就先对外可见" |
| 到插件加载的间隔 | 与插件无耦合，属性在发布前定型，插件晚到也不影响 | 真机日志：publish ≈38 s，插件首次 open 134 s / 154 s（`gen/bootlog/boot-ownedcoherent-20261203-1825/untagged-173747/msgbuf.txt:1902-1918,2058-2073`）⇒ **时间差不是问题** |

## 6. Top 3 差异点（按"能不能解释 F2"排序）

### T1（唯一能自洽解释"无第二次 open"的"REF 有 / 我们没有"）—— 驱动授予范围不足
- **事实**：REF 用 client 属性无条件授予（`NativeAdrenoPublish.cpp:679-686`）；我们靠 XNU `zzw` 补丁读服务上的 4 个进程名（`zzw-...patch:11-33`，`A650Accelerator.cpp:748`）。
- **事实**：真机日志里 `IOUC AGXDeviceUserClient failed MACF in process pid 29, mediaserverd` 出现 **5 次**（msgbuf `:2085,2378,2458,2513,2533`），全部是 mediaserverd；即"名单外进程 = 永久拿不到 client"。
- **事实（关键旁证）**：被 MACF 拒的 open 会走完 `newUserClient`/`MakeUserClient` 但**不再有任何 Turnip 侧调用**：mediaserverd 的 `type=0x4147` open 只有 `newUserClient`（msgbuf `:2077`）→ `MakeUserClient`（`:2084`）→ `failed MACF`（`:2085`），**其后没有 Query/GetDeviceInfo/GetTimestamp**（对比被授予的那次 `:2054-2073`）；另 4 次同型拒绝在 `:2378,2458,2513,2533`。即"沙箱拒 = 内核侧看到一次 open + 零个方法调用"。
- **推断（未确认）**：如果报 `Vulkan devices: …INITIALIZATION_FAILED` 的那个进程不在名单里，它的 `tu_knl_darwin_load` 就在 `IOServiceOpen` 失败（`tu_knl_darwin.cc:272-277` → `vk_startup_errorf(INITIALIZATION_FAILED, "IOServiceOpen(%s, 0x%x) failed")`），与"没有第二次 open、没有 CreateQueue、没有 bo alloc"一致。
- **一次真机实验**：把 `A650Accelerator.cpp:748-749` 的名单临时改成 `"backboardd,iconservicesagent,Preferences,MobileSlideShow,mediaserverd"`（或加 `"mediaserverd"` 单独一轮）。判读：`idevicesyslog | grep -e "failed MACF" -e "opened by the grant" -e "device refused"`。
  - 若 `failed MACF` 消失且出现第二次 open / `CreateQueue`（我们 `A650Accelerator.cpp:399` 会打 `CreateQueue -> id=`）⇒ T1 成立。
  - 若仍无第二次 open ⇒ 转 T2/T3。
- **代价**：一行字符串，不动构建脚本。**注意**：这是"放宽沙箱"，只为判别，不要当作最终方案（REF 的最终方案是 client 属性 + XNU 补丁）。

### T2（与"枚举成功"自洽的另一种可能）—— 枚举成功但物理设备过不了 runtime floor
- **事实**：bridge 在 `physical_devices()` 之后先 `physical.check()`，不过就**永不** `Device::new`（`UniXNU/drivers/AdrenoMetal/bridge/NativeMetalBridge.rs:150-176`；floor 定义 `metal2vulkan-runtime/src/floor.rs:20-42,1127-1345`）。
- **事实**：floor 要求 `apiVersion>=1.3`、`swapchain(剔除)`/`robustness2`/`calibrated_timestamps`/`line_rasterization` 四项扩展、REQUIRED 特性、limits、GRAPHICS|COMPUTE 队列族，以及三类内存属性（`floor.rs:296-311`）。
- **我们与 REF 在"喂给 floor 的输入"上的差异**：只有 DeviceInfo（§2）与 Query.flags（§3）。其中 **`calibrated_timestamps` 的开关是我们自己 DeviceInfo 之外唯一由运行时数据决定的**：`tu_knl_darwin.cc:2662-2671` 用两次 GetTimestamp 判定，真机 ticks `0x7d0d9fe5 → 0x7d1bcc6e`（msgbuf `:2070,2073`）非 0 且递增 ⇒ 该扩展已宣告，不是它。
- **推断（未确认）**：剩下最可疑的是 `robustness2`/`line_rasterization`/1.3 版本这些"由 turnip 常量决定、与内核无关"的项——若真缺，REF 也一样缺，所以**优先级低于 T1**。
- **一次真机实验**（不改代码）：在设备上给插件进程加 `SHENG_DIAG=1` 跑一次，抓 `nmb_device_open` 的完整 `device-open refused: …`（`bridge/NativeMetalObjects.rs:188-196`）。看到 `runtime floor: …` ⇒ T2；看到 `Vulkan devices: Vulkan { call: "vkEnumeratePhysicalDevices", … }` ⇒ 真的回到枚举（T3）。

### T3（"REF 有 / 我们没有"且已确认会造成后续必炸）—— DeviceInfo 三件套 + VA 窗口
- **事实**：`ubwc_swizzle 0 vs 6`、`macrotile_mode 0 vs 1`、`gmem_bytes 0x80000 vs 0x120000`、`va_size 128 MiB vs 1.5 GiB`（`A650Accelerator.cpp:913,918-919,923,925` vs `GpuProbe.cpp:1047-1048`），消费点 `tu_knl_darwin.cc:2603,2607-2609,2626-2630`。
- **事实**：这些都不参与 create 之前的任何判定 ⇒ **不能解释 F2**，但它们是"过了 T1/T2 之后立刻会炸"的坑（UBWC 寻址错 → GPU fault；128 MiB 窗口 → 分分钟 OOM）。
- **一次真机实验**（在 T1/T2 有结论后做）：把 `A650Accelerator.cpp:913/919/923/925` 改成 REF 的值（`0x120000` / `0xA0000000`(须与停机窗口一致) / `6` / `1`），`A650BoArena.h:32-33` 的窗口同步放大。判读：第二次 open 后若出现 `BoMap` 失败（`A650Accelerator.cpp:135` 的 `clientMemoryForType … no such BO`、或 `:288` 的 BadArgument）⇒ 窗口没配好；若 GPU fault 消失、画面出块 ⇒ UBWC 值生效。

## 7. 代码事实 / 推断 / 未确认

- **代码事实**：§1/§2/§3/§4/§5 全部 file:line；F1/F2（`tu_knl_darwin.cc:2345-2353,2662-2687`）；`HostImport` 与 floor 的关系（`tu_device.cc:332,1766-1788`、`floor.rs:296-305`）；`ubwc_version` 在 darwin 后端**零消费**（仅 `tu_knl_kgsl.cc:1823-1915`）；日志行号引用来自 `boot-ownedcoherent-20261203-1825`。
- **推断（未确认）**：T1 是当前阻点（证据：mediaserverd 被拒 ×5 + REF 的授予机制 + F2 自洽，但**缺"失败进程名"这一环**）；T2 的 floor 缺项清单；§2 里 UBWC/窗口是后续炸点。
- **未确认**：`Vulkan devices: VK_ERROR_INITIALIZATION_FAILED` 这串文本与本地构建**对不上**（插件二进制里没有 `VK_ERROR_INITIALIZATION_FAILED` 字面量，见 `mesa-enum.md` §3）⇒ 要判定 T1/T2/T3，必须先拿到设备侧完整一行 `device refused: …`（含进程名与完整 Debug 文本）。

## 8. 建议的取证顺序（一次真机、两步）

1. **不改代码**：抓设备侧 `device refused: …` 全文 + 进程名（`SHENG_DIAG=1`；
   或 `idevicesyslog | grep -e "device refused" -e "failed MACF" -e "IOUC"`）。这一步就能把 T1 / T2 二选一。
2. **改一行**（`A650Accelerator.cpp:748-749` 名单加失败进程名）复跑：出现"第二次 open" ⇒ T1 确认；否则按 T2 的 floor 缺项清单继续。
