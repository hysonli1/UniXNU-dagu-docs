# Turnip ↔ 内核 ABI 对账报告（A650 / dagu / iPadOS 17.7.11）

只读分析，未修改任何被跟踪文件，未执行 build，未触碰 `out/`。
所有 `文件:行` 均为**本工作区当前 HEAD** 的行号；标注 `【code_fact】` 的是直接读到的代码/注释原文，`【inference】` 是从这些事实推出的判断。

## 0. 证据文件清单（本文引用的路径都是真实存在的）

| 角色 | 路径 | 说明 |
|---|---|---|
| 用户态真机驱动 | `UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc` | Turnip darwin 后端（2688 行） |
| 官方 ABI 头（**真源头**） | `UniXNU/drivers/Adreno740/NativeAdrenoABI.h` | Turnip `#include "NativeAdrenoABI.h"`（`tu_knl_darwin.cc:21`），不是 `drivers/AdrenoMetal/` 下的文件；`drivers/AdrenoMetal/` 只是 include 路径提供方（`NativeAdrenoUserTest.h:15`） |
| 我们的 ABI 头 | `UniXNU-dagu/package/Gpu/service/A650Abi.h` | 自称"整体替换为官方 ABI"，需核对 |
| 我们的分派 | `UniXNU-dagu/package/Gpu/service/A650UserClient.cpp` | `run`/`runInner`/`externalMethod` |
| 我们的服务端 | `UniXNU-dagu/package/Gpu/service/A650Publish.cpp` | `newUserClient`、Query/DeviceInfo 回填 |
| 我们的 BO arena | `UniXNU-dagu/package/Gpu/service/A650BoArena.{h,cpp}` | 物理段、SMMU 映射、descriptor |
| 参考实现（跑通的 XNU 驱动） | `UniXNU/drivers/Adreno740/NativeAdreno*.cpp` | 同一 ABI 的**已实现**版本，本文用来确定语义 |
| 参考实现的真机记录 | `UniXNU/docs/zh/devices/alioth-bangbang0822.md` | 同 OS build、同一 ABI 的 open/type 记录 |

> 注意：`NativeAdrenoABI.h` 的文件头自称 "version 1"（`tu_knl_darwin.cc:3` 注释也写 version 1），但枚举值是 `NativeAdrenoAbiVersion = 2`（`NativeAdrenoABI.h:14`）。**以代码为准：v2**。这是注释陈旧，不是 ABI 差异。

---

## 1. 结论摘要（每条一句话 + 证据）

1. **方法号 1..20 与官方完全一致，20 个线记录（含我们尚未实现的 16/19/20）逐字段、逐偏移、逐尺寸一致**；机械比对 28 对同名结构体，零布局差异（`NativeAdrenoABI.h:16-38` vs `A650Abi.h:34-53`、`:260-289`）。【code_fact】
2. **`type=0x1` 那条连接不是 Turnip**：Turnip 打开 `IOAcceleratorES` 时传的 type 是 `0x4147`（`tu_knl_darwin.cc:261,263,272`）；type 1 是**原生 IOGPU 库**（`NativeAdrenoPublish.cpp:1324-1326`）。【code_fact】
3. **我们比参考实现宽松**：`MakeUserClient` 对**任何** type 都发连接（`A650Publish.cpp:118-159`，只有 `0x4147` 被额外记账/限流），而参考实现对非 `0x4147` 一律 `kIOReturnUnsupported`（`NativeAdrenoPublish.cpp:1326-1330`）。这就是那条 IBM 级噪声的来源。【code_fact】＋【inference 因果】
4. **BoImport 的 `address` 是"调用者 task 里的用户 VA"，且不是 Turnip 自己 `vkAllocateMemory` 的 BO**，而是 `VK_EXT_external_memory_host` 里应用交给它的 host 指针（`VkImportMemoryHostPointerInfoEXT::pHostPointer`，`tu_device.cc:3718-3726` → `tu_knl_darwin.cc:1235-1261`）。【code_fact】
5. **BoImport 在 XNU 上的正确实现路径已由参考实现给出**：`IOMemoryDescriptor::withAddressRange(addr, bytes, dir|kIOMemoryMapperNone[|kIOMemoryPersistent], task_t)` + `prepare()` + 逐页 `getPhysicalSegment(..., kIOMemoryMapperNone)` 建物理段（`NativeAdrenoMemory.cpp:353-361,375-412`）。【code_fact】
6. **GetSurfaceGen 只在 `Params.flags & (1<<4) SubmitManifestSeed` 时才被 Turnip 调用**（`tu_knl_darwin.cc:1475`）；gen 的来源是"该 surface（按导入 BO 的 first/mid/last 物理页 + 长度识别）每被一次**完整** manifest 以 WRITE 覆盖就 +1"，高位 32 bit 是"跟踪失效纪元"（`NativeAdrenoSubmit.cpp:1482-1541`）。【code_fact】
7. **manifest 的 `pages_and_flags` 不是"标志在低位、页数从 bit1/bit2 起"**：低 30 位就是页数（bit0 起），bit30=READ、bit31=WRITE（`NativeAdrenoABI.h:179-181`、`tu_knl_darwin.cc:1563-1565,1616`、参考内核 `NativeAdrenoUserClient.cpp:471-473`）。我们 `A650UserClient.cpp:539-543` 的注释与校验假设是**错的**，且我们完全忽略 `HasCpuTags` 决定的 16 B/24 B 双布局（我们按 4080 固定解析）。【code_fact】
8. **`offset_pages` 相对 BO 基址**（页粒度、BO 内偏移），不是 iova、也不是绝对物理页（`NativeAdrenoABI.h:190`、`tu_knl_darwin.cc:1548-1556`、参考内核 `NativeAdrenoUserClient.cpp:474`）。【code_fact】
9. **不建议支持 `type=0x1`**：参考实现在真机上明确拒绝它，且"只被打开 type 1、没有插件"的对照机 170 s 无崩溃（`NativeAdrenoPublish.cpp:1326-1330`、`alioth-bangbang0822.md:549,557`）；要支持它等于实现整套 `IOGPUDeviceUserClient`（`_work/modules/gpu/agx-abi.md:145,156` 仍标 ⚠️）。【code_fact】＋【inference 取舍】
10. **真正卡住我们的不是 ABI 结构不一致**（已排除），而是三件事：`BoImport`/`GetSurfaceGen` 未实现（`A650UserClient.cpp:671-677`）、manifest 双布局未实现（`:527-552`）、以及对任意 open type 发连接（`A650Publish.cpp:118-159`）。【code_fact】

---

## 2. 逐问回答

### 问 1：方法号、结构体精确布局、与 `A650Abi.h` 的差异

#### 1.1 方法号（`NativeAdrenoABI.h:16-38`，`A650Abi.h:34-53`）

| 号 | 官方名 | 我方名 | 输入 | 输出 |
|---|---|---|---|---|
| 1 | `NativeAdrenoMethodQuery` | `kMethodQuery` | 无（0 B） | `Params` 24 |
| 2 | `NativeAdrenoMethodBoAlloc` | `kMethodBoAlloc` | `BoAlloc` 16 | `BoAllocReply` 8 |
| 3 | `NativeAdrenoMethodBoMap` | `kMethodBoMap` | `BoMap` 32 | `BoMapReply` 8 |
| 4 | `NativeAdrenoMethodBoFree` | `kMethodBoFree` | `BoFree` 8 | 无 |
| 5 | `NativeAdrenoMethodSubmit` | `kMethodSubmit` | `Submit` 3104 | `SubmitReply` 8 |
| 6 | `NativeAdrenoMethodWaitFence` | `kMethodWaitFence` | `WaitFence` 16 | 无 |
| 7 | `NativeAdrenoMethodGetTimestamp` | `kMethodGetTimestamp` | 无 | `Timestamp` 8 |
| 8 | `NativeAdrenoMethodGetStatus` | `kMethodGetStatus` | 无 | `Status` 16 |
| 9 | `NativeAdrenoMethodSetMetadata` | `kMethodSetMetadata` | `Metadata` 80 | 无 |
| 10 | `NativeAdrenoMethodGetMetadata` | `kMethodGetMetadata` | `Metadata` 80 | `Metadata` 80 |
| 11 | `NativeAdrenoMethodCreateQueue` | `kMethodCreateQueue` | `Queue` 8 | `QueueReply` 8 |
| 12 | `NativeAdrenoMethodCloseQueue` | `kMethodCloseQueue` | `Queue` 8 | 无 |
| 13 | `NativeAdrenoMethodBoCpuMap` | `kMethodBoCpuMap` | `BoCpuMap` 8 | `BoCpuMapReply` 16 |
| 14 | `NativeAdrenoMethodBoCpuUnmap` | `kMethodBoCpuUnmap` | `BoCpuUnmap` 16 | 无 |
| 15 | `NativeAdrenoMethodGetDeviceInfo` | `kMethodGetDeviceInfo` | 无 | `DeviceInfo` 64 |
| 16 | `NativeAdrenoMethodBoImport` | `kMethodBoImport` | `BoImport` 16 | `BoAllocReply` 8 |
| 17 | `NativeAdrenoMethodSetPriority` | `kMethodSetPriority` | `Priority` 8 | 无 |
| 18 | `NativeAdrenoMethodNote` | `kMethodNote` | `Note` 128 | 无 |
| 19 | `NativeAdrenoMethodSubmitManifest` | `kMethodSubmitManifest` | `SubmitManifest` **4080** | `SubmitReply` 8 |
| 20 | `NativeAdrenoMethodGetSurfaceGen` | `kMethodGetSurfaceGen` | `SurfaceGenQuery` 8 | `SurfaceGenReply` 8 |

【code_fact】编号完全相同；`kVersion = 2` 相同（`A650Abi.h:23`，`NativeAdrenoABI.h:14`）。
参考实现把这张表固化成 `IOExternalMethodDispatch table[20]`，selector 就是上表号（`NativeAdrenoPublish.cpp:1173-1192`）。【code_fact】

#### 1.2 精确布局（偏移 / 类型 / 尺寸）

**`Params`（Query 回复，24 B）** — `NativeAdrenoABI.h:40-46`
```
+0  u32 abi_version      +4  u32 input_bits
+8  u32 output_bits      +12 u32 flags
+16 u64 max_bo_bytes                       => 24
```
flags 位：`HostImport=1`，`OwnedCoherent=2`，`MemoryPressure=4`，`SubmitManifest=8`，`SubmitManifestSeed=16`，`StatusPage=32`（`NativeAdrenoABI.h:48-53`）。【code_fact】

**`BoAlloc` / `BoAllocReply`（16 / 8 B）** — `NativeAdrenoABI.h:55-62`
```
+0  u64 bytes            +8  u32 align_log2（12..24）
+12 u32 contiguous（1=一段连续物理）        => 16
BoAllocReply: +0 u64 handle                 => 8
```
断言 `sizeof(BoAlloc)==16`（`NativeAdrenoABI.h:232`）。【code_fact】

**`BoImport`（16 B，回复是 `BoAllocReply` 8 B）** — `NativeAdrenoABI.h:66-69`
```
+0  u64 address（4 KiB 对齐，调用者 VA）
+8  u64 bytes（4 KiB 整数倍，<= max_bo_bytes）  => 16
```
注释明确："Pins [address, address+bytes) of the CALLING task … they keep the caller's own CPU mapping and cache mode … An imported BO has no CPU-map token."（`NativeAdrenoABI.h:63-65`）【code_fact】→ 这条注释就是问 2 的答案来源之一。

**`SubmitBuffer`（24）/ `Submit`（3104）** — `NativeAdrenoABI.h:84-96`
```
SubmitBuffer: +0 u64 handle  +8 u64 iova  +16 u64 bytes(4 的倍数)
Submit: +0 u32 buffer_count(1..128) +4 u32 reserved(0)
        +8 u64 queue(0 或已打开的 id) +16 u64 wait_fence
        +24 u64 wait_timeout_ns     +32 SubmitBuffer buffers[128]   => 32+3072=3104
```
断言 `sizeof(Submit)==32+24*128`（`NativeAdrenoABI.h:240`）。【code_fact】

**`SubmitAccess`（24）/ `SubmitAccessLegacy`（16）/ `SubmitManifest`（4080）** — `NativeAdrenoABI.h:183-200`
```
SubmitAccessLegacy: +0 u64 handle  +8 u32 offset_pages  +12 u32 pages_and_flags   => 16
SubmitAccess:       +0 u64 handle  +8 u32 offset_pages  +12 u32 pages_and_flags
                    +16 u64 cpu_tag                                             => 24
SubmitManifest: +0    Submit base（3104，精确前缀）
                +3104  u32 manifest_flags
                +3108  u32 access_count（0..40）
                +3112  u64 manifest_seq
                +3120  SubmitAccess accesses[40]（40*24=960）               => 4080
```
断言：`sizeof(SubmitAccess)==24`（`:236`）、`sizeof(SubmitManifest)==4080`（`:237`）、
`sizeof(SubmitAccessLegacy)==16`（`:235`）、`16*60 == 24*40`（`:251-252`）。【code_fact】
→ **4080 B 输入 + 8 B 隧道头 = 4088 ≤ 4096**，正好塞进 Turnip 的内联隧道缓冲（`tu_knl_darwin.cc:227-230`）。【code_fact】

**`SurfaceGenQuery`（8）/ `SurfaceGenReply`（8）** — `NativeAdrenoABI.h:201-206`
```
Query: +0 u64 handle（**来自 BoImport 的**客户端 BO handle；注释原文 "client BO handle from BoImport"）
Reply: +0 u64 gen（((u64)overflow_gen<<32)|entry_gen；未跟踪/未映射为 0）
```
【code_fact】

**`Timestamp`（8）/ `DeviceInfo`（64）** — `NativeAdrenoABI.h:110-112,158-171`
```
Timestamp: +0 u64 ticks
DeviceInfo: +0 u32 chip_id  +4 u32 gmem_bytes  +8 u64 gmem_base
            +16 u64 uche_trap_base  +24 u64 va_start  +32 u64 va_size
            +40 u32 highest_bank_bit  +44 u32 ubwc_swizzle
            +48 u32 macrotile_mode  +52 u32 ubwc_version
            +56 u32 flags  +60 u32 reserved               => 64
```
断言 `==64`（`:227`）。`DeviceInfo.flags`：`ClientIova=1`（客户端自选 BO 地址）、`CachedCoherent=2`（`:154-157`）。【code_fact】

**`Metadata`（80）/ `BoCpuMap`（8）/ `BoCpuMapReply`（16）/ `BoCpuUnmap`（16）** — `NativeAdrenoABI.h:97-125`
【code_fact，字段与偏移见下差异表，均一致】

#### 1.3 与 `A650Abi.h` 的逐字段比对结果

用脚本把两个头文件的 `struct` 全部抽出、去注释、类型名归一（`UINT64→uint64_t` 等）后逐字段比较：**28 对同名结构体中 23 对逐字相同，4 对只差"我方引用了自己的类型名/常量名"**（`Submit.buffers[]`、`SubmitManifest.base/accesses[]`、`Metadata.text[]`、`Note.words[]`），字段顺序、字段类型、数组长度、总尺寸全部一致；第 28 对（`NativeAdrenoSharedStatus` ↔ `SharedStatus`）因命名前缀未被脚本配对，人工逐字段核对亦一致。完整表见 §3。【code_fact，结论推算自机械比对】

唯一**结构性缺失**（不是不一致，而是我方少一条断言）：官方有"legacy/新布局等长"断言 `16*60 == 24*40`（`NativeAdrenoABI.h:251-252`），我方没有等价断言（`A650Abi.h:260-289` 里 `SubmitAccessLegacy` 与 `SubmitAccess` 各自断言，但没有乘积相等断言）。【code_fact】

#### 1.4 结论：ABI 结构体不是问题

**"方法号/结构体尺寸不匹配导致选择器 2 被误判"这个假设，被本节排除**：`BoAlloc` 在两边都是 16 B（`A650Abi.h:261` / `NativeAdrenoABI.h:232`），Turnip 也按 16 B 发（`tu_knl_darwin.cc:1159-1161`）。那条 `BadArgument` 是**别的客户端按别的 ABI**打进来的（见问 5）。【code_fact】

---

### 问 2：BoImport 的 `address` 到底是什么，内核侧该怎么把它变成 GPU BO

#### 2.1 `address` 的语义

- 【code_fact】官方 ABI 注释：`address` = "Pins **[address, address+bytes) of the CALLING task**"（`NativeAdrenoABI.h:63-66`）⇒ **调用者 task 的用户态虚拟地址**，不是物理地址、不是 iova、不是内核 VA。
- 【code_fact】参考实现取值方式：`core_->importBo(&request, current_task(), &reply)`，注释 "The pages belong to the task making this call (an external method runs in the caller's context)."（`NativeAdrenoPublish.cpp:1139-1148`）⇒ 用 `current_task()`，不要用 `owningTask` 缓存。
- 【code_fact】Turnip 传入的指针来自 `VK_EXT_external_memory_host`：`darwin_bo_init_host()` 的 `pointer` 参数（`tu_knl_darwin.cc:1235`），源头是 `VkImportMemoryHostPointerInfoEXT::pHostPointer`（`tu_device.cc:3718-3726`），并且必须在 4 KiB 对齐、`allocationSize` 也是 4 KiB 倍数（`tu_device.cc:3722-3723`）。
- 【inference】**这块内存不是 Turnip 自己 `vkAllocateMemory` 出来的 BO**。Turnip 自己的 `vkAllocateMemory` 走 `darwin_bo_alloc` → `BoAlloc`+`BoMap`（`tu_knl_darwin.cc:1159-1184`），那条路径根本不用 BoImport。走 BoImport 的只有 host import 路径，它 pin 的是**应用/IOSurface 那一侧的页**（函数头注释原文："the kernel pins the caller's pages (an IOSurface's) as a BO"，`tu_knl_darwin.cc:1225-1227`）。
- 【code_fact】Turnip 侧对 import 的 BO **不做 BoCpuMap**：它直接 `bo->map = pointer; bo->never_unmap = true;`（`tu_knl_darwin.cc:1288-1290`），也没有 token（`bo->darwin_token = 0`，`:1287`）。与 ABI 注释"no CPU-map token"一致。【code_fact】

#### 2.2 正确的内核实现路径（照抄参考实现即可）

参考实现的 `NativeAdrenoMemory::importTask` 是**唯一有真机验证**的 XNU 路径（`NativeAdrenoMemory.cpp:362-421`）：

1. 【code_fact】先 `withAddressRange` 建描述符（`NativeAdrenoMemory.cpp:353-361`）：
   ```cpp
   const IOOptionBits options = direction | kIOMemoryMapperNone;
   IOMemoryDescriptor *range =
       IOMemoryDescriptor::withAddressRange(address, bytes, options | kIOMemoryPersistent,
                                            static_cast<task_t>(task));
   // 失败再退一次不带 kIOMemoryPersistent 的
   ```
   注释解释了为什么要 `kIOMemoryPersistent`：否则 import 释放时会在 `vm_deallocate` 里卡住渲染线程（`:348-350`）。
2. 【code_fact】`range->prepare()` pin 页；若返回 `KERN_PROTECTION_FAILURE(2)`（只读映射，例如 mapped file / 常量段），用 `kIODirectionOut` 重建并标记只读（`:379-388`）。
3. 【code_fact】逐 4 KiB 取物理段并**合并相邻段**：
   ```cpp
   for (offset = 0; offset < bytes; offset += 4096) {
       IOByteCount length = 0;
       addr64_t pa = imported_->getPhysicalSegment(offset, &length, kIOMemoryMapperNone);
       ... 检查 pa 4 KiB 对齐、length>=4096、pa 在 output_bits 范围内 ...
       相邻则延长上一段，否则新开一段（NativeAdrenoPhysicalSpan{offset, pa, 4096}）
   }
   ```
   （`:398-412`）。`kIOMemoryMapperNone` 是必须的，否则拿到的是 mapper 的映射地址而不是物理地址。
4. 【code_fact】拿到 `spans_[]` 之后，剩下的就是我们已经有的"SMMU 映射 + GPU 段表"路径（`NativeAdrenoUserClient.cpp:337-346` 调 `vm` 映射；我方对应 `A650BoArena::MapExtents`，`A650BoArena.h:127`）。
5. 【code_fact】释放时必须 `descriptor->complete()` + `release()`，**绝不能 `IOFree` 调用方的页**——对比 `A650BoArena::FreeExtents`（`A650BoArena.cpp:124-139`）只释放自己 `IOMallocContiguous` 的页。
6. 【code_fact】参考实现还会拒绝"映射到 pool 页"的区间（`NativeAdrenoMemory.cpp:404-408`）；我们没有 pool，可以省，但要保留"页必须属于调用者 pmap"这个语义（由 `withAddressRange(task)` 天然保证）。

需要的 include（参考实现 `NativeAdrenoMemory.cpp:7-10` + 我方 `A650BoArena.cpp:8`）：
`<IOKit/IOMemoryDescriptor.h>`（`withAddressRange`/`prepare`/`getPhysicalSegment`）、
`<kern/task.h>`（`task_t`、`current_task()`）、
`<IOKit/IOLib.h>`（`IONewData`/`IOMalloc`）、
以及 XNU 的 `<IOKit/IOTypes.h>`（`IOOptionBits`/`IOByteCount`）——后者已由 `IOMemoryDescriptor.h` 带入。【code_fact，来自可编译的参考源】

- 【inference】**不要**用 `vm_map` 自己查页拼物理地址：用户 PTE 可能未 wire、可能被 COW/压缩，权限也不对；`prepare()` 才是"wire + 固定"的受支持入口，而且它给你统一的 `getPhysicalSegment` 语义（`withAddressRanges(physical)` 走的是另一条 `kIOMemoryTypePhysical64` 分支，见 `A650BoArena.cpp:150-161`，不要和 import 混用）。
- 【code_fact】我方目前 `BoImport` 落到 `default`，直接 `kIOReturnUnsupported`（`A650UserClient.cpp:671-677`），且 `Params.flags` 里**没有**宣告 `HostImport`（`A650Publish.cpp:520-521`，注释写明"HostImport(16) / SubmitManifest(19) / SurfaceGen(20) 仍未实现，**不宣告**"）⇒ Turnip 在 `tu_knl_darwin.cc:1249-1250` 提前返回 `VK_ERROR_INVALID_EXTERNAL_HANDLE`，所以 dагу 现在**根本走不到 BoImport**。

---

### 问 3：GetSurfaceGen 的语义

#### 3.1 Turnip 何时调用

- 【code_fact】`tu_darwin_query_surface_gen()` 一进门就检查 `dw.params.flags & NativeAdrenoParamsSubmitManifestSeed`（=bit4），没有就直接返回 0、**不发 IPC**（`tu_knl_darwin.cc:1471-1476`）；有才发 `NativeAdrenoMethodGetSurfaceGen`（`:1480-1483`）。
- 【code_fact】它的唯一调用者不是 Turnip 自己，而是桥接层：`NativeBridgeMetalFrontend.mm:6941-6942` 把 `tu_darwin_query_surface_gen` 作为 hook 交给 m2v（`nmb_device_set_turnip_surface_gen_hook`）。Turnip 只负责把 `mem->bo->darwin_handle` 塞进去（`tu_knl_darwin.cc:1477-1479`）。
- 【code_fact】条件是"这个 VkDeviceMemory 已经有 `bo` 且有 `darwin_handle`"，否则返回 0（`:1477-1479`）。
- 【inference】因为 bit4 由内核宣告，**dagu 今天没宣告 bit4，所以这条路径是死代码**（`tu_darwin_supports_submit_manifest` 同样的逻辑见 `:1465-1468`）。

#### 3.2 请求/回复字段

- 【code_fact】请求 `{u64 handle}`：注释原文 "client BO handle from **BoImport**"（`NativeAdrenoABI.h:201-203`）。
- 【code_fact】回复 `{u64 gen}` = `((u64)overflow_gen << 32) | entry_gen`，注释 "0 if untracked/unmapped"（`NativeAdrenoABI.h:204-206`）。

#### 3.3 gen 的来源与单调性

- 【code_fact】内核侧只对**导入的** BO 有意义：`getSurfaceGen` 先 `find(handle)`，要求 `mapped_state && memory.imported()`，否则返回 `kIOReturnSuccess` 且 `gen=0`（`NativeAdrenoUserClient.cpp:421-429`）。
- 【code_fact】然后用 `vm_->describeSurfaceTarget(mapped, &target)` 算出 **first_pa / mid_pa / last_pa / byte_len**（`:429-430`）——也就是"按物理身份识别这块 surface"，不是按 handle。
- 【code_fact】gen 只在 `recordSurfaceWrites()` 里递增：`if (++e.gen == 0) { e.gen = 1; bumpSurfaceGenOverflow(); }`（`NativeAdrenoSubmit.cpp:1508-1511`）；而 `recordSurfaceWrites()` 只在一次提交里、且 manifest **complete 且无 partial alias** 时被调用（`:1494-1500`，调用点 `:991`，参数 `job->writes_complete` 来自 `vm->collectWriteTargets(...)`，`:989`）。
- 【code_fact】`overflow_gen`（`surface_gen_overflow_`）在以下任一情况 +1：表被 reset（`:1482-1487`，初始化 `overflow_=1`）、GPU 重启/重放（`:1473`）、`markPreemptDead`（`:1479`）、条目被淘汰/溢出（`:1526`）、gen 回绕（`:1510`）。
- 【code_fact】未命中表时返回 `overflow<<32`（**非 0**），只有在 detached/poisoned/无页时返回 0（`:1532-1541`）。
- 【inference】**期望的性质**：在同一 overflow 纪元内，同一 surface 的 `entry_gen` 单调不减、只在"这次提交写了它"时变化；任何 `overflow<<32` 的变化都意味着"跳过判断不可信，必须当作内容已变"。所以 `gen` 不是"每次 Submit 全局递增"，而是**每 surface 一份、由该 surface 自己的写访问驱动**。
- 【code_fact】`offset`/`size` 的页换算在 Turnip 侧：`off_p = e->offset >> 12`，`end_p = ceil((offset+size)/4096)`，并 clamp 到 `bo->size>>12`（`tu_knl_darwin.cc:1549-1556`）。
- 【未确认】m2v 侧把"gen 不变"直接当成"可以跳过这一帧的读回/合成"的具体判据，源码不在本仓库（只有 hook 名），见 §5。

#### 3.4 给 dagu 的最小实现选择

- 【inference】方案 A（安全）：实现为"总是 `kIOReturnSuccess` + `gen=0`"（= untracked），且**不宣告 bit4** ⇒ Turnip 连 IPC 都不发，行为等价于今天，零风险。
- 【inference】方案 B（有用）：在 manifest 处理里维护一张 8~16 槽的表（key = 导入 BO 的 first/mid/last pa + bytes），仅当 `HasManifest && Complete && 无 reason` 且该 access 带 WRITE 时 `gen++`；`overflow` 在 BoFree/manifest 不完整/poison 时 +1。这就是参考实现的算法，可以直接照搬（`NativeAdrenoSubmit.cpp:1482-1541`）。

---

### 问 4：SubmitManifest 的使用条件与 manifest 位布局

#### 4.1 标志从哪来、Turnip 何时打开

链路（全部 `code_fact`）：

1. 内核在 `Query` 的 `Params.flags` 里放 bit3 `SubmitManifest`（`NativeAdrenoABI.h:51`）与 bit4 `SubmitManifestSeed`（`:52`）。
2. Turnip 存下 `dw.params`（`tu_knl_darwin.cc:285`），对外暴露 `tu_darwin_supports_submit_manifest()` = `!!(flags & bit3)`（`:1465-1468`）。
3. 桥接层拿到非 0 就 `nmb_device_set_darwin_submit_manifest(gDevice, true)`（`NativeBridgeMetalFrontend.mm:6935-6937`）。
4. 应用按 `VK_STRUCTURE_TYPE_DARWIN_SUBMIT_ACCESS_MANIFEST_UNIXNU` 填 `vk_darwin_submit_access_manifest`（`vulkan/runtime/vk_queue.h:270,289-298`），经 `tu_submit_set_manifest()`（`tu_queue.cc:571-578`）进 `darwin_submit_set_manifest()`（`tu_knl_darwin.cc:1524-1607`）。
5. 真正发 IPC 的条件：`use_manifest = (flags & bit3) && submit->has_manifest`（`tu_knl_darwin.cc:2169-2171`）；成立就发方法 19，否则发方法 5（`:2219-2221`）。**manifest 是"per-submission 可选"，不是全局开关**。

#### 4.2 两种线布局：由 `manifest_flags.HasCpuTags`(bit2) 决定

- 【code_fact】Turnip 的判断：`kernel_has_seed = (flags & bit4) != 0`（`:2184`）。
  - **bit4 存在** → 一定置 `HasCpuTags` 位，按 **40 × 24 B** `SubmitAccess` 发（`:2187-2197`）。
  - **bit4 不存在（只有 bit3）** → 不置 `HasCpuTags`，按 **60 × 16 B** `SubmitAccessLegacy` 打包（`:2199-2214`）。
- 【code_fact】参考内核正是按 bit2 选布局的（`NativeAdrenoUserClient.cpp:443-469`，注释 `:456-458`），并把 `pages_and_flags` 解成 `pages = v & 0x3fffffff`、`acc = (v>>30)&3`（`:471-473`）。

#### 4.3 `pages_and_flags` 的位布局（**修正我方的错误假设**）

- 【code_fact】`NativeAdrenoAccessPageCountMask = 0x3fffffffu`（`NativeAdrenoABI.h:181`），`NativeAdrenoAccessFlagRead = 1u<<30`、`Write = 1u<<31`（`:179-180`）⇒ **页数占 bit[29:0]（从 bit0 开始），bit30/31 是读写标志**。
- 【code_fact】用户态构造处完全一致：`dst.pages_and_flags = (uint32_t)cnt_p | acc_bits;`（`tu_knl_darwin.cc:1616`），其中 `acc_bits` 只可能是 `1u<<30` / `1u<<31`（`:1562-1565`），页数合并时用 `prev_acc = v & ~mask` 保留标志（`:1582`）。
- 【code_fact】内核侧同样的解码：`pages = v & mask; acc = (v>>30)&3`（`NativeAdrenoUserClient.cpp:471-473`），`acc` 为 0 就判非法（`:477`）。
- 【code_fact】**我方 `A650UserClient.cpp:539-543` 的注释是错的**（"页数在 bit1 起、还是 bit2 起我们没有证据"），而且我们只校验 `offset_pages*4096 < bo_bytes`，**完全不看页数**，比参考实现宽松（参考实现要求 `off_bytes<=bytes && len_bytes<=bytes-off_bytes` 且 `pages!=0 && acc!=0`，`NativeAdrenoUserClient.cpp:474-481`）。

#### 4.4 `offset_pages` 是否相对 BO 基址

- 【code_fact】是。官方注释 "4 KiB page offset into BO"（`NativeAdrenoABI.h:190`）。
- 【code_fact】Turnip 侧 `off_p = e->offset >> 12`，`e->offset` 是 `VkDeviceMemory` 内的偏移，并被 clamp 到 `bo->size>>12`（`tu_knl_darwin.cc:1549-1553`）；`e->memory` 被转成 `mem->bo->darwin_handle` 作为 `handle`（`:1540-1544,1597-1601`）。
- 【code_fact】参考内核 `off_bytes = offset_pages<<12`，并与 `e->memory.bytes()` 比较（`NativeAdrenoUserClient.cpp:474-481`）⇒ 相对 BO 基址，不是 iova。

#### 4.5 manifest 的其它校验（我们缺的）

- 【code_fact】参考实现拒绝 `access_count > (has_cpu_tags?40:60)`、`base.reserved != 0`、`manifest_flags & ~KnownMask`（`NativeAdrenoUserClient.cpp:444-448`）。
  `KnownMask = 0x0000ff07`（`NativeAdrenoABI.h:176`）。
- 【code_fact】`complete = HasManifest && (flags & Complete) && reasons==0`（`NativeAdrenoUserClient.cpp:453`）——**任何 reason 位都让 complete 变 false**（与 Turnip 侧 `:2169-2184` 的 `chunk_split` 处理对齐：切块时 Turnip 主动清 complete 并置 reason）。
- 【code_fact】`cpu_tag` 的用途（不是我们消费的内容，而是"能否跳过 CPU cache 维护"的凭据）：参考内核把 `cpu_tag` 与上一次 clean 的 tag、以及页区间比较，相同就跳过 cache clean（`NativeAdrenoVm.cpp:690-740`，`last_cleaned_cpu_tag`）。ABI 注释给出编码 `bit63=1 | ((cpu_gen & 0x7fffffff)<<32) | seed`（`NativeAdrenoABI.h:192`）。⇒ 我方**可以把它当不透明 token**（只做相等比较），不必解析。
- 【code_fact】我方完全不看 `HasCpuTags`（`A650UserClient.cpp:533`，按 4080 固定解析，`DAGU_ABI_IN` 要求 `structureInputSize == sizeof(SubmitManifest)`，宏在 `:268-274`）⇒ 若哪天只宣告 bit3 而不宣告 bit4，Turnip 会按 60×16 发，我们会**把 16 B 记录当 24 B 读**（越界读到下一个 handle 的高位/序号），这是**真实的 ABI 危险**，不是理论问题。

---

### 问 5：`type=0x1` 那个客户端是谁，我们该不该支持

#### 5.1 Turnip 传给 `IOServiceOpen` 的 type

- 【code_fact】默认服务名 `"IOAcceleratorES"`（`tu_knl_darwin.cc:260-261`），默认 open type **`0x4147`**（`:263`），调用 `IOServiceOpen(service, mach_task_self(), open_type, &dw.conn)`（`:272`）。
- 【code_fact】`type_text`（`TU_DARWIN_OPEN_TYPE`）可覆盖；只有服务名是 `NativeAdrenoGpuPublished` 时才默认 0（`:262,264-266`）。
⇒ **Turnip 正常路径永远是 `0x4147`，不会是 0x1**。【code_fact】

#### 5.2 0x1 是哪一层的客户端

- 【code_fact】参考驱动注释原文："The open type the Adreno plugin passes to `IOServiceOpen` ('AG'); it lets the driver tell the plugin from the **original IOGPU library (type 1 plus an API value)** and from any other client of the accelerator."（`NativeAdrenoPublish.cpp:91-92`）
- 【code_fact】更明确的一处："**The original IOGPU library opens the accelerator with type 1** (and an API value in the upper bits) for an `IOGPUDeviceUserClient`, which this driver is not; refuse it cleanly."（`NativeAdrenoPublish.cpp:1324-1326`）
- 【code_fact】同 OS build 的真机记录：backboardd 依次打开 **type 1**、`0x4147`、`0x4148`（`alioth-bangbang0822.md:549`，另见 `:552`）。
- 【inference ⇒ 判据 1】**层级**：type 1 属于 **Apple 自家 IOGPU/Metal 用户态栈**（`IOGPUDevice` → `IOGPUDeviceUserClient`，类名/方法名清单见 `_work/modules/gpu/agx-abi.md:54-70`），不是 Turnip、不是我们的插件、不是打点。

#### 5.3 用 `in=0 / out=536` 做判据：它不可能是 Turnip

| 判据 | Turnip 的事实（带行） | `in=0/out=536` 是否吻合 |
|---|---|---|
| open type | `0x4147`（`tu_knl_darwin.cc:263,272`） | ✗（0x1） |
| **第一个** IPC 是什么 | `Query`，`in=0`、`out=sizeof(Params)=24`（`:285`） | ✗（out 536≠24） |
| BoAlloc 的输入/输出尺寸 | `in=16`、`out=8`（`:1159-1161` 的 `BoAlloc` + `BoAllocReply`） | ✗（in 0≠16，out 536≠8） |
| BoAlloc 的前置条件 | 必须先有 `Query` 和 `darwin_allocate_iova` 成功（`:1153-1161`），且 `Query` 失败就关连接（`:286-293`） | ✗（这条连接**只**发了一次调用就关，`_work/reports/open5-rootcause.md:127-130`） |
| 尺寸是否存在于我方/官方 ABI | 我方最大**输出**是 `Metadata` 80 / `DeviceInfo` 64 / `SubmitReply` 8（`A650Abi.h:221,136,118`） | ✗（536 任何记录都不是） |

- 【inference】`structureInputSize=0` 但确实是一次真实调用 ⇒ 参数走的是 `IOExternalMethodArguments::scalarInput`（scalar 输入不算 structureInput）。这是**推断**，依据是 `IOExternalMethodArguments` 区分 scalar/structure 两组字段；本工作区没有 XNU 头可引行号（见 §5.5 第 2 条）。
- 【code_fact 转引】该次连接的完整现场（原始 `seg-*.txt` 不在本工作区，转引 `_work/reports/open5-rootcause.md:123-130`）：
  ```
  250.812603  === IOServiceOpen: AGXDeviceUserClient (type=0x1) ===
  250.832709  run() exit  BoAlloc depth=0 pid=235 -> 0xe00002c2 BadArgument
  250.852647  externalMethod() raw: selector=2 in=0 out=536 words=[00000000 …]
  250.871706  externalMethod 2 (BoAlloc) -> 0xe00002c2
  250.891461  CLOSE how=clientClose pid=235 type=0x1 … calls=1 methods=[BoAlloc]
  ```
  ⇒ 它是**主动 close**（`clientClose`），不是 `clientDied`；pid 记的是 235（任务描述里的 "pid 58 / clientDied" 与这份转引不一致，见 §5 未确认清单第 1 条）。【code_fact 转引】
- 【code_fact】我们返回 `BadArgument` 的确切原因：`DAGU_ABI_IN(0, abi::BoAlloc, in)` 要求 `structureInputSize == 16`（宏 `A650UserClient.cpp:268-274`，用例 `:467`），实测 0 ⇒ 立刻 `kIOReturnBadArgument`；输出侧 `536 != 8` 也会命中（`:468`, `A650Abi.h:262`）。与"`bytes=0`/`contiguous>1`"无关（那条第 341 行都走不到）。
- 【inference】**结论**：这条连接 100% 不是 Turnip。它是同一进程里 Apple IOGPU 栈按自己 ABI 打进来的一次探测/初始化调用，撞在我们的记录式 v2 ABI 上必然失败——**而且任何实现都不可能同时满足两边**（selector 2 在两边都是 BoAlloc，但输出 8 vs 536、输入 16 vs scalar）。

#### 5.4 我们该不该支持它

**判断依据（按强度排序）**

1. 【code_fact】参考实现**明确拒绝**：`if (type != NativeAdrenoPluginOpenType) { ... return kIOReturnUnsupported; }`（`NativeAdrenoPublish.cpp:1326-1330`），并把 type 记进 `foreign_opens`/`foreign_type`（`:1328-1329`）。
2. 【code_fact】真机对照：**没有插件**时 backboardd "opens **only** the accelerator's type 1" 且 170 s 无一次崩溃（`alioth-bangbang0822.md:557`）；有插件时才会去开 `0x4147/0x4148`（`:549,557`）。⇒ **拒绝 type 1 不会毁掉 backboardd**，它会退回软件渲染（同文档 `:523` 的"software-rendering fallback"）。
3. 【code_fact】那条 type=1 连接只调了一次就自己 close（§5.3）⇒ 它没有重试循环，拒绝它不会造成雪崩。
4. 【code_fact】支持它 = 实现整套 `IOGPUDevice`/`IOGPUDeviceUserClient`（47 槽 provider + 资源/fence 机器），至今 selector 编号仍标 ⚠️ 未反汇编（`_work/modules/gpu/agx-abi.md:145-146,156`）。这与"ABI 对齐"不是一个量级的工作。
5. 【code_fact】我们的单 GPU 地址空间契约：只有 `0x4147` 的连接会占 `gPluginClientsLive` 槽（`A650Publish.cpp:146-152`）。type 1 现在**不占槽但照样拿到连接**，能白拿 BO（同一 arena，`A650UserClient.cpp:466-476` 不检查 type），既有噪声也有资源风险。

**结论【inference】**：**不要支持 type 1**。正确做法与参考实现对齐：
- 在 `MakeUserClient`（`A650Publish.cpp:118-159`）里，把"打点类型"分支（`(type>>16)==0x4147 && (type&0xffff)`，参考实现 `NativeAdrenoPublish.cpp:1234-1280`）放在最前，然后 `if (type != 0x4147 && type != 0x4148) return kIOReturnUnsupported;`。
- `0x4148`（handoff-only 连接）按参考实现只给受限能力（`NativeAdrenoPublish.cpp:1318-1322`），我们没实现 handoff 就一并拒绝。
- 拒绝前**记一行日志**（谁、type、pid），否则真机上无从判断 backboardd 是否因被拒而改变路径。
- 建议用 boot-arg 包一层（例如 `gpu-foreign-open=0|1`），方便真机 A/B：**这一步必须真机验证**（见 §4）。

#### 5.5 未确认/无法在本工作区确证的两点

- 【未确认】selector 2 + 536 B 输出在 Apple `IOGPUDeviceUserClient` 里对应哪个方法：需要 iPadOS 的 `IOGPUFamily` 二进制里 `IOExternalMethodDispatch` 表，本工作区没有该二进制，也没有已反汇编的选择子表（`agx-abi.md:156` 仍标 ⚠️）。
- 【未确认】XNU `IOUserClient::externalMethod` 对 `checkStructureInputSize` 的处理到底是"0=不检查"还是"必须相等"：本工作区**没有 XNU 源码**（只有可编译的调用点 `NativeAdrenoPublish.cpp:1173-1192` 和我方等价实现）。不影响 5.3 的结论（输出 536≠8 在任何语义下都被拒）。

---

## 3. 与我们 `A650Abi.h` 的差异表

### 3.1 线记录（wire records）：**零差异**

| # | 结构体 | 官方（`NativeAdrenoABI.h`） | 我方（`A650Abi.h`） | 偏移/尺寸 | 结论 |
|---|---|---|---|---|---|
| 1 | `Params` | `:40-46`，5 字段 | `:60-66`，5 字段 | 24 | ✅ 一致 |
| 2 | `BoAlloc` | `:55-59` | `:77-81` | 16（`:232` / `:261`） | ✅ |
| 3 | `BoAllocReply` | `:60-62` | `:82-84` | 8 / 8 | ✅ |
| 4 | `BoImport` | `:66-69`（`address`,`bytes`） | `:85-88` | 16 / 16 | ✅ |
| 5 | `BoMap` | `:70-77`（6 字段） | `:89-96` | 32 / 32 | ✅ |
| 6 | `BoMapReply` | `:78-80` | `:97-99` | 8 | ✅ |
| 7 | `BoFree` | `:81-83` | `:100-102` | 8 | ✅ |
| 8 | `SubmitBuffer` | `:84-88` | `:105-109` | 24 | ✅ |
| 9 | `Submit` | `:89-96`，`buffers[128]` | `:110-117`，`buffers[kMaxBuffers=128]` | 3104 / 3104 | ✅（仅常量名不同） |
| 10 | `SubmitReply` | `:103-105` | `:118-120` | 8 | ✅ |
| 11 | `WaitFence` | `:106-109` | `:121-125` | 16 | ✅ |
| 12 | `Timestamp` | `:110-112` | `:127-129` | 8 | ✅ |
| 13 | `Status` | `:148-151` | `:130-134` | 16 | ✅ |
| 14 | `Metadata` | `:97-102`，`text[64]` | `:136-142` | 80 | ✅ |
| 15 | `BoCpuMap` | `:113-115` | `:144-146` | 8 | ✅ |
| 16 | `BoCpuMapReply` | `:116-120` | `:147-151` | 16 | ✅ |
| 17 | `BoCpuUnmap` | `:121-125` | `:152-157` | 16 | ✅ |
| 18 | `Priority` | `:129-132` | `:167-170` | 8 | ✅ |
| 19 | `Note` | `:137-141`，`words[30]` | `:171-176` | 128 | ✅ |
| 20 | `Queue` | `:142-144` | `:159-161` | 8 | ✅ |
| 21 | `QueueReply` | `:145-147` | `:162-165` | 8 | ✅ |
| 22 | `SubmitAccessLegacy` | `:183-187` | `:189-193` | 16 | ✅ |
| 23 | `SubmitAccess` | `:188-193` | `:194-199` | 24 | ✅ |
| 24 | `SubmitManifest` | `:194-200`（3104+4+4+8+960） | `:200-208`（同） | 4080 / 4080 | ✅ |
| 25 | `SurfaceGenQuery` | `:201-203` | `:209-211` | 8 | ✅ |
| 26 | `SurfaceGenReply` | `:204-206` | `:212-215` | 8 | ✅ |
| 27 | `DeviceInfo` | `:158-171`（12 字段） | `:221-235`（12 字段） | 64 / 64 | ✅ |
| 28 | `SharedStatus` | `NativeAdrenoSharedStatus:216-228` | `SharedStatus:245-257` | 64 | ✅（我方未实现映射） |

**尺寸断言对照**：官方 22 条（`NativeAdrenoABI.h:227-253`）↔ 我方 24 条（`A650Abi.h:260-289`，多出 `Params`/`BoAllocReply`/`BoMapReply`/`BoFree`/`SubmitReply`/`Priority`/`Note` 等）。数值全部一致；**唯一缺的是一条**：官方 `16*60 == 24*40` 的"双布局等长"断言（`NativeAdrenoABI.h:251-252`）。【code_fact】
**方法号**：1..20 完全一致（§1.1）。**版本**：都是 2。**open type 常量**：我方 `kPluginOpenType = 0x4147`（`A650Abi.h:57`）与参考实现 `NativeAdrenoPluginOpenType = 0x4147`（`NativeAdrenoPublish.cpp:93`）一致。【code_fact】

### 3.2 行为/语义（**真正的不一致都在这里**）

| # | 项目 | 官方/参考实现 | 我方 | 影响 |
|---|---|---|---|---|
| A | 非插件 open type | `kIOReturnUnsupported`（`NativeAdrenoPublish.cpp:1326-1330`） | 任意 type 都发连接，只有 `0x4147` 记账（`A650Publish.cpp:118-159`） | `type=0x1` 拿到 v2 连接并必然 BadArgument；不占槽也能白拿 BO |
| B | BoImport | 已实现（`NativeAdrenoMemory.cpp:362-421`） | 未实现，`kIOReturnUnsupported`（`A650UserClient.cpp:671-677`）；`Params.flags` 不宣告 HostImport（`A650Publish.cpp:520-521`） | Turnip `VK_EXT_external_memory_host` 不可用；IOSurface no-copy 走不通 |
| C | GetSurfaceGen | 已实现，按导入 surface 的物理身份计代（`NativeAdrenoUserClient.cpp:421-431`） | 未实现（`A650UserClient.cpp:671-677`）；不宣告 bit4 → Turnip 不调用（`tu_knl_darwin.cc:1475`） | 现在无害；若宣告 bit4 就立刻暴露 |
| D | SubmitManifest 双布局 | 按 `HasCpuTags` 选 40×24 / 60×16（`NativeAdrenoUserClient.cpp:443-469`） | 固定 40×24，`structureInputSize` 必须 == 4080（`A650UserClient.cpp:531`, 宏 `:268-274`） | 若只宣告 bit3 不宣告 bit4，Turnip 发 60×16 → 我们**错位解析** |
| E | manifest 校验强度 | `flags & ~KnownMask`、`base.reserved`、`access_count<=max`、`pages>0`、`acc>0`、`len_bytes<=bytes-off`（`NativeAdrenoUserClient.cpp:444-481`） | 只查 `access_count<=40`、`offset_pages*4096 < bo_bytes`（`A650UserClient.cpp:533,542-543`），**不查页数/长度/权限位即不查 flags 掩码** | 比参考宽松（安全面），且**页数被我方丢弃** |
| F | `pages_and_flags` 位布局的注释 | 低 30 位页数、bit30/31 读写（`NativeAdrenoABI.h:179-181`） | 注释自称"没有证据"（`A650UserClient.cpp:539-541`） | 注释错误，需要改；否则会继续影响后续实现 |
| G | 状态页 | 通过 `IOConnectMapMemory64(NativeAdrenoStatusPageType)` 提供（`NativeAdrenoABI.h:210-228`），bit5 宣告 | 常量抄了，注释写"方法 21"（`A650Abi.h:73,237-257`），**没有方法 21**、也没映射 | 文档缺陷：ABI 里不存在方法 21，bit5 是 IOConnectMapMemory64 的 type |
| H | `Priority` 语义 | `foreground==3` 拒绝（`NativeAdrenoUserClient.cpp:407`） | 只记录，不校验（`A650UserClient.cpp:656-663`） | 无害（Turnip 自己不会发 3，`:217-220` 只发 0/1/2） |
| I | 队列 | `queue < queue_capacity_` 且 active（`NativeAdrenoUserClient.cpp:487-489`） | 8 个槽位记账（`A650Abi.h:29`，`A650UserClient.cpp:607-629`） | 语义近似，Turnip 只用 queue 0 |

---

## 4. 建议的实现顺序

### 4.1 立刻可做（纯本地逻辑，不需要真机）

1. **拒绝外来 open type**（最小、收益最大）：`A650Publish.cpp:118-159` 加类型门；打点分支（`(type>>16)==0x4147 && (type&0xffff)`）先返回（参考 `NativeAdrenoPublish.cpp:1234-1280`），然后 `type != 0x4147 && type != 0x4148 → kIOReturnUnsupported` 并 log。**风险点**：dagu 的插件加载路径尚未跑通（从不 Submit），拒绝后 backboardd 只剩软件回退——但今天 type 1 也拿不到任何有效服务，所以是**持平或更好**。用 boot-arg 包一层以便真机回退。
2. **修正 `A650Abi.h` 的注释缺陷**：`kParamsStatusPage`（`:73`）与方法 21 的描述（`:237-257`）改成"IOConnectMapMemory64 的 type = 'STAT'，不存在方法 21"；`A650UserClient.cpp:539-543` 的位布局注释改成"bit[29:0] 页数、bit30 R、bit31 W"，并把页数/长度/权限位校验补上（对齐 `NativeAdrenoUserClient.cpp:471-481`）。
3. **manifest 双布局**：`kMethodSubmitManifest` 里按 `manifest_flags & HasCpuTags` 选 40×24 或 60×16 解析；同时校验 `flags & ~0x0000ff07`、`base.reserved`、`pages>0`、`acc>0`、`len_bytes <= bytes-off_bytes`。**并且只在同时宣告 bit3+bit4 时才允许 Turnip 用 24 B 布局**（这是最省事的组合：宣告 3|4，Turnip 永远发 40×24，`tu_knl_darwin.cc:2184-2197`）。
4. **给 `A650Abi.h` 补 `16*60 == 24*40` 断言**（照抄 `NativeAdrenoABI.h:251-252`）。
5. **`GetSurfaceGen` 最小实现**：`kIOReturnSuccess` + `gen = 0`（untracked 语义，`NativeAdrenoABI.h:206`），这样即使将来宣告 bit4 也不会 BadArgument。**在 BoImport 落地前不要宣告 bit4。**

### 4.2 需要真机验证

6. **BoImport 落地**（工作量最大）：`current_task()`（`NativeAdrenoPublish.cpp:1140-1148`）→ `withAddressRange(+kIOMemoryPersistent)`（`NativeAdrenoMemory.cpp:353-361`）→ `prepare()`，`KERN_PROTECTION_FAILURE` 时退 `kIODirectionOut` 只读（`:380-388`）→ 逐页 `getPhysicalSegment(kIOMemoryMapperNone)` 建段（`:398-412`）→ 复用 `MapExtents`（`A650BoArena.h:127`）；`Free` 走 `descriptor->complete()+release()`，**绝不** `IOFree`（对比 `A650BoArena.cpp:124-139`）。落地后再把 `Params.flags |= HostImport`（`A650Publish.cpp:521`）。
   真机要看的四件事：① 只读页（常量/mapped file）是否触发 `KERN_PROTECTION_FAILURE` 分支；② `kIOMemoryPersistent` 是否真的消除 `vm_deallocate` 卡顿（参考实现 `:348-350` 的 int-233/234 事故）；③ 导入大块（scanout 级，>16 MiB）的段数是否超 `kMaxExtents=2048`（`A650BoArena.h:37`）；④ `clientClose` 时释放顺序（先 unmap SMMU、再 complete descriptor、最后 release）会不会再触发 pmap 断言。
7. **验证"拒绝 type 1"不改变 backboardd 行为**：看 `IOServiceOpen` 日志是否只剩 `0x4147`、Metal 设备是否仍能建、UI 是否仍起。参考机证据是 `alioth-bangbang0822.md:557`，但 dagu 必须自己验。
8. **manifest + seed 全开后的端到端**：确认 `use_manifest` 为真（`tu_knl_darwin.cc:2169-2171`）、`access_count` 分布、以及 `cpu_tag` 是否真被 m2v 填（`vulkan/runtime/vk_queue.h:280-287`）。若 m2v 不填 tag（全 0），参考实现里"跳过 cache clean"的优化不生效，但**正确性不受影响**（`NativeAdrenoVm.cpp:733-737` 把 tag==0 当"不跳过"）。
9. **`GetSurfaceGen` 真实化**（可选，只有确认 m2v 会用这代际做跳过时才做）：照抄 `NativeAdrenoSubmit.cpp:1482-1541` 的表算法，注意 `overflow` 必须在 BoFree / manifest 不完整 / poison 时 +1。

### 4.3 明确不做

- `IOGPUDeviceUserClient` 整套（47 槽 provider）：`agx-abi.md:145-146,156` 仍是 ⚠️，与 Turnip 无关。
- `0x4148` handoff 连接：我们没实现 presenter（参考实现 `NativeAdrenoPublish.cpp:1318-1322`），一并拒绝。
- 状态页（bit5）：Turnip 会去 `IOConnectMapMemory64(NativeAdrenoStatusPageType)`（`tu_knl_darwin.cc:318-333`），宣告了就必须真给页，否则它只是多一次失败的 map（无害但无益）。先不宣告。

---

## 5. 未确认清单

1. **`type=0x1` 那次调用的 pid / 结束方式**：本工作区没有原始 `seg-000.txt`（`_work/reports/open5-rootcause.md` 只是转引），转引显示 `pid=235` + `clientClose`（`open5-rootcause.md:123-130`），而任务描述是 `pid 58` + `clientDied`。两者可能是不同启动的两个样本；**需要回原始日志确认**，不要据此下"clientDied 是 BadArgument 引起"的因果结论。
2. **XNU 源码不在本工作区**：`IOUserClient::externalMethod` 对 `IOExternalMethodDispatch` 四个 check 字段的精确语义（0=不检查 vs 必须相等）无法引行号；`IOMemoryDescriptor::withAddressRange` 的声明行号同样无法引（只有可编译的调用点 `NativeAdrenoMemory.cpp:353-361` 作证）。`out/` 下可能有构建树副本，按本次约束未触碰。
3. **`selector 2 / 536 B` 在 Apple `IOGPUDeviceUserClient` 里的具体方法**：需要 `IOGPUFamily` 二进制的 dispatch 表反汇编（`agx-abi.md:156` 仍标 ⚠️）。
4. **m2v 侧对 `gen` 的消费语义**（gen 不变是否等于"可以跳过合成/读回"）：`nmb_device_set_turnip_surface_gen_hook` 的定义不在本仓库（只有 `NativeBridgeMetalFrontend.mm:6941-6942` 的注册点）。
5. **BoImport 在 dagu 的只读页/大页行为**：参考实现的 `KERN_PROTECTION_FAILURE` 分支和 `kIOMemoryPersistent` 结论来自 SM8550 板，dagu（SM8250-AC）未验证。
6. **`tu_knl_darwin.cc` 的 `dw.selector` 隧道探测在 dagu 沙箱下取到哪个 selector**：Turnip 从 0 扫到 255 找"第一个返回成功的 selector"（`tu_knl_darwin.cc:245-251`），而我们的 selector 0 是隧道入口、其余是直连入口（`A650UserClient.cpp:680-737`），**两个都成功** ⇒ 它可能选 0（隧道）也可能选 1（直连）。这属于沙箱/selector 白名单问题，本次未验证；但它决定"manifest 4080 B 是否走得通"（直连入口下 `IOConnectCallStructMethod` 同样允许 4080 B，故两种都能工作，只是路径不同）。
7. **我方 `A650Publish.cpp:159` 的 `IOServiceOpen` 日志是否覆盖所有 provider**：普通 `A650AcceleratorService` 与 `AGXAccelerator`（真 `IOAcceleratorES` 子类）共用 `MakeUserClient`（`A650Publish.cpp:118,146`、`AGXAccelerator.cpp:27-32`），本次只核对了代码，未在真机确认两条路径都记到 type。
