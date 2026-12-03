# GPU 首次点亮排障对账（2026-12-03，只读分析）

路径缩写：`C`=`_work/third-party/LLM-Docs/native-metal/MACOS_METAL_BUNDLE_CONTRACT.md`，`R`=`m2v/GPU_ARCHITECTURE_AND_ROADMAP.md`，`G`=`m2v/GPU_DEVELOPMENT_GUIDE.md`，`BA`=`m2v/GPU_BOOT_ARGS_REFERENCE.md`，`N`=`native-metal/NATIVE_METAL_BRINGUP_REPORT_2026-11-30.md`，`K`=`CONTRIBUTING.md`；`UB`=`../UniXNU`（官方工具链，checkout `4765758`），`MM`=`UB/drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm`，`ND`=`UB/drivers/GopFramebuffer/NativeLegacyDisplay.cpp`。

## 1 官方点亮链 vs 我们的缺口

顺序：addon 落盘 → 内核发布 `IOAcceleratorES`+`MetalPluginName` → IOGPU 查信任并加载 bundle → principal class 实例化 → `initWithAcceleratorPort:` → 插件走 wire ABI 建设备 → 交 CA 合成。

| # | 官方依据 | 我们 |
|---|---|---|
| 1 内核服务 | 真 `IOAcceleratorES` 子类，`MetalPluginName` 即 bundle 名（`C:9`） | 有（`AGXAccelerator.cpp:109-110`） |
| 2 addon | 文件写 `/private/var/ngpu`，只读联合挂到 `/System/Library/Extensions`（`UB/scripts/make-gpu-addon.py:1-20`；`_work/patch-work/kern_exec.c:7670-7672`） | 有（`board.toml:188,195-197`） |
| 3 信任 | 每个 Mach-O `--pagesize 4096` 签名；**插件可执行 + Turnip dylib + 守护进程三个 CDHash 都要进模块**（`C:19-20`；`UB/scripts/make-owner-trust-bundle.py:31-32`） | 待核：62 KB/4 模块是否含 `turnip_cdhash` |
| 4 **publish 标记** | 与 bundle 同级的 `NativeAdrenoMetal.publish`；无此文件插件只跑自测后 `return nil`，静默留软件渲染（`MM:5-8,78-81,862`；`UB/scripts/add-gpu-plugin-data.py:6-8`） | **未见**，最高优先 |
| 5 设备类 | `NSPrincipalClass=NativeAdrenoMetalDevice`，须继承 `IOGPUMetalDevice`；macOS 走 `+[IOGPUMetalDevice registerAcceleratorService:]`（`C:15-16`；`UB/scripts/build-adreno-metal-plugin.py:144-147`） | 官方脚本产出，视为满足（未上机核） |
| 6 打开通道 | 插件以 type `0x4147` 开我们（`A650Abi.h:45`）；XNU 三道沙箱闸全在 `newUserClient` 之外，驱动无法自救（`package/Gpu/ARCHITECTURE.md:326`） | **补丁未打**（`patches/xnu/series` 无此条，`ARCHITECTURE.md:268` 仍 `[ ]`） |
| 7 建设备 | 插件在客户进程内完成 Query→BoAlloc→BoMap→CreateQueue 后才返回 device（`NativeAdrenoMetalPlugin.mm:848-862`） | ABI 不同形，见 §3 |
| 8 出画 | 插件持 `GpuScanoutClient`，帧由 GPU 写 scanout（`MM:6-8`） | `native_legacy_gpu_offer=false`（`package/DaguDisplayGlue.cpp:29-31`）⇒ 首亮只能 CPU 拷贝 |

## 2 已知会卡住的坑

| 现象 | 根因 | 官方解法 |
|---|---|---|
| `CAMetalLayer` 应用 3–6 帧后卡死 | `IOMobileFramebufferLegacy +0x108` 只由 `note_vbl_ISR()` 写；显示驱动直接复制它 → `presented_host_time=0` → `SkyLight` 以 `CAHostTimeWithTime(0)==0` 调 `did_display()`，槽位不迁 `0x11111111→0x33333333` → `CAImageQueue` 容量 6/保留 3，三帧后 `InsertImage_` 持续失败（`R:20-27`） | 只真实完成点写 `SwapInfo::words[0]=pendingSwapTime`；50 ms 超时与 `early==1` 仍传 0，且不改 `+0x108`（`R:31`）；前端把 surface 使用计数收到在途 CB（`R:32`） |
| 无 GPU、不崩、桌面照旧 | publish 标记缺失，插件返 `nil`（`MM:862`） | 放标记文件 |
| 进程被杀/`dlopen` 失败 | 未进 trust cache 或非 4 KiB 签名（`C:19-20`）；addon 代码「仍须过 AMFI trust cache」（`kern_exec.c:7205-7207`） | CDHash 入模块 + 统一 4 KiB 签名 |
| bundle 不被加载 | 路径不中；或 bindfs 联合挂载使 `mp->mnt_devvp==NULLVP` → `vfs_devvp()` 空 → `_rootless_protect_device(-1)` 判未保护，在查 `SF_RESTRICTED`/rootless 前即判不可信（`R:53-58`） | `BINDM_INHERIT_DEVVP (0x40000000)`，仅 `gpu-bundle-system=1` 启用（`R:57`）。我们正是 bindfs（`kern_exec.c:7233,7238`），XNU 无 devvp 继承（`out/feeds/xnu-b7545ced/bsd/miscfs/bindfs/*`） |
| 选择器缺失即崩 | `-[MTLCommandBuffer userDictionary]` 返 `nil` 崩 `WindowServer`/MPS；`newLinearTexture*`、`requiredLinearTextureBytesPerRow`、`newTextureWithDescriptor:iosurface:plane:` 高频（`C:26-30`）；arm64e Rust 回调需 PAC 重映射（`C:75-87`） | 逐条实现；`supportsFamily:` 如实上报（`C:34`） |

C2 对我们：`ND:1837` 已是 `legacy-swap-time` 分支写 `pendingSwapTime`，`board.toml:205-206` 已开 `offline-legacy-retire/cpu-present=1` ⇒ 显示侧具备；`m2v-surface-use-cmdbuf` 只在用 AdrenoMetal 前端时相关。但该文件无 `[mfb c2]` 打印机，只有裸计数 `native_legacy_c2_stats[3][4][5][7]`（`ND:325,1839-1841,1871-1872`）。

## 3 私有 SPI / 内核 ABI：编号相同、记录不同形

官方 v2 是 `Adreno740/NativeAdrenoABI.h`（`C:41-42` 的 1–20）。我们 `A650Abi.h` 只对齐编号与常量（version 2、128 buffers、`0x4147`），且 16 个方法只实现 8 个，其余落 `default`→`kIOReturnUnsupported`（`A650Accelerator.cpp:236-239`）。

| 项 | 官方 | 我们 | 后果 |
|---|---|---|---|
| `BoAlloc=2` | 入 `{u64 bytes,u32 align_log2,u32 contiguous}`→`{u64 handle}` | 入 `{u32 size,u32 flags,u64 alignment}`→`{token,rsv,gpu_va,bytes}`（`A650Abi.h:56-66`） | handle 恰读成 token，侥幸非零、语义已错 |
| `BoMap=3` | `{handle,iova,perm,writeback,shareability}`→iova，客户端自选 VA | **未实现** | 官方自测第一处 `BoMap` 即失败（`UB/drivers/AdrenoMetal/NativeAdrenoUserTest.h:133-136`） |
| `Submit=5` | 3104 B `{count,rsv,queue,wait_fence,wait_timeout_ns,buffers[128]{handle,iova,bytes}}` | 2064 B `{queue_id,buffer_count,fence_value,rsv,buffers[128]{gpu_va,bytes,rsv}}`；`queue_id>1` 拒（`A650Accelerator.cpp:167`） | 布局全错；无 in-kernel `wait_fence` |
| 7/8/9/10/11/12/16 | `GetTimestamp`、`GetStatus{faults,suspends}`、`Set/GetMetadata`、`Create/CloseQueue`、`BoImport` | 未实现 | 设备建立、IOSurface 导入、上下文丢失检测全缺 |
| 17–20 | `SetPriority{fg,bg}`、`Note(30 words)`、`SubmitManifest(4080 B)`、`GetSurfaceGen` | 缺 | 无访问清单 ⇒ 无 `publish`/`impw` 跳过与 scoped 维护（`G:38`；`R:14`） |
| fence/状态 | Submit 回 CP 时间戳，`wait_fence+timeout`，RO 状态页（flag 32）+中断唤醒 | `gFenceSeq` 计数器 + CP 层 `WaitFence`，无状态页（`A650Accelerator.cpp:189-196`） | 每帧 `GetStatus` 陷阱、唤醒延迟 |
| `DeviceInfo` | 12 字段：`chip_id/gmem_base/uche_trap_base/va_start/va_size/ubwc_*` | 7 字段：`abi_version/gpu_id/gmem_size…`（`A650Abi.h:116-124`） | Turnip 拿不到硬件常量，建不出 device |

结论：先对齐 `Adreno740/NativeAdrenoABI.h` 的 wire 结构（BoMap/Submit/DeviceInfo + 17–20），再谈 Metal。

## 4 跑机对账用的证据形式

| 层 | 关键字/计数器 |
|---|---|
| 内核发现 | `GPU::probe [after start] matching IOAcceleratorES -> N service(s)`（`AGXAccelerator.cpp:138`）；`property read[%u]: MetalPluginName`（`:80`） |
| 失败点自曝 | `externalMethod %u (%s) not implemented yet`（`A650Accelerator.cpp:238`）——直接点名第一个缺的方法 |
| ABI 自测 | `adrenoprobed` 脱离一切沙盒，轮询 `IOAcceleratorES` 至 2 min，跑 user test，exit `0/3/4` 并导 os_log（`UB/drivers/AdrenoMetal/NativeAdrenoProbeDaemon.cpp:2-24`） |
| 内核通道 | `[obs3 ws]` `trunc/comp/unbound/sskip`、`[submit us] publish` ms/sub、`[bo memory]` Live/Peak/Idle、`[gpu jobs] >8/16/33ms`、`[gpu slow]` IB1、`[gpu recovery]`（`N:59-66`） |
| 显示 | `[direct obs]`/`P1DISP01` 确认帧数、`[mfb scan] chk/hand/ovl`、`[mfb lag] bin0`、`[mfb e1] fb`（`N:60-65`；`BA:110-118`） |
| 稳定 | GPU fault/panic/OODMEM/Seatbelt 拒绝 = 0；`hw.memsize` + `vm_stat` Wired/swap（`N:67`） |

报告字段按 `K:§4`：进度状态 / 验证结果（构建、单测、实机分列）/ 证据类型（`设计推断|源码审查|构建/单测|单轮实机|A/B`）/ 基线 SHA+设备+系统+boot-args+指标定义，缺项写 `未记录`。

## 5 PR 门禁：未实测会怎样

- `K:16-18`（§2.1）：任何 GPU 代码 PR 在**实际自行测试通过**前必须 `Draft`，禁转 `Ready for Review`；涉运行时/驱动/硬件行为须**实机测试**，并在正文列明测试方、范围、结果。
- `K:§4`：状态与证据分开，未上机只能写「实机：未验证」，构建/单测通过不得写成实机通过。
- `K:§2.2-2.4`：代码 PR 与 LLM-Docs PR 互链；无代码但重要负结果也要入档。
- `K:§6`：禁本机绝对路径/序列号；实机仅 RAM `fastboot boot` 与只读 TWRP `dd`。

⇒ 现在只能提 **Draft**。把「已构建插件并打进 addon」写成「已点亮」会被门禁否。

## 未确认

1. addon 是否携带 `NativeAdrenoMetal.publish`（参考实现另需 `NativeAdrenoMetal.clients` 白名单；`UB` 插件无此文件）。
2. 4 模块/62 KB 信任包是否含 turnip dylib 与 `adrenoprobed` 的 CDHash。
3. iPadOS 17.7.11（`IOGPUFamily 93.40.4`）是否同样走 `_match_rootless`（`R:53` 是 macOS 27.3 结论）。
4. bundle 的 `MinimumOSVersion`（官方 iOS 17 目标 `17.0`，`build-adreno-metal-plugin.py:147`）与系统版本是否相容。
5. bundle 源仓未核：若为 `AdrenoMetal`（m2v+Turnip）而非 `NativeMetal` V2，则 `C:11-13` 「零 libvulkan」纯度要求不适用于它，且审计会显示 `turnip_runtime=true`。
