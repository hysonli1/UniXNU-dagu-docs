# AGX / IOGPU ABI 静态事实（2026-12-01）

来源：iPadOS 17.7.11 (21H461) IPSW：
`/Users/lihaisong/Desktop/data/ipsw/iPad_Pro_HFR_17.7.11_21H461_Restore.ipsw`
（内核 `kernelcache.release.ipad7`，使用 `ipsw` 解压 + `strings` 静态提取）。
不使用旧 framework 代码。

## 1. 镜像与 kext 身份（✅）

| 项 | 值 |
|---|---|
| IPSW | iPad_Pro_HFR_17.7.11_21H461_Restore.ipsw（6.4 GB） |
| BuildManifest 设备 | `iPad7,1/7,2/7,3/7,4`（DeviceClass j120ap/j121ap/j207ap/j208ap），即 **iPad 7（A10 / G9G）**，不是 iPad Pro A12X/A12Z |
| OS 版本 | `ProductVersion=17.7.11`，`ProductBuildVersion=21H461` |
| kernelcache | `kernelcache.release.ipad7`（15 MB im4p → 44 MB decompressed） |
| `com.apple.iokit.IOGPUFamily` | 93.40.4 |
| `com.apple.AGXG9G` | 282.14（A10 / G9G） |
| `com.apple.iokit.IOMobileGraphicsFamily` | 343.0.0 |
| `com.apple.AGXFirmwareKextRTBuddy` | 存在 |
| `com.apple.AGXFirmwareKextG9GRTBuddy` | 存在 |

注意：BuildManifest 明确这是 **iPad 7（A10/G9G）** 的恢复镜像，
`kernelcache.release.ipad7` 与设备一致。AGX 的 IOClass/IONameMatch/MetalPluginName
是 GPU 家族相关的，但**同一台设备/同一 OS 构建**内是自洽的；
IOGPUFamily 的 ABI 与 GPU 家族无关，本文件先固化通用部分。
之前“必须 A12X/A12Z”的要求是错误假设（把文件名当成了 iPad Pro），已撤回。

## 2. AGX 驱动 personality（✅，A10 值）

来自 `com.apple.AGXG9G` 的 `IOKitPersonalities`：

```
AGXG9G_A0:
  CFBundleIdentifier = com.apple.AGXG9G
  IOClass            = AGXAcceleratorG9G_A0
  IOProviderClass    = AppleARMIODevice
  IONameMatch        = ["gpu,t8011"]
  IOMatchCategory    = IOAcceleratorES
  IOSourceVersion    = 282.14
  MetalPluginName    = AGXMetalA10
  IOGLESBundleName   = AppleMetalGLRenderer
```

依赖库：`com.apple.kpi.*`、`com.apple.iokit.IOGPUFamily`、
`com.apple.iokit.IOSurface`、`com.apple.driver.AppleARMPlatform`、
`com.apple.driver.RTBuddy`、`com.apple.kec.Libm` 等。

## 3. IOGPUFamily 类与 ABI 面（✅ 类名/方法名）

静态字符串确认的类：

```
IOGPUDevice
IOGPUDeviceUserClient
IOGPUDeviceShmem
IOGPUWorkQueue
IOGPUIOCommandQueue
IOGPUIOCommandBuffer
IOGPUFenceMachine
IOGPUResource
IOGPUResidentMemorySet
IOGPUClientSharedMachine
IOGPUObject
```

`IOGPUDeviceUserClient` 的外部方法名（字符串表，选择子编号待反汇编）：

```
s_new_command_queue
s_delete_command_queue
s_new_resource
s_async_signal_mtlLateEvalevent
s_query_mtlLateEvalevent
s_submit_command_buffers
s_create_vniodesc
s_create_io_command_queue
s_destroy_io_command_queue
s_set_io_notification_queue
s_submit_io_commands
s_create_io_command_buffer
s_destroy_io_command_buffer
s_try_cancel_io_command_buffer
s_perform_io
s_io_command_buffer_complete
s_io_command_buffer_barrier_complete
```

`IOGPUDevice` 的入口（字符串）：

```
IOGPUDevice::create_notificationqueue(uint32_t, uint32_t, sIOGPUDeviceNotificationQueueData *)
IOGPUDevice::new_resource(IOGPUNewResourceArgs *, IOGPUNewResourceReturnData *, IOByteCount, uint32_t *)
IOGPUIOCommandQueue::createIOCommandBuffer(uint64_t *, uint64_t *)
IOGPUIOCommandQueue::destroyIOCommandBuffer(uint32_t)
IOGPUIOCommandQueue::performIO()
```

## 4. 命令/事件 ABI（✅ 名称，结构待反汇编）

字符串确认的内核命令枚举：

```
kIOGPUIOCommandDescriptorTypeIO
kIOGPUIOCommandDescriptorTypeBarrier
kIOGPUIOCommandDescriptorTypeSignalEvent
kIOGPUKernelCommandWaitSharedEvent
kIOGPUKernelCommandSignalSharedEvent
kIOGPUKernelCommandCollectTimeStamp
kIOGPUKernelCommandDebugLog
kIOGPUKernelCommandPurgeResources
kIOGPUKernelCommandResponsibleTaskIDs
kIOGPUKernelCommandSetProtectionOptions
```

相关参数结构名（字符串）：

```
sIOGPUIOKernelArgs
sIOGPUIOKernelCommand
sIOGPUIOKernelCommandBarrierArgs
sIOGPUIOKernelCommandSignalOrWaitEventArgs
sIOGPUKernelCommand
sIOGPUKernelCommandCollectTimeStampArgs
sIOGPUKernelCommandDebugLogArgs
sIOGPUKernelCommandPurgeResourcesArgs
sIOGPUKernelCommandResponsibleTaskIDArgs
sIOGPUKernelCommandSetProtectionOptionsArgs
IOGPUNewResourceArgs
IOGPUNewResourceReturnData
sIOGPUDeviceNotificationQueueData
IOGPUIOCommandListHead
IOGPUDeviceShmem
```

ABI 行为（字符串）：

- 共享事件：signal/wait 需要 event port name / object；
- fence：`IOGPUFenceMachine` 负责 fence 创建/阻塞检测；
- 资源：`IOGPUResource`/`IOGPUResidentMemorySet` 负责分配/驻留/淘汰；
- 用户态编译服务：`/System/Library/Frameworks/Metal.framework/XPCServices/MTLCompilerService.xpc`。

## 5. 对 M6 的静态结论

1. Metal 侧通过 **`MetalPluginName`** 等 IORegistry 属性找到 GPU 插件；
2. 内核侧需要提供 **IOGPUDevice + IOGPUDeviceUserClient** 这一整套 ABI；
3. AGXAccelerator 的 `IONameMatch`/`IOClass`/`MetalPluginName` 是 **GPU 家族相关** 的，
   当前 IPSW 只给了 A10/G9G 的值；
4. IOGPUFamily 的类名、userclient 方法名、命令枚举是 **家族无关** 的，可作为
   Adreno 上实现“Metal 兼容 IOGPU 服务”的静态契约。

## 6. 待静态补齐

| 项 | 状态 | 缺什么 |
|---|---|---|
| A650 目标用户态的 AGX personality（IOClass/IONameMatch/MetalPluginName） | ⚠️ | 当前 IPSW 是 iPad7/A10；是否改用 A12X/A12Z 身份取决于设备实际运行的 iPadOS 用户态镜像，需先确认用户态来源 |
| IOGPUDeviceUserClient 外部方法选择子编号 | ⚠️ | 需要从 Mach-O `IOExternalMethodDispatch` 表反汇编 |
| `IOGPUNewResourceArgs` 等结构布局 | ⚠️ | Mach-O 类型信息/反汇编 |
| Metal 用户态查找插件的完整路径 | ⚠️ | Metal framework 二进制静态分析（非本 IPSW） |
