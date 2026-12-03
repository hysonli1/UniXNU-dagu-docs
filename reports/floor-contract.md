# metal2vulkan runtime floor：补丁之后还剩哪些检查、为什么被拒、如何让细节可见

> 证据等级：`code_fact` = 我读到的源码/语料行；`inference` = 由这些行推出的因果，不是事实；读不到写 **未确认**。
> 引用简写：`[S:路径:行]` = 当前工作树（`UniXNU-dagu/` 为根，`UniXNU/...` 是官方树只读，`.cache/...` 是 pin 的依赖树）；
> `[C:行]` = 真机语料 `boot-fl03-20261204-0410/untagged-2337cdd0/segments/seg-000.txt`（25.3–285.9 s，单文件单调）。
> **本报告不修改 `UniXNU/` 与 `drivers/AdrenoMetal`**；唯一交付的改动是 `_work/patches-proposed/floor-detail-visible.patch`（只作用于构建副本）。

---

## 0. 先钉死三件事（后面所有结论都靠它们）

**0.1 这条消息不是 floor 专有的（`code_fact`）**

`[S:UniXNU/drivers/AdrenoMetal/bridge/NativeMetalBridge.rs:142-177]` 的 `open()` 有两个互不相同的拒绝来源，**都被拼进同一句**：

| 行 | 代码 | 含义 |
|---|---|---|
| `:153-156` | `if let Err(why) = physical.check() { refusals.push(format!("runtime floor: {why:?}")); continue; }` | **floor 拒绝** |
| `:162-173` | `Err(why) => refusals.push(format!("device creation: {why:?}"))` | **`vkCreateDevice` / `Device::new` 失败** |
| `:176` | `Err(format!("no bundled Vulkan device meets the runtime contract: {}", refusals.join("; ")))` | 唯一的汇总句 |

⇒ 「`no bundled Vulkan device meets the runtime contract`」**不能推出 floor 拒绝**。这句话的 49 字符固定前缀（`no bundled Vulkan device meets the runtime contract`）与两种失败都无关，真正区分二者的是 `runtime floor:` / `device creation:` —— 它们在整条消息的**下标 68**（= 第 69 个字符，以单缺项那一份实测串计，§4.3），而 `%.40s` 在**下标 55** 处就断了，碰不到它。

另外两个更早的失败**不会**走到这句（`?` 直接返回），所以它们有各自的文本，都不以 `no bundled` 开头：

- `:147-149` `Instance::without_presentation(...)` → `"Vulkan instance: {e:?}"`
- `:150` `instance.physical_devices()` → `"Vulkan devices: {e:?}"`

**0.2 40 字符截断点在插件，不在别处（`code_fact`）**

`[S:UniXNU/drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm:740-746]`

```
740        if (!device) {
741            gpu->mark(0x68f2);
742            char text[64];
743            snprintf(text, sizeof text, "PUB no device: %.40s", nmb_last_error());
744            streamText(*gpu, text);
745            return nil;
746        }
```

- `:743` 的 `%.40s` = 只取 `nmb_last_error()` 的 **前 40 字符**；`:742` 的 `char text[64]` 是第二道闸（`snprintf` 最多写 63 字符）。
- 前缀 `"PUB no device: "` = 15 字符 ⇒ 落盘 15+40 = **55 字符**。
- 逐字符通道本身的上限是 **63 字符**：`[S:UniXNU/drivers/AdrenoMetal/NativeAdrenoUserTest.h:187-192]`

```
187 static void streamText(Gpu &gpu, const char *text) {
189     gpu.mark(0x7fff);
190     for (unsigned i = 0; i < 63 && text[i]; ++i) gpu.mark(0x7000 | (uint8_t)text[i]);
```

  55 < 63 ⇒ **这一轮 63 的上限没有起作用**，实际卡在 `%.40s`。

**0.3 我自己的解码验证（`code_fact`）**

从 `[C:3339-3852]` 抽出 pid=235 的全部 `type=0x41477xxx` open（56 个），按 `0x7fff` 起行、`0x70cc` 取字符拼接，得到 **55 字符**：

```
'PUB no device: no bundled Vulkan device meets the runti'      # 15 + 40
首字符 239.793350 s，末字符 250.341203 s，Δ=10.548 s ⇒ ≈192 ms/字符
```

⇒ 与 `%.40s` + 63 上限的预测**逐字对齐**（`"no bundled Vulkan device meets the runti"` 正好 40 字符）。语料里 `0x7fff` 共 21 次 = 3 条文本流 × 7 行日志；另外两条（pid=29 `[C:2157]`、pid=230 `[C:3961]`）**0 个字符**（空串），只有 pid=235 这一条有内容。

---

## 1. 问 1：消息的生成者、细节来源、40 字符截断

### 1.1 ① 谁生成 `no bundled …`（`code_fact`）

`[S:UniXNU/drivers/AdrenoMetal/bridge/NativeMetalBridge.rs:176]`，**只在** `drivers/AdrenoMetal/bridge/NativeMetalBridge.rs` 里出现（在 `.cache/gpu-reference/metal2vulkan` 全树 grep `bundled` 只命中 `crates/metal2vulkan/src/main.rs:97,1015` 的 CLI 子命令 `bundled()`，与本消息无关）。

调用链（`code_fact`）：

```
NativeAdrenoMetalPlugin.mm:734  native_bridge_metal_open(turnip, candidates[i], registryID, nullptr)
  └ NativeBridgeMetalFrontend.mm:6908-6924  native_bridge_metal_open → nmb_device_open(loader,cache)
      └ NativeMetalObjects.rs:180-203      nmb_device_open → guard(...) → crate::open(loader, cache)
          └ NativeMetalBridge.rs:142        open()
              ├ :147 Instance::without_presentation
              ├ :150 instance.physical_devices()
              ├ :153 physical.check()            ← floor
              ├ :162 Device::new(&physical, options)  ← 建设备
              └ :176 Err("no bundled …: {refusals}")
      guard 把 Err 文本写进线程局部 LAST：[S:…/NativeMetalObjects.rs:59-73] set_error
      nmb_last_error() 返回它：[S:…/NativeMetalObjects.rs:127-133]
```

### 1.2 ② 细节串来自哪里（`code_fact`）

是 **`floor.rs::decide_for` 收集的缺项**，但被 `{:?}` 包了一层结构体 Debug：

- `[S:UniXNU/.cache/gpu-reference/metal2vulkan/crates/metal2vulkan-runtime/src/instance.rs:351-355]` `PhysicalDevice::check()` → `floor::check_for(entry, instance, self.raw, self.instance.shared.presentation)`
- `[S:…/floor.rs:1112-1126]` `check_for` → `query()` + `decide_for(&queried, false)`（`Instance::without_presentation` ⇒ `presentation=false`，`:100-105`）
- `[S:…/floor.rs:1315-1318]` `decide_for`：版本 → 扩展 → REQUIRED 特征（`:1334-1349`）→ limits（`:1350-1358`）→ 队列族/`timestampValidBits`（`:1359-1373`）→ 内存类型（`:1376-1380`）→ 时间域（`:1381-1385`），全部 push 进 `Vec<Missing>`
- 错误类型：`[S:…/floor.rs:966-991]` `pub struct BelowFloor { pub missing: Vec<Missing> }`，`#[derive(Debug)]` ⇒ `format!("runtime floor: {why:?}")` 打印的是
  `BelowFloor { missing: [Feature { structure: "VkPhysicalDeviceVulkan12Features", member: "storageBuffer8BitAccess" }] }`
  （`Missing` 的变体见 `:889-929`，其 `Display` 在 `:931-964`，**这里用的是 `Debug` 不是 `Display`**）
- `member` 由 `[S:…/floor.rs:1708-1722]` `vulkan_name()` 把 `storage_buffer8_bit_access` 转成 `storageBuffer8BitAccess`

⇒ 「细节」确实就是 floor 的缺项列表，但它在整条消息里的偏移是（实测串，§4.3）：
`runtime floor:` @68、`BelowFloor` @83、`Feature {` @106、`"structure"` @116、`"member"` @163、成员名 @172。
`%.40s` 只留下下标 0..39 ⇒ 连 `runtime floor:` 的边都没到，**判读信息量为 0**。

### 1.3 ③ 为什么只剩 40 字符（`code_fact`）

- **是插件 `%.40s`**：`[S:UniXNU/drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm:743]`。
- 第二道闸 `char text[64]`：同文件 `:742`。
- 第三道闸（63）未触发：`[S:UniXNU/drivers/AdrenoMetal/NativeAdrenoUserTest.h:190]`。
- 另有一处 **与本通道无关**的截断，别混淆：`NBLOG` 的 `%.140s`（`[S:UniXNU/drivers/AdrenoMetal/NativeBridgeMetalFrontend.mm:719-721]`），它走 `fprintf(stderr)` 且需要 `NMB_LOG_STDERR`（`:713`），不是 `0x7fff` 逐字符通道。

---

## 2. 问 2：我们的补丁之后，`REQUIRED` 还剩什么，对 A650 会不会为假

补丁 `[S:UniXNU-dagu/patches/dagu-metal2vulkan-floor-a6xx.patch]` 把 `storageBuffer8BitAccess` 从
`[S:…/floor.rs:536]`（REQUIRED）挪到 OPTIONAL 的 `shader_float16` 之后（补丁在 `-p1` 副本上实测落在 `floor.rs:674`）。**其余 REQUIRED 项一项未动**（补丁只删了 :536 一行、只在 OPTIONAL 加一行、删了对应测试）。

### 2.1 A650 的判定前提（`code_fact`）

- `[S:UniXNU/.cache/mesa-work/src/freedreno/common/freedreno_devices.py:517-521]`：`GPUId(650)` → `CHIP.A6XX`, `[a6xx_base, a6xx_gen3]`。
- `[S:…/freedreno_devices.py:196-224]` `a6xx_gen3`：**只有** `storage_16bit = True`（`:203`），**没有** `storage_8bit`；`storage_8bit = True` 只出现在 `a7xx_base`（`:747` 起，`:771`）。
- `[S:…/freedreno_devices.py:129-153]` `a6xx_base`：`has_hw_multiview = True`。
- `is_a702` 只出现在 Adreno 704 的条目里：`[S:…/freedreno_devices.py:712]` ⇒ A650 为 `false`。
- 我们的驱动报的 `chip_id` 是 `0x06050002`（`:2622` 附近注释 + 语料实测 `[C:3250] DeviceInfo -> chip=0x6050002`），`[S:UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc:2599-2606]` 按高 3 字节换成 `gpu_id=650`。

### 2.2 逐项表（`code_fact`）

`REQUIRED` 补丁前共 **67** 项（`floor.rs:490-649`，`feature!(` 计数 = 67，已核），补丁后 **66** 项。下表 `tu_device.cc` 列给出该特性在 Turnip 里的赋值行；「源」列标明它是不是常量。

| # | floor.rs | 项 | tu_device.cc | A650 取值 | 源 |
|---|---|---|---|---|---|
| 1 | `:492` | bufferDeviceAddress | `:545` | true | 常量 |
| 2 | `:493` | shaderInt64 | `:468` | true | 常量 |
| 3 | `:495` | runtimeDescriptorArray | `:534` | true | 常量 |
| 4 | `:496` | descriptorBindingPartiallyBound | `:532` | true | 常量 |
| 5 | `:497` | descriptorBindingUpdateUnusedWhilePending | `:531` | true | 常量 |
| 6 | `:498` | descriptorBindingSampledImageUpdateAfterBind | `:526` | true | 常量 |
| 7 | `:499` | descriptorBindingStorageImageUpdateAfterBind | `:527` | true | 常量 |
| 8 | `:500` | shaderSampledImageArrayDynamicIndexing | `:462` | true | 常量 |
| 9 | `:501` | shaderStorageImageArrayDynamicIndexing | `:464` | true | 常量 |
| 10 | `:502` | shaderSampledImageArrayNonUniformIndexing | `:519` | true | 常量 |
| 11 | `:503` | shaderStorageImageArrayNonUniformIndexing | `:521` | true | 常量 |
| 12 | `:506` | descriptorBindingUniformTexelBufferUpdateAfterBind | `:529` | true | 常量 |
| 13 | `:507` | descriptorBindingStorageTexelBufferUpdateAfterBind | `:530` | true | 常量 |
| 14 | `:508` | shaderUniformTexelBufferArrayDynamicIndexing | `:516` | true | 常量 |
| 15 | `:509` | shaderStorageTexelBufferArrayDynamicIndexing | `:517` | true | 常量 |
| 16 | `:510` | shaderUniformTexelBufferArrayNonUniformIndexing | `:523` | true | 常量 |
| 17 | `:511` | shaderStorageTexelBufferArrayNonUniformIndexing | `:524` | true | 常量 |
| 18 | `:512` | shaderStorageImageWriteWithoutFormat | `:460` | true | 常量 |
| 19 | `:516` | shaderStorageImageExtendedFormats | `:457` | true | 常量 |
| 20 | `:518` | samplerAnisotropy | `:446` | true | 常量 |
| 21 | `:521` | samplerMirrorClampToEdge | `:503` | true | 常量 |
| 22 | `:524` | shaderImageGatherExtended | `:456` | true | 常量 |
| 23 | `:528` | robustness2.nullDescriptor | `:831` | true | 常量 |
| 24 | `:533` | shaderInt16 | `:469` | true | 常量 |
| 25 | `:534` | shaderInt8 | `:512` | true | 常量 |
| 26 | `:535` | storageBuffer16BitAccess | `:484` | true | **设备表** `props.storage_16bit`（gen3 `:203`） |
| ~~27~~ | ~~`:536`~~ | ~~storageBuffer8BitAccess~~ | `:505` | **false** | **设备表** `props.storage_8bit`（gen3 无 ⇒ 0）→ **已被我们的补丁移到 OPTIONAL** |
| 28 | `:537` | scalarBlockLayout | `:538` | true | 常量 |
| 29 | `:538` | uniformBufferStandardLayout | `:540` | true | 常量 |
| 30 | `:539` | vulkanMemoryModel | `:548` | true | 常量 |
| 31 | `:540` | vulkanMemoryModelDeviceScope | `:549` | true | 常量 |
| 32 | `:544` | subgroupSizeControl | `:563` | true | 常量 |
| 33 | `:545` | computeFullSubgroups | `:564` | true | 常量 |
| 34 | `:548` | robustImageAccess(v13) | `:556` | true | 常量 |
| 35 | `:551` | robustness2.robustImageAccess2 | `:830` | true | 常量 |
| 36 | `:555` | independentBlend | `:430` | true | 常量 |
| 37 | `:556` | fragmentStoresAndAtomics | `:454` | true | 常量 |
| 38 | `:561` | line_rasterization.bresenhamLines | `:600` | true | 常量（**扩展**另见 §2.3） |
| 39 | `:566` | logicOp | `:435` | true | 常量 |
| 40 | `:569` | fullDrawIndexUint32 | `:428` | true | 常量 |
| 41 | `:573` | imageCubeArray | `:429` | true | 常量 |
| 42 | `:576` | depthBiasClamp | `:439` | true（`!is_a702`） | 设备表 |
| 43 | `:580` | drawIndirectFirstInstance | `:437` | true | 常量 |
| 44 | `:583` | depthClamp | `:438` | true | 常量 |
| 45 | `:586` | shaderClipDistance | `:465` | true | 常量 |
| 46 | `:590` | tessellationShader | `:432` | true（`!is_a702`） | 设备表 |
| 47 | `:594` | shaderTessellationAndGeometryPointSize | `:455` | true（`!is_a702`） | 设备表 |
| 48 | `:598` | shaderOutputLayer | `:552` | true | 常量 |
| 49 | `:602` | multiViewport | `:445` | true（`tu_has_multiview`，`:181-184` = `props.has_hw_multiview`） | 设备表 |
| 50 | `:603` | shaderOutputViewportIndex | `:551` | true | 常量 |
| 51 | `:607` | largePoints | `:443` | true | 常量 |
| 52 | `:611` | dualSrcBlend | `:434` | true | 常量 |
| 53 | `:614` | sampleRateShading | `:433` | true | 常量 |
| 54 | `:617` | vertexPipelineStoresAndAtomics | `:453` | true | 常量 |
| 55 | `:621` | occlusionQueryPrecise | `:451` | true | 常量 |
| 56 | `:625` | multiview(v11) | `:488` | true | 常量 |
| 57 | `:629` | shaderDrawParameters | `:500` | true | 常量 |
| 58 | `:630` | shaderSubgroupExtendedTypes | `:541` | true | 常量 |
| 59 | `:631` | shaderDemoteToHelperInvocation | `:561` | true | 常量 |
| 60 | `:632` | shaderTerminateInvocation | `:562` | true | 常量 |
| 61 | `:633` | shaderZeroInitializeWorkgroupMemory | `:567` | true | 常量 |
| 62 | `:635` | timelineSemaphore | `:544` | true | 常量 |
| 63 | `:639` | hostQueryReset | `:543` | true | 常量 |
| 64 | `:640` | synchronization2 | `:565` | true | 常量 |
| 65 | `:643` | maintenance4 | `:570` | true | 常量 |
| 66 | `:644` | dynamicRendering | `:568` | true | 常量 |
| 67 | `:648` | pipelineCreationCacheControl | `:559` | true | 常量 |

（表里 66 行有效项 + 被移走的第 27 项 = `REQUIRED` 的 67 条。）

### 2.3 除特性之外的三组检查（`code_fact`）

**(a) 版本** `[S:…/floor.rs:16]` `VERSION = VK_API_VERSION_1_3`，`decide_for` 第一条 `:1316-1320` 就比它。
Turnip 报的值：`[S:…/tu_device.cc:1291-1294]` `props->apiVersion = tu_has_multiview(pdevice) ? (chip>=7 ? TU_API_VERSION : VK_MAKE_VERSION(1,3,…)) : VK_MAKE_VERSION(1,0,…)`。
A650 `chip=6` + `has_hw_multiview` ⇒ **1.3**，正好等于下限。

**(b) 设备扩展** `[S:…/floor.rs:30-35]` `DEVICE_EXTENSIONS = {VK_KHR_swapchain, VK_EXT_robustness2, VK_EXT_calibrated_timestamps, VK_EXT_line_rasterization}`；
`decide_for` 在 `presentation == false` 时**只剔除 swapchain**（`:1322-1330`），而桥接用的是 `Instance::without_presentation`（`NativeMetalBridge.rs:148`），所以剩下三项都是必需的：

| 扩展 | Turnip 侧 | A650 |
|---|---|---|
| `VK_EXT_robustness2` | `[S:…/tu_device.cc:371]` `.EXT_robustness2 = true` | **恒真** |
| `VK_EXT_line_rasterization` | `[S:…/tu_device.cc:350]` `.EXT_line_rasterization = true` | **恒真** |
| `VK_EXT_calibrated_timestamps` | `[S:…/tu_device.cc:309]` `.EXT_calibrated_timestamps = props.has_persistent_counter` → A650 **false**（`has_persistent_counter` 只在 `a7xx_gen3` 里为 true：`freedreno_devices.py:851`），**但被 `tu_knl_darwin.cc` 覆盖**：`[S:…/tu_knl_darwin.cc:2669-2670]` `= clock_available` | **运行期可变**（见下） |

`clock_available` 的判定：`[S:…/tu_knl_darwin.cc:2658-2665]` 连续两次 `NativeAdrenoMethodGetTimestamp`，要求 `KERN_SUCCESS`、`ticks != 0`、`second >= first`。
它读的是我方 `[S:UniXNU-dagu/package/Gpu/service/A650UserClient.cpp:445-453]`：`if (!c || c->Timestamp(&out.ticks) != Result::Ok) return kIOReturnNotReady;`
⇒ **floor 的 67 项特性里没有一项依赖我方驱动的返回值；唯一运行期可翻转的必需项就是这条扩展**（另加 §3 的内存类型、以及 §2.4 的 `chip_id`）。

**(c) limits** `[S:…/floor.rs:1606-1706]` 17 条，来源 `[S:…/tu_device.cc:1171,1213,1221-1232,1265,1272]` 与 `[S:…/tu_device.cc:969]` `max_descriptor_set_size = MAX_SET_SIZE/(4*FDL6_TEX_CONST_DWORDS)`，`[S:…/tu_descriptor_set.h:29]` `MAX_SET_SIZE = (1u<<28)*4`（≫ floor 要的 `2*16384+4096 = 36864`、`69640`，`floor.rs:239-271`）。逐条：

| floor 要求（`floor.rs:1606-1706`） | 需要 | Turnip/A650 |
|---|---|---|
| maxPerStage/Set…UpdateAfterBindSampledImages | ≥32768 | `tu_device.cc:1049,1058` = `max_descriptor_set_size` ≫ |
| maxPerStage/Set…UpdateAfterBindStorageImages | ≥36864 | `:1050,1059` 同上 |
| maxPerStage/Set…UpdateAfterBindSamplers | ≥3×(2000+2000)=12000 | `:1046,1053` 同上 |
| maxSamplerAllocationCount | ≥2000 | `:1171` 65536 |
| maxPerStageUpdateAfterBindResources | ≥69640 | `:1052` 同上 |
| maxUpdateAfterBindDescriptorsInAllPools | ≥72960+ | `:1045` 同上 |
| maxComputeWorkGroupInvocations | ≥1024 | `:1221-1223` 计算值（a6xx ≫1024） |
| maxComputeWorkGroupSize[0..2] | ≥1024,1024,64 | `:1226-1232` 非 a702 ⇒ **1024/1024/1024** |
| timestampComputeAndGraphics | TRUE | `:1272` true |
| standardSampleLocations | TRUE | `tu_device.cc:1286` true |
| maxColorAttachments / maxFragmentOutputAttachments | ≥8 / ≥8 | `:1265` `MAX_RTS`、`:1213` **8**（正好相等） |

**(d) 队列族 / 时间戳位** `[S:…/floor.rs:1359-1373]`：要 `GRAPHICS|COMPUTE` 且 `timestampValidBits ≥ 36`（`TIMESTAMP_BITS`，`floor.rs:274`）。
`[S:…/tu_device.cc:1649-1654]` `tu_gfx_queue_family_properties` = `GRAPHICS|COMPUTE|TRANSFER`、`timestampValidBits = 48`；darwin 上 `has_sparse=false`（`[S:…/tu_knl_darwin.cc:2616]` `has_sparse = false`）⇒ 用的就是它（`tu_device.cc:1836-1841`）。**恒过**。

**(e) 时间域** `[S:…/floor.rs:39-40]` `TIME_DOMAINS = [DEVICE, HOST_DOMAIN]`；
`HOST_DOMAIN` 在 iOS 上是 `CLOCK_MONOTONIC`（`[S:…/crates/metal2vulkan-runtime/src/times.rs:101]` 的 `#[cfg(all(unix, not(target_os="macos")))]`；`macos` 分支才是 `:105` 的 `CLOCK_MONOTONIC_RAW`）。
Turnip 报的域 = `DEVICE` + 每个 `vk_device_get_timestamp(NULL, domain)` 成功的域（`[S:…/.cache/mesa-work/src/vulkan/runtime/vk_physical_device.c:287-310]`），Darwin 上 `CLOCK_MONOTONIC`/`CLOCK_MONOTONIC_RAW` 都可用（`[S:…/src/vulkan/runtime/vk_device.c:864-895]`）⇒ **两项都覆盖**。
但注意：`floor.rs:1299-1306` 只在**该扩展被列出时**才去查时间域，**扩展一旦缺失，会额外产生两条 `Missing::TimeDomain`**。

### 2.4 结论：哪些项「可能为假」

`code_fact` 汇总——**能变为假的只有 4 处，且全部经由我方驱动的返回值/运行期调用**：

| 触发点 | 依赖我方的什么 | 位置 | 假了会报什么 |
|---|---|---|---|
| `VK_EXT_calibrated_timestamps` 缺失 | `kMethodGetTimestamp` 两次成功且递增 | `tu_knl_darwin.cc:2658-2670` ← `A650UserClient.cpp:445-453` | `Missing::Extension(VK_EXT_calibrated_timestamps)` + 2×`Missing::TimeDomain` |
| `SHARED_MEMORY` 内存类型缺失 | `kMethodQuery` 的 `params.flags & kParamsOwnedCoherent` | `tu_device.cc:1770-1781` ← `A650Publish.cpp:521` | `Missing::MemoryType{HOST_VISIBLE|HOST_COHERENT|HOST_CACHED}` |
| 版本/`multiViewport`/`tessellationShader`/`depthBiasClamp`/`storage_16bit` 等设备表项 | `kMethodGetDeviceInfo` 的 `chip_id` | `tu_knl_darwin.cc:2599-2606` ← `A650UserClient.cpp:329-338` | 先 `tu_physical_device_init` 失败 → **`physical_devices()` 返回 Err** ⇒ 变成 `Vulkan devices: …`，不是本句 |
| `physical_devices()` 本身失败 | 单槽 user client 被占用 / `dw_open_connection` 失败 | 同上 `:2584-2591` | `Vulkan devices: VK_ERROR_INITIALIZATION_FAILED`（`[S:A650Publish.cpp:509-521]` 的老观察也是这句） |

其余 63 项 + 全部 limits + 队列族 + 版本下限都是 `tu_device.cc` 的常量或设备表常量，**A650 上恒真**（2.2 表里逐项给了行）。

> **本轮的实测反证（`code_fact`）**：见 §5 —— 在失败那一轮里 floor **通过**了，被拒的原因不是这 4 处里的任何一处。

---

## 3. 问 3：内存类型那一组

### 3.1 floor 要什么（`code_fact`）

`[S:…/floor.rs:294]` `PRIVATE_MEMORY = DEVICE_LOCAL`
`[S:…/floor.rs:297-301]` `SHARED_MEMORY = HOST_VISIBLE|HOST_COHERENT|HOST_CACHED`
`[S:…/floor.rs:306-310]` `RING_MEMORY = DEVICE_LOCAL|HOST_VISIBLE|HOST_COHERENT`
匹配逻辑 `[S:…/floor.rs:1544-1573]`：对每种 flags，取**第一个** `property_flags.contains(flags)` 且 `usable` 位被置的 type；三者任一为 None 就产生 `Missing::MemoryType{flags}`。`decide_for` 第一次调用用 `usable = u32::MAX`（`:1376-1380`），设备建好后 `memory_types()` 用真实 buffer requirements 再查一次（`:1519-1537`）。

### 3.2 Turnip 在 `has_cached_coherent_memory` 为真时导出哪些 type（`code_fact`）

`[S:UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_device.cc:1764-1798]`：

| index | 条件 | propertyFlags | 行 |
|---|---|---|---|
| 0 | 恒有 | `DEVICE_LOCAL|HOST_VISIBLE|HOST_COHERENT` | `:1764-1768` |
| 1 | `has_cached_coherent_memory` | `DEVICE_LOCAL|HOST_VISIBLE|HOST_COHERENT|HOST_CACHED` | `:1770-1782` |
| 2 | `has_cached_non_coherent_memory` | `DEVICE_LOCAL|HOST_VISIBLE|HOST_CACHED` | `:1784-1790` |
| 3 | `has_lazy_bos` | `DEVICE_LOCAL|LAZILY_ALLOCATED` | `:1793-1798` |

`non_lazy_type_count = device->memory.type_count`（`:1792`）在本机 = **2**（index 0、1）；`has_cached_non_coherent_memory = level1_dcache_size > 0 && !DETECT_ARCH_ARM`（`:1760-1761`）⇒ **ARM 上恒 false**，所以 Darwin/A650 实际导出 index 0、1，再加 index 2 的 `LAZILY_ALLOCATED`（`[S:…/tu_knl_darwin.cc:2615]` `device->has_lazy_bos = true;`）。

### 3.3 三个组合是否都被覆盖（`code_fact`）

- `PRIVATE_MEMORY = DEVICE_LOCAL` → **type 0** ✔
- `RING_MEMORY = DEVICE_LOCAL|HOST_VISIBLE|HOST_COHERENT` → **type 0** 正好相等 ✔
- `SHARED_MEMORY = HOST_VISIBLE|HOST_COHERENT|HOST_CACHED` → **只有 type 1** 满足（type 0 缺 `HOST_CACHED`，type 2 在 ARM 上不存在）⇒ **这一条完全押在 `has_cached_coherent_memory` 上**

`has_cached_coherent_memory` 的来源：`[S:…/tu_knl_darwin.cc:2622]` `= !!(dw.params.flags & NativeAdrenoParamsOwnedCoherent)`；
我方 `[S:UniXNU-dagu/package/Gpu/service/A650Publish.cpp:521]` `gInfo.params.flags = abi::kParamsOwnedCoherent;`（`[S:…/A650Abi.h:69]` `kParamsOwnedCoherent = 2`）——**常量，与进程无关**。
语料实测：`[C:3249] Query -> abi=2 in=32 out=36 flags=0x2 max_bo=0x10000000` ⇒ `OwnedCoherent` 已宣告。

建好设备后的第二次检查：`memoryTypeBits` 来自 `[S:…/.cache/mesa-work/src/freedreno/vulkan/tu_buffer.cc:119-131]` `tu_GetDeviceBufferMemoryRequirements` → `memoryTypeBits = (1 << non_lazy_type_count) - 1` = type 0..1（lazy 的 index 2 被排除）⇒ 两种都在掩码里 ✔。

### 3.4 `HostImport` / `StatusPage` 会不会导致 floor 拒绝（`code_fact`）

- **不会**。floor 的内存类型检查只看 `property_flags`（`floor.rs:1544-1573`），与 `HostImport`/`StatusPage` 无关。
- `HostImport` 只决定 `VK_EXT_external_memory_host` 是否被列出：`[S:…/tu_device.cc:332]` `.EXT_external_memory_host = device->has_host_import`，来源 `[S:…/tu_knl_darwin.cc:2623]` `= !!(dw.params.flags & NativeAdrenoParamsHostImport)`。
- 该扩展**不在** `DEVICE_EXTENSIONS`（`floor.rs:30-35`），而在 `OPTIONAL_EXTENSIONS`（`[S:…/floor.rs:63-80]`，`external_memory_host` 在 `:72`）⇒ 缺失不拒绝，只是运行时走另一条路（`floor.rs:69-78` 的注释：imports 是「where the device lists them」）。
- 我方 `[S:A650Publish.cpp:520]` 明确写了 `HostImport(16)/SubmitManifest(19)/SurfaceGen(20) 仍未实现，不宣告`。

⇒ **结论：内存类型这一组对 A650 全部覆盖；`HostImport` 未宣告不影响 floor**。

---

## 4. 问 4：让细节可见的最小改动

### 4.1 方案（已写成可 `git apply` 的补丁）

`_work/patches-proposed/floor-detail-visible.patch`，只改 **一个文件、一个函数、5 行**：
`drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm:740-746`

```diff
-            char text[64];
-            snprintf(text, sizeof text, "PUB no device: %.40s", nmb_last_error());
-            streamText(*gpu, text);
+            /* …注释… */
+            char text[256];
+            snprintf(text, sizeof text, "PUB no device: %s", nmb_last_error());
+            for (const char *line = text; *line; line += 63) streamText(*gpu, line);
```

三个关键点（都是从源码读出来的，不是猜）：

1. **必须同时放大 `char text[64]`**。只把 `%.40s` 改成 `%.200s` 而 buffer 仍是 64，`snprintf` 会在 63 字符处静默截断（`[S:…:742-743]`），等于没改。
2. **不要动 `streamText`**。它每条 63 字符（`[S:…/NativeAdrenoUserTest.h:190]`），所以按 63 字节切片连续发多行即可，不需要改头文件 ⇒ 补丁只碰 1 个文件。
3. `text[256]` 是按最长一条实测拒绝串算的：单缺项的 floor 拒绝 = **201 字符**（§4.3），256 够；多项缺失会截到 255。

> 成本必须写清（`code_fact`）：实测逐字符通道 ≈ **192 ms/字符**（`[C:3339-3852]` 55 字符用 10.55 s）。201 字符 ≈ **38 s** 连续 `IOServiceOpen`。若嫌长，把 `text[256]` 改成 `text[128]`（2 行、≈24 s）——§4.3 显示第 2 行就已能区分 `runtime floor:` 与 `device creation:`。

### 4.2 如何让它「只作用于构建副本」（`code_fact` + 具体要加什么）

**现在的注入点**：`[S:UniXNU-dagu/scripts/build-dagu-plugin-variant.py:40-52]`

```
40    real_run = subprocess.run
42    def skip_bridge_build(cmd, *args, **kwargs):        ← 唯一已有的钩子
43        if ... 'build-adreno-metal-bridge.py' in part ...:
47            return subprocess.CompletedProcess(cmd, 0)
48        return real_run(cmd, *args, **kwargs)
50    subprocess.run = skip_bridge_build                  ← 注入位置
51    sys.argv = [str(PLUGIN_SCRIPT), '--target', 'ios', '--no-replay', ...]
52    runpy.run_path(str(PLUGIN_SCRIPT), run_name='__main__')
```

它现在**只跳过 bridge 构建**，不重定向任何源码路径；而 `[S:UniXNU/scripts/build-adreno-metal-plugin.py:112-120]` 的 clang 命令行把
`ROOT / 'drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm'`、`ROOT / 'drivers/AdrenoMetal/NativeBridgeMetalFrontend.mm'` 当参数传，`ROOT = Path(__file__).resolve().parents[1]`（`:18`）固定指向 `UniXNU/`，**没有环境变量可以改**（该脚本全文无 `environ`/`getenv`）。

要加的三步（详见 `_work/patches-proposed/floor-detail-visible.md`）：

1. **建副本**：`build/dagu-plugin/src/drivers/AdrenoMetal` ← `cp -a UniXNU/drivers/AdrenoMetal`，并在同层建两个**只读符号链接** `GopFramebuffer`、`Adreno740` 指回 `UniXNU/drivers/*`
   （必须：`[S:UniXNU/drivers/AdrenoMetal/GpuScanoutClient.h:12]` → `GpuScanoutPresenter.h:16-17` 用 `#include "../GopFramebuffer/NativeGOPWire.h"`，副本少一层目录就会断）。
2. **在副本里打补丁**：`git -C build/dagu-plugin/src apply --reverse --check` 判已打，否则 `git apply`（与 `[S:UniXNU-dagu/scripts/build-dagu-bridge-variant.py:69-79]` 完全同构）。
3. **在 `skip_bridge_build` 里改写参数**：把任何 `str(Path)` 前缀 `<framework>/drivers/AdrenoMetal` 换成副本路径（`Path` 与 `str` 两种实参都要处理）。

**副作用（如实记）**：
- `[S:UniXNU/scripts/build-adreno-metal-plugin.py:45-50]` 的 `metal_source_sha256` 直接 glob `ROOT/drivers/AdrenoMetal`（进程内，不走 `subprocess`）⇒ 它**不含**本补丁；`gpu-build.json` 的 `component` 仍取子仓 HEAD（`:79`，走 `subprocess.check_output`，我们的 wrapper 不管 `check_output`，保持不变——这是想要的）。
- 三个校验点不变：`codesign`/`CDHash`/arm64e Mach-O 断言（`:148-155`、`:178`）在副本编译产物上照旧执行。

### 4.3 改后日志里应该看到什么（`code_fact` 的精确预测）

`nmb_last_error()` = `open()` 的 `Err` 字符串（§1.1）。两种情形的整条文本分别是：

**(A) floor 拒绝**
```
no bundled Vulkan device meets the runtime contract: runtime floor: BelowFloor { missing: [Feature { structure: "VkPhysicalDeviceVulkan12Features", member: "storageBuffer8BitAccess" }] }
```

**(B) `vkCreateDevice` 失败**（`Device::new` 的错误，`[S:…/crates/metal2vulkan-runtime/src/device.rs:792-793]` `Error::vulkan("vkCreateDevice")`，`Error` 是 `#[derive(Debug)]`，`[S:…/error.rs:20,36-40]`）
```
no bundled Vulkan device meets the runtime contract: device creation: Vulkan { call: "vkCreateDevice", result: ERROR_OUT_OF_DEVICE_MEMORY }
```

按 63 字符切片后，日志应出现（每行以一次 `type=0x41477fff` 开始，随后每字符一次 `type=0x41477 0xx`）：

| 行 | (A) floor | (B) vkCreateDevice |
|---|---|---|
| 1 | `PUB no device: no bundled Vulkan device meets the runtime contr` | 同左（**逐字相同**） |
| 2 | `act: runtime floor: BelowFloor { missing: [Feature { structure:` | `act: device creation: Vulkan { call: "vkCreateDevice", result: ` |
| 3 | ` "VkPhysicalDeviceVulkan12Features", member: "storageBuffer8Bit` | `ERROR_OUT_OF_DEVICE_MEMORY }` |
| 4 | `Access" }] }` | — |

总数：A = 201 字符（4 行），B = 154 字符（3 行）。

**判读要点（`inference`，但由上面两行推出）**：第 1 行永远相同，**结论只在第 2 行**：
`runtime floor:` ⇒ floor 拒绝；`device creation:` ⇒ floor 已过、`vkCreateDevice` 失败。
第 3 行给出第一个缺项的 `structure`，第 4 行给出 `member`（本例即 `storageBuffer8BitAccess`）。
若第 2 行是 `runtime floor:`，后续各项按 `[S:…/floor.rs:889-929]` 的枚举顺序（版本→扩展→特征→limits→队列族→内存类型→时间域）以 `; ` 分隔。

---

## 5. 问 5：同一镜像上「建出设备」与「被拒」并存

### 5.1 语料事实（`code_fact`，fl03 `seg-000.txt`）

按 `type=0x414768xx` 打点计数（每种打点在日志里会产生约 7 行，故 42 = 6 轮 × 7）：

| 打点 | 次数 | 含义（插件行号） |
|---|---|---|
| `0x6800` 进入 publish | 49 (7 轮) | `[S:…NativeAdrenoMetalPlugin.mm:589]` |
| `0x6801` 找到 turnip | 49 (7 轮) | `:592` |
| `0x6814` **候选目录 i=4 建出设备** | 42 (6 轮) | `:738` `gpu->mark(0x6810 + i)` |
| `0x6802` 设备已建 | 42 (6 轮) | `:747` |
| `0x6803` 设备已发布 | 36 (6 轮) | `:838` |
| `0x68f2` **没有建出设备** | 7 (**1 轮**) | `:741` |
| `0x7fff` 文本流起行 | 21 (3 条流) | `NativeAdrenoUserTest.h:189` |

⇒ 同一 boot、同一镜像：**6 轮成功（都是候选目录 i=4），1 轮失败（pid=235，也在 i=4）**。所以「有的进程建出设备」是真的，但**失败不是 floor 拒绝**（下节）。

### 5.2 失败那一轮的完整证据链（`code_fact`）

pid=235，239 s 前后，按时间：

| 时间 | 行 | 事件 |
|---|---|---|
| 238.51 | `[C:3280]` | `OPEN #6 pid=235 type=0x4147 plugin=1`（**枚举探针**） |
| 238.62 / 238.64 / 238.65 | `[C:3284-3286]` | `Query -> flags=0x2` / `DeviceInfo -> chip=0x6050002` / `SetPriority`（`tu_physical_device_init`，`tu_knl_darwin.cc:2584-2651`） |
| 238.67 / 238.69 | `[C:3287-3288]` | `GetTimestamp -> ticks=0xdf1eb298` / `0xe247964a`（**两次成功且递增 ⇒ `clock_available = true`**，`tu_knl_darwin.cc:2658-2670`） |
| 238.71 | `[C:3289]` | close（`tu_knl_darwin.cc:2683` "The enumeration probe only needed the facts"） |
| 238.79-238.91 | `[C:3294-3300]` | `OPEN #7` → `Query` / `DeviceInfo` / `SetPriority`（**`device_init`**） |
| 238.92 / 239.02 / 239.10 | `[C:3301,3306,3311]` | 三次 BO 成功：`0x8000`、`0x20000`、`0x4000` |
| 239.19 / 239.26 | `[C:3316,3318]` | `vm_page_find_contiguous(num=1536, low=1048575): found 0 pages … wired count is 128213`（两次，中间一次 `zone_gc` `[C:3317]`） |
| 239.34 | `[C:3320]` | `run() exit  BoAlloc depth=1 pid=235 -> 0xe00002bd NoMemory` |
| 239.46 | `[C:3324]` | close |
| 239.62 | `[C:3329-3333]` | `type=0x414768f2` ⇒ **`0x68f2`** |
| 239.79 | `[C:3339]` | `type=0x41477fff` ⇒ 文本流开始（55 字符，§0.3） |

同一失败在 pid=235 更早那轮（OPEN #5，236.5 s）也出现过一次：`[C:3267]` `vm_page_find_contiguous(num=1536 …)` → `[C:3271]` `exit BoAlloc -> NoMemory`。

**对照：6 MiB（= 1536×4 KiB）BO 在本镜像上多次成功**（`[C:1986](122.08 s)`, `[C:2247](145.59)`, `[C:2563](178.59)`, `[C:2782](202.05)`, `[C:2952](215.29)`, `[C:3111](225.63)`）；
其中 178.48 s 第一次也 `found 0 pages`（`[C:2558]`），`zone_gc` 后重试成功（`[C:2563]`）。成功者的 `pa` 一路抬到 `0xfef28000`（`[C:3111]`），紧贴 4 GiB 下界。

### 5.3 结论（分层标注）

- `code_fact`：`0x68f2` 那一轮，Turnip **枚举成功**（否则会是 `Vulkan devices: …`，见 §0.1）；`clock_available=true`；`OwnedCoherent` 已宣告（`[C:3249] flags=0x2`）。
- `code_fact`：该轮在枚举探针之后**又开了一条连接并调用 `BoAlloc` 三次成功、第四次失败**。`BoAlloc` 在 darwin KNL 里只有一处发出：`[S:…/tu_knl_darwin.cc:1081-1161]` `darwin_bo_init()` 的 `dw_call(NativeAdrenoMethodBoAlloc, …)`（`:1159-1161`，固定 `align_log2=12`）。
- `inference`：既然 `BoAlloc` 发生了，`open()` 必然已经走到 `:162 Device::new`（`BoAlloc` 不属于 `physical.check()` 的任何一步：`floor.rs:1268-1310` 只查属性/内存属性/队列族/时间域）。⇒ **`physical.check()` 通过**，`refusals` 里是 `:173` 的 `device creation: …` 而不是 `:154` 的 `runtime floor: …`。
- `code_fact`：失败点是 `[S:UniXNU-dagu/package/Gpu/service/A650BoArena.cpp:52]` `IOMallocContiguous((vm_size_t)bytes, kAllocAlign, &phys)`；`[S:…/A650BoArena.cpp:34-36,52-58]` 注明「两种取值都要连续物理」；返回 NULL → `Result::MemoryFailed` → 包装层记 `exit  BoAlloc … -> 0xe00002bd NoMemory`（`[S:A650UserClient.cpp:245-246]`；语料行号标注为 `:240`，随构建变动）。
- `inference`：`num=1536`、`low=1048575` = 要一段 **6 MiB、落在 4 GiB 以下** 的连续物理页；`wired count` 128k–130k 且成功分配已顶到 `0xfe…`，说明**低 4 GiB 连续段被用尽**，与 Vulkan floor 无关。
- `未确认`：其余候选目录（6/5/0/1/2/3）为何没有各自产生一次枚举探针。语料里每轮只有 **1 次** 双 `GetTimestamp` 探针，说明只 `open()` 了一次；`[C:3540]` 有一条 `1 duplicate report for Sandbox: backboardd(235) deny(1) file-write-create /private/var/tmp/m2v`（去重后的重复行，首次出现时间不在该行），与 `[S:…NativeAdrenoMetalPlugin.mm:719]` 的 `if (access(candidates[i], W_OK) != 0) continue;` 相符，但**没有直接日志证明**每个候选都被跳过——需要给候选循环加一个 `0x69ii` 打点才能证实。
- `未确认`：为什么低 4 GiB 段会耗尽（arena 不回收/不迁移、`live=56` 的旧 BO 未释放、或 `kIOMapInhibitCache` 造成 wired 常驻）。缺证据：需要 `BoFree` 成功分支的 klog（`[S:A650UserClient.cpp:388-391]` 目前无日志）。

---

## 6. 下一轮真机判据

**判据 1（floor 到底有没有拒绝）**
看到 `0x68f2` 之后的文本流里第 2 行是
`act: runtime floor: BelowFloor { missing: [Feature { structure:`
⇒ **是 floor 拒绝**；若第 2 行是 `act: device creation: Vulkan { call: "vkCreateDevice", result: …`
⇒ **floor 已过**，问题在 `vkCreateDevice`（本轮就是这一种）。
（打的是本报告的补丁；不带补丁的旧镜像永远只看得到 55 字符，**没有任何信息量**。）

**判据 2（若 floor 拒绝，是缺哪一项）**
第 3/4 行给出 `structure` + `member`，例如
` "VkPhysicalDeviceVulkan12Features", member: "storageBuffer8BitAccess`
⇒ 缺的是该特性（`[S:…/floor.rs:536]`，那说明我们的补丁没进产物：查 `build/adreno-metal-bridge/ios/libadreno_metal_bridge.a.json` 的 `device_patch` 字段，`[S:scripts/build-dagu-bridge-variant.py:198-205]`）。
若是 `Extension("VK_EXT_calibrated_timestamps")` 或 `Time domain …` ⇒ 看**同一轮** `A650UserClient.cpp:444 GetTimestamp` 是否出现两条且递增：没出现/返回 `kIOReturnNotReady` ⇒ 是我方时间戳 ABI 掉了（`[S:…/tu_knl_darwin.cc:2663-2670]`），不是 GPU 特性问题。

**判据 3（`0x68f2` 但 floor 没拒）**
`0x68f2` 之前最后一条我方日志是
`A650UserClient.cpp:240 run() exit  BoAlloc … -> 0xe00002bd NoMemory`
且它前面紧跟 `vm_page_find_contiguous(num=1536, low=1048575): found 0 pages`
⇒ 是 **6 MiB / 4 GiB 以下的连续物理页拿不到**（`[S:…/A650BoArena.cpp:52]`），与 Vulkan/floor 无关；修法在 arena（回收/搬迁/降低 `kAllocAlign` 或允许高端内存 + SMMU 映射），不在 metal2vulkan。

---

## 附：本报告未改动任何 `UniXNU/` 或子仓文件

全程只读 `UniXNU/` 与 `UniXNU/drivers/AdrenoMetal`（无 `git add`/`commit`，无 cargo/ninja/`build-all.sh`，未写 `out/`）。
收尾核对（只读命令）：

```
git -C UniXNU/drivers/AdrenoMetal status --porcelain        → 空（子仓零修改）
git -C UniXNU status --porcelain                            → 仅 drivers/DarwinBoot、kits/VerifiedRoot 两个子模块指针漂移与 ?? .codegraph/（本任务开始前即存在，非本次改动）
git -C UniXNU-dagu status --porcelain                       → 空（_work/ 在 .git/info/exclude:9 里，按仓库约定不入版本库）
```

补丁验证：在 `/tmp/fp` 的临时副本（只放 `NativeAdrenoMetalPlugin.mm` 一份）上
`git apply --check -v floor-detail-visible.patch` → **APPLY-CHECK-OK**；`git apply` 后 738-753 行为预期代码。
`floor.rs` 的既有补丁也在 `/tmp/flr` 副本上复验：`storage_buffer8_bit_access` 从 `:536` 移到 `:674`。
