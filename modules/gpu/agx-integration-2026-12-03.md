# AGX 接入清单 — iPadOS 17.7.11 (21H461) / SM8250 / Adreno 650

只读调研，未改任何代码。路径缩写：
`P`=`refs/other/SM8250_UniXNU-tb371fc/drivers/Adreno650/NativeAdrenoPublish.cpp`，`ABI`=同目录 `NativeAdrenoABI.h`，
`A`=`drivers/AdrenoMetal/NativeAdrenoAccelerator.cpp`，`B`=`drivers/AdrenoMetal/OriginalAcceleratorABI.h`，`M`=`drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm`，
`G`=`package/Tb371fcGpu/GpuProbe.cpp`，`X`=`UniXNU-dagu/out/feeds/xnu-b7545ced/iokit`，`O`=`package/Gpu/service/A650Accelerator.cpp`

## 0 结论

1. 参考实现的路由在本 OS build 的同类机上**跑通过**：加速器是真 `IOAcceleratorES` 子类 + `MetalPluginName` → 插件 bundle → `initWithAcceleratorPort:`（`A:2-8`、`G:1207-1229`）。
2. 它**没有**实现 Apple 的 AGX/IOGPU ioctl ABI，用户态是自带 Metal 驱动（metal2vulkan→Turnip）。所以拿到图形栈 = 内核侧发对服务 + 自带插件，两者缺一不可。
3. 我们现在发布的是 plain `IOService`（`O:246,254`），只满足"自有 ABI 能被 IOConnectCallStructMethod 打开"，图形栈看不见。`setProperty("IOClass",…)`（`O:433`）无效——registry 的 IOClass 由 metaclass 决定，不是属性。

## 1 必须做（依赖序）

**D1 定目标身份。** 我们镜像只有 iPad7,1/7,2 的 A10/G9G userland，`IOGPUFamily 93.40.4` 在其中（`_work/modules/gpu/agx-abi.md` §1）。D2 的三个符号地址必须从**这个** kernelcache 提（本机只有 6.4 GB ipsw，未解压 → 未确认）。**先做，阻塞 D2。**

**D2 让服务真的继承 `IOAcceleratorES`。** 它没有纯虚函数可填：136 字节空壳（`B:8-11`，`static_assert(sizeof(IOService)==136)`）。要做的只有三件：
- 自声明该类（照 `B:8-11`）+ `OSDefineMetaClassAndStructors(AGXAccelerator,IOAcceleratorES)`（`A:25`）；
- 把三个 import 重绑到 kernelcache 实测地址（constructor/destructor/metaclass）——alioth 记录 `0xfffffff004bd3b20 / …b64 / 0xfffffff006aeb688`，**对本机未验证**；
- `__mod_init_func` 剥离 + 初始化器全局化，等 IOGPUFamily 加载后再跑（`G:1219`、`A:5-7`）。

**D3 发布前装载 IOGPUFamily 并校验 metaclass。** `OSKextLoadKextWithIdentifier("com.apple.iokit.IOGPUFamily")`（`G:1207`）→ `OSMetaClass::getMetaClassWithName("IOAcceleratorES")` 且 `getClassSize()==136`（`G:1212-1216`）→ `preModLoad`/`postModLoad` 包住静态初始化器，再校验 `instance_size==136`（`G:1219-1224`）。不写死地址就只会注册失败。

**D4 注册三个属性。** `MetalPluginName="NativeAdrenoMetal"`、`MetalPluginClassName="NativeAdrenoMetalDevice"`（`G:1227,1229`）。值是 `/System/Library/Extensions/<MetalPluginName>.bundle` 的 bundle 名（`A:3`、`M:2`）。这是 Apple 私有约定，只能从参考实现/插件二进制推。公开部分只有 `registerService()`——参考的裸发布函数一个属性都不设（`P:740-751`），属性是 board 代码加的。

**D5 沙箱放行（唯一必须改 XNU 的地方）。** 命名只是必要条件：`P:10-13` 明说连接类故意叫 `AGXDeviceUserClient` 是因为用 Metal 的进程 profile 只放行这个名字；但真机 diag 里两道闸都返回拒绝，靠 `patches/xnu/native-adreno-sandbox-grant.patch` 认可 client 属性 `NativeSandboxGrant`（`P:677-684`）。XNU 侧三道闸：`kIOUserClientEntitlementsKey`（设 `kOSBooleanFalse` 即无条件放行，`X:Kernel/IOUserClient.cpp:4493-4500`）→ `mac_iokit_check_open`（`4515-4520`，MACF/Sandbox kext 提供）→ `io_filter_resolver`（`4522-4540`）。**我们 `patches/xnu/series` 没有这条补丁。**
免补丁旁路：override `filterForTask()` 返非 0 policy（`4523-4527` 只在 `!filterPolicy` 时才调 resolver）。⚠未验证，且该 policy 之后会被 `io_filter_applier` 用于方法过滤（`4950/5072/5186`），值选错连方法一起拒。建议先照参考打补丁。
参考实现**不依赖任何 `com.apple.private.*`**：哪些进程能跑插件是插件自己的 allow-list（`P:676-678`）。

**D6 插件 bundle 落盘。** 走 addon mount 写进 `/System/Library/Extensions`（`M:2`、`G:1196-1198` 注释）。bundle 的 principal class 存活性决定成败：默认实现返回 nil 即"保持原软渲染"，不崩（`M:2-8`）。

**D7 插件本体。** `@interface … : _MTLDevice` + `-initWithAcceleratorPort:(unsigned)`（`M:39-41`），内部 metal2vulkan→Turnip（`M:5-8`）。这是全部工作量的大头（`NativeBridgeMetalFrontend.mm` 195 KB + Rust bridge + Turnip patch 序列）。

## 2 user client 必须实现的方法

参考只 override 4 个（`P:175-179`）：`clientClose` / `free` / `clientMemoryForType` / `externalMethod`。**没有** override `initWithTask`（直接调基类，`P:625-627`），**没有** `registerNotificationPort`。

| 方法 | 缺了会怎样 |
|---|---|
| `initWithTask`（必须调基类链） | 基类做 `reserve()` 分配 ExpansionData（`X:1618-1660`）；跳过则后续 IPC 用未分配的 `reserved` |
| `clientMemoryForType` | 默认返 `kIOReturnUnsupported`（`X:2001-2006`），`IOConnectMapMemory64` 直接失败，userland 拿不到 BO/scanout。返回的 descriptor 必须**按 token 缓存复用**：`IOConnectUnmapMemory64` 会再问一次并按同一 descriptor 反查，每次新建 descriptor 会让 unmap 变空操作 → 用户 PTE 活过 `BoFree` → `pmap_assert_free` panic（`P:155-163` 实测踩过） |
| `clientClose` | `is_io_service_close` **忽略返回值**（`X:4577-4586`），默认实现只返 Unsupported（`X:1958-1961`）不 `terminate()` → client 不销毁、`free()` 不跑、连接槽/BO 全泄漏。我们已做（`O:79-84`） |
| `free` | core 不删；`P:152` 注释要求并发调用看到 `live_=false` 而不是已释放内存 |
| `externalMethod` | 用 `IOExternalMethodDispatch` 表（`P:563-565`），未知 selector 必须拒并记账（`P:556-561`） |
| `registerNotificationPort`/`clientDied` | 参考不需要；要 fence 异步通知才加 |

## 3 `IOAcceleratorES` / `IOAccelerator` 到底在不在

**XNU 里都不存在。** `find out/feeds/xnu-b7545ced -iname "*accel*"` 为空；XNU 只有 IOService/IOUserClient。二者来自闭源 `com.apple.iokit.IOGPUFamily`（我们 kernelcache 里有 93.40.4）。

结论：**要继承 `IOAcceleratorES`**（否则 `IOServiceMatching("IOAcceleratorES")` 不中——匹配走类名+超类链），但**不需要实现任何虚函数**，它只是血缘标签。别去实现 `IOGPU`：那有 47 个槽（`B:26-73`，slot 168–214，`static_assert(sizeof(IOGPU)==736)`），参考实现完全没碰。

## 4 与 16 方法 ABI 的关系

参考 ABI 自称"不是 Metal、IOKit 或 Turnip ABI，也不是 ioctl"（`ABI:9-13`），16 方法 + open type `0x4147`（`ABI:15-32`、`P:46`）。**没有 Apple ABI 兼容层**：全树只有 `NativeIOGPUProviderProbe.cpp` 提到 IOGPU 名字，而它自述是"未公开 ABI 探测仪"，required 调用一律 `noreturn`、不伪造成功（`NativeIOGPUProviderProbe.cpp:1-9`）。所以 userland 必须由自带插件配合——Metal 只负责"发现并调用插件"，之后所有调用都走插件。

**好消息**：我们的 `A650Abi.h` 与 `ABI:15-32` 逐字段同形（version 2、16 方法、0x4147，`O` 侧 `A650Abi.h:16-45`）。参考的插件理论上能直接对我们的内核驱动跑 → D7 可以整包移植，不必重写前端。

## 5 两方案对比

| | A 原生 AGX/IOGPU ABI | B 自带插件 + 自有 ABI（参考路线） |
|---|---|---|
| 要做 | 逆向 `IOGPUDeviceUserClient` 全部 selector + `IOGPUNewResourceArgs` 等结构（`agx-abi.md` §3、§6 均标 ⚠️ 未做），实现 47 槽 provider | D1–D6 + 移植现成插件（D7） |
| 真机证据 | **无**（无人做过，且 Apple 侧 AGX kext 不会在无 Apple GPU 时加载） | 有：同 OS build 上 `IOGPUFamily loaded, class size 136`，backboardd 依次 open type 1 / 0x4147 / 0x4148，slot 0 peak 650 MiB（`UniXNU/docs/zh/devices/alioth-bangbang0822.md:521,549`） |
| 风险 | 极高，且失败点无法定位 | 中：已知 SIGBUS 崩溃闭环发生在插件内（同上文档） |
| 可验证性 | 差 | 好 |

**先做 B。** 第一个可见里程碑不需要插件：做完 D2+D3+D4 后挂 `copyProperty` 钩子计 `MetalPluginName` 读取次数（参考就靠这个，`P:711-714`），能测到"系统真有进程来看我们的服务"——这是图形栈介入的最早信号。

## 6 明确不需要做

- `IOAccelerator.h` / `IOAccelerator` 类：XNU 没有，别自己造，别移植。
- `IOGPU` 47 槽与 `IOGPUDeviceUserClient` 那套 ioctl：只有走 A 才要。
- 给 backboardd 等进程加 `com.apple.private.*` entitlement：参考没用到（`P:676-678`）。
- 改我们的 16 方法 ABI：与参考同形，保持不动即可对接现成插件。
- `setProperty("IOClass",…)`（`O:433`）：无效，删。
- 多客户端槽位 / VA 窗口（`P:112-113`，4 客户端）、mailbox 与 scanout 内存类型（`P:51-52,68`）、导出/报警 telemetry：都是"跑起来之后"的工程，不是接入前提。

## 7 未确认

1. 21H461 上 `IOAcceleratorES` 三个符号地址（未解压 kernelcache）。
2. `filterForTask` 免补丁旁路是否可行（§1 D5）。
3. `MetalPluginClassName` 是否必需（若 bundle 自带 `NSPrincipalClass` 可能可省）。
4. **矛盾证据**：`UniXNU/docs/zh/devices/d1x.md:381` 记"iOS 17.7 忽略带 MetalPluginName 的 IOAcceleratorES 服务，backboardd 打开即关、插件从不加载"（Exynos9825/17.7），与 alioth 同 OS 正结果冲突。最可能差异是"是否真为 IOAcceleratorES 子类 + 是否 load 了 IOGPUFamily"，**未确认**；D3 的类名/metaclass 校验就是为排除它。
