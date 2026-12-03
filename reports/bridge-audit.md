# metal2vulkan 桥接层错误溯源审计（A650 / dagu）

范围：`UniXNU/drivers/AdrenoMetal/bridge/NativeMetalBridge.rs`、`UniXNU/.cache/gpu-reference/metal2vulkan/crates/metal2vulkan-runtime/`
（该 checkout = 钉住的 `87a869f` + 14 个 consumer patch；`floor.rs` 在 patch 内被改过 13 行，以下行号即构建用工作树）。
Turnip 侧引用 `UniXNU/.cache/mesa-work`（HEAD `85fda3b`）。ash 用本地 registry `ash-0.38.0+1.3.281`。
构建依赖链：`UniXNU/build/adreno-metal-bridge/Cargo.toml:11-12` 路径直指 `.cache/gpu-reference/metal2vulkan`，
`UniXNU/scripts/build-adreno-metal-bridge.py:19,34-48` 负责打 patch —— 读到的源码就是编进插件的源码。

## 1. 错误文本溯源（Q1）

**唯一产生点**：`NativeMetalBridge.rs:150`

```rust
let physicals = instance.physical_devices().map_err(|e| format!("Vulkan devices: {e:?}"))?;
```

全仓只有三处 "Vulkan devices"：上述代码，以及两处**注释**（`UniXNU-dagu/package/Gpu/service/A650Accelerator.cpp:900`、
`UniXNU-dagu/package/GpuProbe/DaguGpuProbe.mm:5`，后者写"桥接层只打 `{e:?}` 枚举名"——本审计证明这句是错的）。
runtime 自己**没有**这个前缀：`instance.rs:186-187` 只产 `Error::vulkan("vkEnumeratePhysicalDevices")`；
`error.rs:2372-2375` 组装 `Error::Vulkan { call, result }`；`error.rs:20` 是 `#[derive(Debug)]`（enum 派生，
struct 变体打成 `Vulkan { call: "...", result: ... }`）；`error.rs:2403` 的 Display 是 `"{call} failed: {result}"`。

`vk::Result` 的 Debug 只打**裸枚举名**（`ash/src/vk/enums.rs:3001-3009`：`Some("ERROR_INITIALIZATION_FAILED")`），
**没有 `VK_` 前缀**。因此 `{e:?}` 的逐字输出是：

```
Vulkan devices: Vulkan { call: "vkEnumeratePhysicalDevices", result: ERROR_INITIALIZATION_FAILED }   （98 字符）
```

**结论**：题面的 `"Vulkan devices: VK_ERROR_INITIALIZATION_FAILED"`（46 字符，题面称 49）不可能是这份源码的逐字输出：
① 少了 `Vulkan { call: "...", result: ` 这层结构；② ash 不产 `VK_` 前缀。它是转述/归一化后的文本
（该行由 AdrenoMetal `2fbbdcc`（2026-11-22）引入，见 `git log -S "Vulkan devices"`）。
文本**形状**（前缀）只指向 `:150`，但**字面量不能作为定位依据**——下一节用返回值/内核序列定位。

`nmb_last_error()` 的写入链：`nmb_device_open`（`bridge/NativeMetalObjects.rs:180-203`）→`guard` 失败时
`set_error`（`:49-58`，per-thread `LAST`，clear+extend+NUL）→`nmb_last_error`（`:127-133`）。
**成功后从不清空**（全文件只有 `:52` 一处 `last.clear()`，只在 `set_error` 内）；插件的首错保留见
`NativeAdrenoMetalPlugin.mm:276,287`。前端在 `NativeBridgeMetalFrontend.mm:6934` 另打一条
`native-metal: device refused: %s`。

## 2. 三个候选失败点：排除 / 保留（Q2、Q3）

`native_bridge_metal_open()` 返回 nil 前实际执行：`NativeBridgeMetalFrontend.mm:6927` →
`nmb_device_open`（loader/cache 非空检查 → `open_runtime_diagnostics` → `crate::open`）→
`NativeMetalBridge.rs:139-168`：`PathBuf` loader → `Instance::without_presentation`（`instance.rs:100-107`→`create`
`:109-166`：`load(loader)` 的 `.dylib`、列 instance 扩展、`ApplicationInfo.api_version(1.3)`、
drivers 为空故**不加** LUNARG direct-driver 链、`vkCreateInstance`）→ `physical_devices()`（`:150`）→
逐台 `physical.check()`（`:152-155`，floor）→ `Device::new`（`:162`）→ 失败汇总成**一条**聚合串（`:168`）。

| 候选 | 代码 | 格式串原文 | 输出长度 | nmb_last_error |
|---|---|---|---|---|
| A 枚举 | `:150` | `"Vulkan devices: {e:?}"` | 98 | `Vulkan devices: Vulkan { call: "vkEnumeratePhysicalDevices", result: ERROR_INITIALIZATION_FAILED }` |
| B 枚举成功但 0 台 | `:151`+`:168` | `"no bundled Vulkan device meets the runtime contract: {}"`（refusals 空） | 53 | `…contract: ` |
| C floor 拒绝 | `:153`→`:168` | `"runtime floor: {why:?}"` 拼进聚合 | 186（本机） | `…contract: runtime floor: BelowFloor { missing: [Feature { structure: "VkPhysicalDeviceVulkan12Features", member: "storageBuffer8BitAccess" }] }` |
| D 创建设备 | `:164`→`:168` | `"device creation: {why:?}"`（`Error` 见 `device.rs:581,793`） | 140 | `…contract: device creation: Vulkan { call: "vkCreateDevice", result: ERROR_INITIALIZATION_FAILED }` |

插件日志行是可判别的指纹（`NativeAdrenoMetalPlugin.mm:216-218`：>46 字符时取前 18 + `~` + 后 27；`:219-220` 前缀 `%.14s `）：

- A → `no-device Vulkan devices: Vu~ROR_INITIALIZATION_FAILED }`
- B → `no-device no bundled Vulkan ~eets the runtime contract: `
- C → `no-device no bundled Vulkan ~orageBuffer8BitAccess" }] }`
- D → `no-device no bundled Vulkan ~ROR_INITIALIZATION_FAILED }`

**用真机 6 方法序列排除 A/B**：`Query→GetDeviceInfo→SetPriority→GetTimestamp×2→close` 正是
`tu_knl_darwin.cc:2573` 的 `dw_open_connection()`（Query `:285`、GetDeviceInfo `:289`、SetPriority `:313`）
+ `tu_knl_darwin.cc:2663-2666` 的两次 GetTimestamp + `:2678` `dw_close_connection()`。
而那两次 GetTimestamp 位于 `if (result == VK_SUCCESS)` 内（`:2657-2668`，`tu_physical_device_init` 之后）
⇒ **枚举那次 `tu_physical_device_init` 成功**，`tu_knl_darwin_load` 走到 `list_addtail`（`:2686`）返回 `VK_SUCCESS`
⇒ `vkEnumeratePhysicalDevices` 成功 ⇒ **A、B 排除**。
**D（vkCreateDevice）也排除**：`:2678` 注释写明 "the device takes the slot again in device_init"，
创建设备会再开一次 user client，而真机"没有第二次 open"。
**保留 C（floor）与 D 之前的 host 侧步骤**（`device.rs:581` 再查一次 floor、`:1588-1598` `description()`）。

**Q2：Mesa 侧 `vkEnumeratePhysicalDevices` 返回 INITIALIZATION_FAILED 的全部路径**
（若 A 成立，只能走这些）：
- `vk_instance.c:484 vk_common_EnumeratePhysicalDevices` → `:462-476 enumerate_physical_devices`（**首次调用才惰性枚举**）
  → `:448-465 enumerate_physical_devices_locked`：驱动 `enumerate` 的返回值**原样交回**；`VK_ERROR_INCOMPATIBLE_DRIVER`
  被吞掉（`:452-456`）后转走 DRM 路径（`:459-464`）→ 可能变成 **SUCCESS + 0 台**（即候选 B）。
- Turnip：`tu_knl.cc:371 tu_enumerate_devices`（Darwin 分支 `:400-410`）→ `tu_knl_darwin.cc:2567 tu_knl_darwin_load`：
  - `:2570` 开了 `KHR_display` → INITIALIZATION_FAILED
  - `:275` `IOServiceOpen` 失败；`:282` 隧道 selector 不可用；`:293` Query/GetDeviceInfo 失败
  - `tu_physical_device_init`：`tu_device.cc:1734`（gen 不支持）、`:1752`（cache UUID）
  - 其它后端（Darwin 不编译）：`tu_knl.cc:385`（/dev/kgsl-3d0 open）、`:510`（DRM stat）
- ash 两段式（`ash/src/prelude.rs:45-64`）：`:53` 的**第一次 count-only 调用**就 `.result()?`，
  把任何非 SUCCESS（含 INCOMPLETE）直接变 `Err`；`:57-63` 的第二次只在 INCOMPLETE 时重试，
  最后由 `set_vec_len_on_success` 要求 SUCCESS（`prelude.rs:19-25`）。
  ⇒ 惰性枚举只在**第一次 count-only 调用**上发生，INITIALIZATION_FAILED 也只能从那里出来。

**Q3：floor 与 vkCreateDevice 的文本**（若 A 不成立）：
`physical.check()` 返回 `floor::BelowFloor`（`instance.rs:351-353`→`floor.rs:1112 check_for`→`:1315 decide_for`），
桥接层打成 `"runtime floor: {why:?}"`；`BelowFloor`/`Missing` 都派生 Debug（`floor.rs:966`、`:886`），
所以是结构体文本（`Missing::Feature { structure, member }`、`Missing::Limit { name, device, needed }`、
`Missing::MemoryType { flags }`、`Missing::QueueFamily`、`Missing::TimeDomain("…")`、`Missing::Extension(name)`）。
`Device::new` 的失败打成 `"device creation: {why:?}"`：`Error::BelowFloor(..)`（`device.rs:581`，floor 再查一次）、
`Error::Translation{..}`（`device.rs:1588-1598` 的 `description()`）、或
`Error::Vulkan { call: "vkCreateDevice", .. }`（`device.rs:793`）。以上**没有一句**是 49 字符，
也**没有一句**带 `VK_`/`Vulkan devices:` 前缀 —— 都排除题面字面串。

## 3. floor 逐项清单 + A650 判断（Q4）

清单（`floor.rs`）：版本 `VERSION=1.3`（`:16`）；instance 扩展只用 surface（`:20`，presentation=false 时不计）；
device 扩展 = robustness2 / calibrated_timestamps / line_rasterization（swapchain 被过滤，`:30-36`+`:1322-1331`）；
**67 个 REQUIRED feature**（`:490-649`）+ 条件 PORTABILITY（`:654`，仅当设备列 `VK_KHR_portability_subset`）；
**17 项 limits**（`:1606-1712`）；queue family 需 GRAPHICS|COMPUTE 且 `timestampValidBits>=36`（`:274`，`:1365-1375`）；
内存类型 PRIVATE=`DEVICE_LOCAL`、SHARED=`HOST_VISIBLE|HOST_COHERENT|HOST_CACHED`、RING=`DEVICE_LOCAL|HOST_VISIBLE|HOST_COHERENT`
（`:294-311`，`:1377`→`choose :1541`）；time domain = DEVICE + `HOST_DOMAIN`（`:39`，`:1380-1384`；macOS 下
`HOST_DOMAIN=CLOCK_MONOTONIC_RAW`，`times.rs:105`）。

A650（Turnip 源码推算；标"未确认"的需 `vkGetPhysicalDeviceFeatures2`/`…Properties2` 探针）：

| 项 | A650 状态 | 依据 |
|---|---|---|
| version | 满足（Turnip 1.3/1.4 声明） | `tu_device.cc` supported_api_version；未逐字核对，未确认 |
| queue family | 满足：GRAPHICS\|COMPUTE，timestampValidBits=48≥36 | `tu_device.cc:1651-1669` |
| limits | 满足：descriptor 上限 16,777,216；samplers 65,536；workgroup 2048 / [1024,1024,1024]；color 8；frag out 8；timestampComputeAndGraphics/standardSampleLocations 均 true | `tu_device.cc:969`（`MAX_SET_SIZE/(4*16)`）、`tu_descriptor_set.h:29`、`freedreno_layout.h:390`、`:1171`、`:1221-1231`、`:1265`、`:1213`、`:1272,:1286`；`threadsize_base=64,max_waves=16` 默认 `freedreno_dev_info.py:108` |
| 内存类型 | 满足：`types[0]=D\|HV\|HC`（PRIVATE/RING），`types[1]=D\|HV\|HC\|HCACHED`（SHARED，仅 `has_cached_coherent_memory` 时建） | `tu_device.cc:1764-1780`；该位 = `dw.params.flags & NativeAdrenoParamsOwnedCoherent`（`tu_knl_darwin.cc:2622`），位值 2（`Adreno740/NativeAdrenoABI.h:49`），真机 Query flags=0x2 ⇒ 成立 |
| 扩展 | 满足：line_rasterization=`!is_a702`、robustness2=true、calibrated_timestamps 由 darwin load 覆写为 `clock_available` | `tu_device.cc:244,270,212`；`tu_knl_darwin.cc:2669`；真机 ticks 递增 |
| features（67） | 66 项硬编码 true（`tu_device.cc:428-570`，`tessellationShader/depthBiasClamp/shaderTessellationAndGeometryPointSize=!is_a702`）；**唯一失配：`storageBuffer8BitAccess = props.storage_8bit`（`:505`）= false**，因为 `storage_8bit` 只在 a7xx_base 置 true（`freedreno_devices.py:771`），A650 用 `[a6xx_base, a6xx_gen3]`（`:519-521`） | `floor.rs:536` 要求 `vulkan12.storage_buffer8_bit_access` ⇒ **BelowFloor**。核对方法：探针查 `VkPhysicalDeviceVulkan12Features.storageBuffer8BitAccess` |
| features（16bit） | 满足：`storage_16bit=True`（`freedreno_devices.py:203` a6xx_gen3） | `tu_device.cc:484`，`floor.rs:535` |
| time domains | 未确认：`CLOCK_MONOTONIC_RAW` 是否在 `vk_common_GetPhysicalDeviceCalibrateableTimeDomainsKHR` 的结果里，取决于 `vk_device_get_timestamp(NULL, CLOCK_MONOTONIC_RAW, …)` 是否 SUCCESS（`vk_physical_device.c:296-311`） | 探针查 `vkGetPhysicalDeviceCalibrateableTimeDomainsEXT` |
| portability | 不适用（Turnip 不列 `VK_KHR_portability_subset`） | `tu_device.cc` 扩展表；未确认 |

## 4. 一句话结论

枚举那一步**成功**了（真机 Query/GetDeviceInfo/SetPriority/GetTimestamp×2/close 是
`tu_knl_darwin.cc:2573-2678` 的成功路径，两次 GetTimestamp 只在 `tu_physical_device_init` 返回 SUCCESS 后执行），
真正卡住的是 `NativeMetalBridge.rs:153` 的 floor：A650 的 Turnip 恒报
`VkPhysicalDeviceVulkan12Features.storageBuffer8BitAccess = false`（`tu_device.cc:505` + `freedreno_devices.py:519-521,771`），
而 runtime 把它列进必选项（`floor.rs:536`），于是返回
`no bundled Vulkan device meets the runtime contract: runtime floor: BelowFloor { missing: [Feature { … "storageBuffer8BitAccess" }] }`；
题面的 `"Vulkan devices: VK_ERROR_INITIALIZATION_FAILED"` 不是这份源码的逐字输出（该路径的真实文本是 98 字符的结构体 Debug）。

## 附：判读用指纹（下次跑机直接比）

| 现场日志行 | 对应失败点 |
|---|---|
| `no-device Vulkan devices: Vu~ROR_INITIALIZATION_FAILED }` | 枚举 `vkEnumeratePhysicalDevices` 返回非 SUCCESS |
| `no-device no bundled Vulkan ~eets the runtime contract: ` | 枚举成功但 0 台设备 |
| `no-device no bundled Vulkan ~orageBuffer8BitAccess" }] }` | floor（本审计预测） |
| `no-device no bundled Vulkan ~ROR_INITIALIZATION_FAILED }` | `vkCreateDevice` 失败 |
