# Mesa/Turnip/ash 枚举路径审计（dagu a650，iOS 17.7.11）

只读审计。源码 = `UniXNU/.cache/mesa-work`（26.2.0-devel，工作区有本地改动）+ `~/.cargo/registry/src/index.crates.io-*/ash-0.38.0+1.3.281`。
插件侧参考 `UniXNU/drivers/AdrenoMetal`（框架仓，未修改）+ `UniXNU/.cache/gpu-reference/metal2vulkan`。

## 1. 枚举真正执行了什么（时间序，全部 file:line = 代码事实）

1. `vkCreateInstance` → `tu_CreateInstance`。只做表接线，不碰 IOKit：
   `tu_device.cc:1963-1977`（`try_create_for_drm = tu_physical_device_try_create`、`enumerate = tu_enumerate_devices`、`destroy = tu_destroy_physical_device` 三者**无条件**赋值，Darwin 也一样）。
2. 第一次 `vkEnumeratePhysicalDevices(inst, &count=0, NULL)` → `vk_instance.c:484` `vk_common_EnumeratePhysicalDevices`
   → `enumerate_physical_devices` `vk_instance.c:468-480`（`enumerated` 缓存标志在 `:473/:476`）
   → `enumerate_physical_devices_locked` `vk_instance.c:446-465`：先调 `instance->physical_devices.enumerate`（`:450`），
   `result != VK_ERROR_INCOMPATIBLE_DRIVER` 就直接 `return result`（`:451-452`）——**Darwin 正常路径在此返回，不会走 DRM 分支**。
3. `tu_enumerate_devices` `tu_knl.cc:371`；Darwin 分支 `:399-405`：只有 `tu_knl_darwin_load(instance)` 一次调用 + 一条 `TU_DEBUG(STARTUP)` 日志，**没有别的失败点**。
4. `tu_knl_darwin_load` `tu_knl_darwin.cc:2567`：
   - `:2569-2571` `if (enabled_extensions.KHR_display) return vk_errorf(VK_ERROR_INITIALIZATION_FAILED, "I can't KHR_display")` ← 唯一“不碰 IOKit 就 INITIALIZATION_FAILED”的枚举出口；
   - `:2573` `dw_open_connection(instance)`；
   - `:2581` `vk_zalloc` 一个 `tu_physical_device`；`:2595` `dev_id.chip_id = info->chip_id`；`:2622` `has_cached_coherent_memory = !!(dw.params.flags & NativeAdrenoParamsOwnedCoherent)`；`:2641` heap；`:2655` `instance->knl = &darwin_knl_funcs`；
   - `:2657` `tu_physical_device_init(device, instance)`；
   - `:2662-2671` **仅当 `result == VK_SUCCESS`** 才做两次 `NativeAdrenoMethodGetTimestamp`（`:2663`/`:2665`），据此置 `KHR/EXT_calibrated_timestamps`（`:2669-2670`）；
   - `:2679` `dw_close_connection()`（**无条件**，成功也关）；
   - `:2680-2685` 失败则 `mesa_loge` + `vk_free` + `return result`；
   - `:2686` `list_addtail(&device->vk.link, &instance->vk.physical_devices.list)`；`:2687` `return VK_SUCCESS`。
5. `dw_open_connection` `tu_knl_darwin.cc:255-311`：`:267` `IOServiceGetMatchingService`（失败 → `:270` **VK_ERROR_INCOMPATIBLE_DRIVER**）、`:272` `IOServiceOpen`（失败 → `:274-277` INITIALIZATION_FAILED）、`:279` selector 探测（失败 → `:282` INITIALIZATION_FAILED）、`:285` `NativeAdrenoMethodQuery`、`:289` `GetDeviceInfo`（失败 → `:293` INITIALIZATION_FAILED）、`:313` `SetPriority`、`:317-341` status page 映射。
6. `tu_physical_device_init` `tu_device.cc:1674`：`:1678` `fd_dev_name()` 查不到 chip → INCOMPATIBLE_DRIVER；`:1735-1737` `fd_dev_gen` 不支持 → INITIALIZATION_FAILED；`:1751-1753` cache UUID 生成失败 → INITIALIZATION_FAILED；`:1764-1806` 内存类型表（`:1770` 起 `has_cached_coherent_memory` 时追加 `DEVICE_LOCAL|HOST_VISIBLE|HOST_COHERENT|HOST_CACHED`）；`:1823` `vk_physical_device_init`（`vk_physical_device.c` 恒 `return VK_SUCCESS`）；`:1832-1834` 扩展/feature/props 填充。
7. 回到 `vk_common_EnumeratePhysicalDevices`：列表里 1 个设备 → `vk_outarray_append_typed`（宏定义 `vk_util.h:255-257`）→ `vk_outarray_status` `vk_util.h:185-190`。
8. ash `Instance::enumerate_physical_devices` `ash-0.38/src/instance.rs:496-500` → `read_into_uninitialized_vector` `src/prelude.rs:45-64`：**两段式**，`:53` 第一次（count-only）`.result()?`，`:57-63` 第二次带数组。
9. 结论：`pPhysicalDevices` 为 1 个设备时，两次调用都返回 `VK_SUCCESS`，`enumerate_physical_devices()` 返回 `Ok(vec![dev])`。

### 观测到的 1 次 open + 2×GetTimestamp + clientClose 对应哪一步
`tu_knl_darwin_load:2573`→`:2679`。而且 `:2662` 的 `if (result == VK_SUCCESS)` 证明 `tu_physical_device_init` 成功、`result` 此后不再被赋值（`:2679-2687` 无写 `result`）⇒ **`tu_knl_darwin_load` 必然返回 `VK_SUCCESS`**（代码事实）。因此这次 trace 之后 Mesa 侧没有剩余失败点。

### “无第二次 open”的含义（代码事实）
`vkCreateDevice` → `tu_CreateDevice` `tu_device.cc:2788` → `device_init` = `darwin_device_init` `tu_knl_darwin.cc:2345`，它第一件事就是 `dw_open_connection`（`:2350`）。**任何 `vkCreateDevice` 都会产生第二次 open。** 所以“无第二次 open” ⟺ `vkCreateDevice` 从未被调用。

## 2. 三个假设的判定

### A. ash 把 count-only 的 VK_INCOMPLETE 当 Err 上抛 —— **机制成立，前提不成立（结论：不成立）**
- 机制真实：`prelude.rs:53` 的 `.result()?` 会把第一次调用的任何非 SUCCESS 直接上抛；`prelude.rs:11-21` 的 `result()` 只对 `SUCCESS` 放行。
- 但 count-only 调用**恒返回 SUCCESS**：`vk_util.h:171-180` 中 `data == NULL` 时 `cap = UINT32_MAX`；`vk_util.h:255-257` 宏“无条件 wanted_len++，未满则 filled_len++”；`vk_util.h:185-190` 只有 `filled_len < wanted_len` 才是 INCOMPLETE。`data==NULL` ⇒ 两者恒等 ⇒ SUCCESS，且 `*count` 被正确写成设备数。
- 并且即使真返回 INCOMPLETE，ash 上抛的是 `vk::INCOMPLETE`；`metal2vulkan-runtime` 侧是 `map_err(Error::vulkan("vkEnumeratePhysicalDevices"))`（`crates/metal2vulkan-runtime/src/instance.rs:186-188`），**任何实现都不会把它改写成 INITIALIZATION_FAILED**（`Error::Vulkan` 原样保存 `vk::Result`，`error.rs:36-41`）。

### B. Darwin 分支在 load 之后还有别的失败点 —— **不成立（代码事实）**
- `tu_knl.cc:399-405` 只有一次调用 + 一条日志。
- `tu_knl_darwin.cc:2679` 之后只有 `:2680-2685` 的失败返回（其条件被 `:2662` 的 GetTimestamp 观测排除）和 `:2686-2687` 的入链 + 返回 SUCCESS。
- 枚举路径不会调用 `destroy_physical_devices`（它只在 `vk_instance.c:459` 的 DRM 分支里，Darwin 走不到，见 C）。

### C. INCOMPATIBLE_DRIVER 的 fall-through —— **结构存在，但 Darwin 上必然产出“0 个设备 + SUCCESS”，不可能产出 INITIALIZATION_FAILED（结论：不成立，但有独立风险）**
- `try_create_for_drm` 在 Darwin 也被赋值（`tu_device.cc:1974-1975`），所以 `vk_instance.c:450-453` 的 fall-through 结构真实存在；`try_create_for_drm` 指向 `tu_physical_device_try_create`（`tu_knl.cc:416`）。
- 但 `enumerate_drm_physical_devices_locked` `vk_instance.c:414-441` 第一步就是 `drmGetDevices2`；该构建无 libdrm，`util/libdrm.h:114-117` 的桩**返回 -ENOENT** ⇒ `max_devices < 1` ⇒ `:417-418` 直接 `return VK_SUCCESS`（0 个设备）。`destroy_physical_devices`（`:459`）不可达。
- 危险后果（独立 bug）：`tu_knl_darwin_load` 因 `IOServiceGetMatchingService` 失败而返回的 `VK_ERROR_INCOMPATIBLE_DRIVER`（`tu_knl_darwin.cc:270`）会被**吞成“枚举成功、零设备”**，并置 `enumerated = true`（`vk_instance.c:476`）——之后即使驱动就绪，这个 instance 也永远看不到设备，且外部只看到“设备数为 0”。

## 3. “Vulkan devices: VK_ERROR_INITIALIZATION_FAILED” 这串文本的取证（关键）

- 该字符串的唯一产出点（全仓唯一字面量）：`UniXNU/drivers/AdrenoMetal/bridge/NativeMetalBridge.rs:150`
  `instance.physical_devices().map_err(|e| format!("Vulkan devices: {e:?}"))?`
  调用者：`NativeMetalObjects.rs:180 nmb_device_open` → `:188 crate::open(...)` → 失败进 `:190-196`（`SHENG_DIAG=1` 时 `:192 eprintln!` 打印**完整** error）。
- `physical_devices()` 是 `Result<_, Error>`，`e:?` 是 `#[derive(Debug)]` 的 `Error::Vulkan { call, result }`（`error.rs:23,36-41`），Debug 形如
  `Vulkan { call: "vkEnumeratePhysicalDevices", result: ERROR_INITIALIZATION_FAILED }`（ash 的枚举名表**无 `VK_` 前缀**，`ash-0.38/src/vk/enums.rs:3012`）。
- 二进制取证（部署件 `UniXNU/build/adreno-metal-plugin/NativeAdrenoMetal.bundle`，12-03 07:21，晚于源码 07:05）：
  | 字符串 | 插件二进制 | libvulkan_freedreno.dylib |
  |---|---|---|
  | `Vulkan devices: ` | 1 | 0 |
  | `VK_ERROR_INITIALIZATION_FAILED` | **0** | 1（Mesa `string_VkResult` 表） |
  | `I can't KHR_display` / `no external-method selector...` / `NativeAdreno: tu_physical_device_init failed` | 0 | 各 1 |
  → dylib 与本份 mesa-work 源码一致（这些 INITIALIZATION_FAILED 分支都在里面）；但**插件二进制里根本不存在 `VK_ERROR_INITIALIZATION_FAILED` 这个字面量**，它的 Rust 代码无法合成带 `VK_` 前缀的名字。
- 因此：`nmb_last_error()` 的原文不可能是 49 字符的 `Vulkan devices: VK_ERROR_INITIALIZATION_FAILED`；观测到的应是“`Vulkan devices: ` + 两段式 Debug（远超 63）”，被 `streamText` 的 63 字符上限（`NativeAdrenoUserTest.h:187-193`）截断，或来自更旧的插件构建/人工转写。**这条证据目前不足以定位**。

## 4. 最可能的 3 个根因（含判别实验）

### R1（最可能，与“无第二次 open”自洽）：不是枚举失败，而是**物理设备过不了 runtime floor**，于是 `vkCreateDevice` 从未发生
- 事实链：`NativeMetalBridge.rs:151-176`，枚举成功后在 `:153 physical.check()` 逐项校验（`instance.rs:351-355` → `floor.rs:1112-1125` → `decide_for` `floor.rs:1315+`：`apiVersion >= 1.3`、`DEVICE_EXTENSIONS` 四项、`REQUIRED` 特性、limits、GRAPHICS|COMPUTE 队列族、`timestampValidBits`）；全部失败则 `:176` 返回 `no bundled Vulkan device meets the runtime contract: ...`，**从不调用 `Device::new`（`floor.rs` 之后才会 `vkCreateDevice`）**。
- 与观测一致：一次 open（枚举）、clientClose、无第二次 open、无 CreateQueue、无 BO。
- 不一致：这条路径的文字前缀是 `no bundled Vulkan device meets the runtime contract: runtime floor: ...`，不是 `Vulkan devices:`。⇒ 需要用 R2 的实验把两种情形区分开。
- 实验（一次真机）：临时把 `NativeMetalBridge.rs:150-153` 改成先 `NBLOG`/写 `timing.log` 打印 `physicals.len()`，以及 `physical.check()` 的 `Err`（`format!("{why:?}")` 全文）；同时保留 `nmb_device_open` 的 `:192` eprintln。看到 `physicals.len()==1` + floor 缺项 ⟹ R1 成立。

### R2（很可能是“证据污染”，必须先排除）：设备上跑的插件/日志与本地 12-03 07:21 的构建不一致
- 依据：`VK_ERROR_INITIALIZATION_FAILED` 不在本地插件二进制里（见 §3 表）；`I can't KHR_display` 等分支只在 dylib 里——说明 dylib 是这份源码，但**插件那串文本对不上**。
- 实验：`SHENG_DIAG=1` 下重跑一次，抓 `NativeMetalObjects.rs:192` 的 `device-open refused: <完整 error>` 与 `timing.log`；同时比对设备上 `libvulkan_freedreno.dylib` 的 UUID/`tu_darwin_frame_build_id()`（`tu_knl_darwin.cc:2200` 附近，`TU_BUILD_ID_OVERRIDE`）与构建目录里的 dylib。若设备上的 dylib UUID ≠ 本地 07:21 构建 ⇒ 直接解释所有矛盾。

### R3（若字符串真的来自 `Vulkan devices:`）：则 `vkEnumeratePhysicalDevices` 确实返回了非 SUCCESS，Mesa 侧**只剩 3 个可能出口，且全部在 Query 之前**
- 出口只有：`tu_knl_darwin.cc:2570`（KHR_display）、`:275`（IOServiceOpen 失败）、`:282`（selector 探测失败）、`:293`（Query/GetDeviceInfo 失败）。
- `:2570` 已被代码排除：`enabled_for`（`instance.rs:290-321`）只启用 `floor::INSTANCE_EXTENSIONS`（`floor.rs:20`，且 `presentation=false` 时剔除 `VK_KHR_surface`，`:297-300`）+ `OPTIONAL_INSTANCE_EXTENSIONS`（`floor.rs:24`，Turnip 不宣告 `VK_KHR_portability_enumeration`）+ 调用方传入（bridge 传 `&[]`）；`DRIVERS=[]` ⇒ `direct=false`（`:311`）。Turnip 也只在 `VK_USE_PLATFORM_DISPLAY_KHR` 下宣告 `KHR_display`（`tu_device.cc:129-131`）。
- `:275/:282/:293` 与“观测到 Query/GetDeviceInfo/2×GetTimestamp + clientClose”直接互斥（这些调用都在其后）。
- 结论：R3 在本份源码下**无法与 trace 共存**；若日志真的显示 `Vulkan devices:` 前缀，只可能是**另一次**（另一个 `VkInstance`/另一次 nmb_device_open）的枚举，而那次没有产生 IOKit 痕迹（例如 `IOServiceGetMatchingService` 返回 0 → `:270` INCOMPATIBLE_DRIVER → 被 C 的 DRM 兜底吞成 0 设备，注意这仍不会显示 INITIALIZATION_FAILED）。
- 实验：在 `dw_open_connection` 的三个 `vk_startup_errorf` 前各加一条 `mesa_logi("DW-ERR %s", ...)`，并在 `:270` 前加一条；fork 后统计每进程 `dw_open_connection` 进入次数。若出现 `DW-ERR` ⇒ 确认是早期出口。

## 5. 代码事实 vs 推断

- **代码事实**：§1 全部行号；A/B/C 判定；`GetTimestamp` 只在 `result==SUCCESS` 时发生且之后 `result` 不再被改写；`vkCreateDevice` 必然产生第二次 open；`drmGetDevices2` 桩返回 -ENOENT ⇒ DRM 兜底恒 SUCCESS/0 设备；`enabled_for` 不会启用 `KHR_display`；二进制 strings 表。
- **推断（未确认）**：R1 是真实断点（与观测一致性最好，但文字前缀不符）；插件/设备版本不一致（取决于设备上的实际 dylib UUID）；`streamText` 63 字符截断导致文本“看起来完整”。
- **未确认**：设备镜像里插件与 dylib 的具体构建、`nmb_last_error` 的原始字节长度；观测到的 trace 是否属于同一进程/同一 `VkInstance`。
