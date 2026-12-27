# display 状态

更新：2026-12-10（**M4-A3 `v55b` 120 Hz 零拷贝显示实机验收全绿**：`vsync=120`、`INTF1 per=0x11dd92=427×2742` 硬扫铁证、`disp_hz=120`/`disp_cp=0`/`log.screen=0`；焦点切至 M4-C GPU M6 真中断。M4-A2 `v52` 零拷贝直扫、M4-B `v54` EPSS 调频回归同版通过；面板原生 120 Hz 勘正与 M4-A3 计划已由实测收口）；**2026-12-17 路径同步**：代码已按四层 `package/{core,soc,drivers}` 布局迁移（`package/drivers/Display/`、`package/drivers/Usb/`、`package/drivers/Adreno650/`、`package/drivers/UfsDisk/`），旧 `package/NativeUfs-dagu/` 归档 `package/_NO_USE/NativeUfs/`；M4-C GPU M6 真中断后续已由 `v56b` 验收（见 GPU 文档），本文焦点列表随之更新
阶段：**M4 Display 主线收口** —— M4-A1 ✅（`v51`）、M4-A2 ✅（`v52`）、M4-A3 ✅（`v55b`，120 Hz 零拷贝）；M4-B ✅（`v54`，CPU 侧，不属本模块）。**下一步焦点原为 M4-C GPU M6 真中断（GIC SPI 300 / INTID 332），已于 `v56b` 真机验收通过**。90°/270° 横屏为独立专题，已定因、延后。
范围：IOMobileGraphicsFamily 的板级适配（`NativeLegacyDisplay`）、GOP 扫描输出、swap 提交/拷贝/transfer/retire、DPU 零拷贝直扫与显示侧 stage 1、`IOMobileFramebufferUserClient` 的 default-surface 查询。
不含：GPU（A650/AGX/GMU）本身（见 [`modules/gpu/`](../gpu/)、[`ARCHITECTURE.md`](../../../package/drivers/Adreno650/ARCHITECTURE.md)）；EPSS CPU 调频属 M4-B（`v54` 已验收，代码在 `package/drivers/Performance/epss/DaguEpss*`），不在本模块。

## 状态一句话

**内核显示链路完整可用，已跑在面板原生 120 Hz 的零拷贝直扫上**：M4-A1（`v51`）修掉 `vsync=60` 刷新属性门控（`backboardd` 空闲 CPU `31.3%`→`9.6%`），M4-A2（`v52`）打开 `dpu-scanout=2` 零拷贝直扫（单帧 CPU 拷贝 `23.1–24.2 ms` → **`0 µs`**，`backboardd` 空闲 CPU → **`1.46%`**），M4-A3（`v55b`）把 `vsync` 切到 **120 Hz** 并由硬件 `INTF1` 回读证实物理扫描 120 Hz（`per=0x11dd92 = 427 × 2742`，`2742 = 2560+160+18+4`），DPU 时序常量无需改动。**90°/270° 横屏画面不转不是本模块缺陷**——真因在用户态 `AdrenoMetal` 拒绝 `rotation != 0` 的 texture（见「横屏专题」）。

## 基本参数（dagu / iPadOS 17.7.11 21H461）

| 项 | 值 |
|---|---|
| 面板模式 | 1600 × 2560，BGRA8888（`'BGRA'`） |
| 行宽 stride | 6400 B（`0x1900`，与 DPU 侧回读一致） |
| 每帧字节 | 16,384,000 B（1600×2560×4） |
| DPU 拓扑 | 双 VIG 各 `800×2560`，共享平面基址 `0x9c000000`；`VIG1.SRC_XY.x = 0x320`；`CTL0_FLUSH = 0x1018`（dagu 的 DPU 9.2 布局） |
| 扫描输出物理地址 | `0x9c000000`（DPU/GOP 共用窗口，16 MiB） |
| 刷新率 | **硬件原生 120 Hz**（L81A 面板 XML `<DSIRefreshRate>0x780000` = 120.0 Hz Q16.16、`<VerticalFrontPorch>160`；stock FDT `panel-framerate = <0x78>`、`dsi-supported-dfps-list = <0x78 0x3c>`，纯 VFP 双档）——取证见 [`notes.md`](notes.md) §2.5 |
| 当前刷新率 | **120 Hz**（`v55b` 起 `vsync=120`、`vsync-fixed=1`）：同版硬件 `INTF1` 回读 `en=1 per=0x11dd92 fc=143c` 证实物理扫描 120 Hz；`v51`–`v54` 为策略值 60 Hz |
| 零拷贝开关 | `dpu-scanout=2`（`board.toml` `kernel_args`，`2` = 直扫开；缺省/其它值走原 CPU 拷贝） |
| 显示后端开关 | `offline-legacy-{pm,phase,register,gop,transfer,cpu-present,retire,validate}=1`、`gop-dst-wc=1` |
| ADT 显示参数 | `display-scale=2`、`artwork-display-gamut=sRGB` |
| DPU 的 SMMU | SID `0x0820`（掩码 `0x402`）；ABL 预建 SMR → `apps_smmu` bank 4（运行期 `native_ufs_dpu_state = 0x80000004`） |

## 代码与补丁位置

| 角色 | 路径 |
|---|---|
| Apple 显示族（预链接） | `IOMobileGraphicsFamily` / `IOMobileFramebufferLegacy`（kernelcache 内） |
| 官方板级组件 | `UniXNU/drivers/GopFramebuffer/NativeLegacyDisplay.cpp` |
| 设备 glue（我们实现） | `package/drivers/Display/DaguDisplayGlue.cpp`（含零拷贝下 console 释放时机） |
| 显示侧 stage 1（DPU SMMU） | `package/drivers/UfsDisk/compat/UfsDpuScanoutBridge.cpp`（导出 `native_ufs_dpu_{map,state,live,smmu,check}`，委托 `QcomAppsSmmu`）；原 `package/NativeUfs-dagu/{NativeUfs.cpp,SmmuTakeover.h}`（`planDpuSmmu`/`dpuAttachFresh` 冷启动兜底）已随驱动归档到 `package/_NO_USE/NativeUfs/` |
| GPU fence 强符号 | `package/drivers/Adreno650/services/A650Publish.cpp`（`native_adreno_fences*`、`native_adreno_surface_fence`） |
| ABI 生成器 | `scripts/dagu/dagu-gop-display.py`（`named` 槽表 + `BOARD_PATCHES`，5 个补丁按序应用） |
| 显示补丁（顺序固定） | `patches/dagu-display-{frameinfo,softguard,writecombine,vsync60,scanout-kona}.patch` |
| 直扫下截屏 | `package/drivers/Usb/DaguUsbCommands.h`（`native_legacy_direct_snapshot()` 弱导入） |
| 构建 | `_work/tools/build/build-all.sh kernel-boot`（`EXTRA_KERNEL_ARGS` 追加到 boot.img） |

## 已验证里程碑

| 里程碑 | 要点 | 证据 |
|---|---|---|
| 基础链路 | validate → copy → transfer → retire 全通；`default_fb_surface` 两道查询成功、`No Default FB Surface` = 0 | 2026-11-30 日志（历史；当时的 `park.md` 快照已随文档清理删除，原始时间线与部分镜像记录保留在 [`../bringup/status.md`](../bringup/status.md) 与本文件「最近镜像」） |
| 原厂 VSYNC 真实绑定（v12h） | 6/6 字节校验后绑定 `_native_legacy_vsync_notify` / `_native_legacy_set_refresh_properties`，移除空壳桩 | [`notes.md`](notes.md) §2.1 |
| **M4-A1（`v51`）** | `vsync=60` 刷新属性门控（`hz>60` → `hz>=60`）+ 250 ms idle watch；`backboardd` 空闲 CPU `31.3%`→`9.6%`，`ll` 不再 25 s 卡死，`SpringBoard` `0.09 s` 完成旋转事务 | 提交 `84d88f1`；[`notes.md`](notes.md) §2.2 |
| **M4-A2（`v52`）** | `dpu-scanout=2` 零拷贝直扫：单帧 CPU 拷贝 → **`0 µs`**（`disp_cp=0`）、`backboardd` 空闲 CPU **`1.46%`**、`disp_dir`/`disp_ret` 1:1 增长；回归 `usbmux list` 与 `audio.survey` 4/4 正常 | 提交 `5463893`；[`notes.md`](notes.md) §2.4；镜像 `gen/img/boot-v52-dpu-scanout-20261210.img`（`169,926,656 B`，sha256 `8cec362b…59359cd6`） |
| **M4-A3（`v55b`）** | `vsync=120` 零拷贝显示：硬件 `INTF1` 回读 `per=0x11dd92 = 427 × 2742`（`45.58 s` 累计 `fc=5180` 帧）证实 120 Hz 物理扫描；`disp_hz=120`、`disp_cp=0`、`disp_dir == disp_ret`、`log.screen=0`；120 Hz 空闲开销 `backboardd` ~3.1% / `SpringBoard` ~3.7% 单核、电池 `24.0°C/558 mA` | 提交 `8bf2a57`（+ `46a81ef` Data 卷 10 s 退避）；[`notes.md`](notes.md) §2.5.1；镜像 `gen/img/boot-v55b-display-120hz-datawait-20261210.img`（`169,926,656 B`，sha256 `7dfe3247e48930e0a5698be5677b6a553cb2486da3b2909f091ad57d3907b180`） |
| **零拷贝 console 自动释放（`log.screen=0`）** | 零拷贝后 DPU 不再读 boot framebuffer，`dagu_video_console_active` 改在首次 `accepted` swap 里清，避免恒 1 污染截屏 | `v52` 引入；`v53`/`v54`/`v55b` 各版同步复验通过（CPU 调频与 120 Hz 切换均未扰动该时序）；[`notes.md`](notes.md) §2.4 第 4 条 |

## 运行时判据（USB CDC）

```text
stats        -> ... disp_cp= disp_cp_us= disp_cp_tot_us= disp_tx= disp_ret= disp_vs= disp_hz= ...
                [usb] DPU: dpu_state=0x80000004 disp_dir=<n>     # 零拷贝是否生效
                [usb] DAGU-DPU: intf1=(en=1 per=11dd92 fc=143c) intf2=(...)  # 120 Hz 物理扫描铁证（v55b）
log.screen   -> 应为 0（桌面接管后 console 自动释放；为 1 会让截屏取到控制台像素）
screen.snapshot -> 先 native_legacy_direct_snapshot() 把在屏面拷回 framebuffer 再取像素
```

- `dpu_state`：bit31 = 显示 stage 1 已开，低 3 位是 context bank 号；`0xdead000n` = 第 n 步拒绝（`1` 无空闲 stream/bank、`2` 建表或锁失败、`3` bank 不认表、`4` TLB sync 超时）。
- `disp_dir`（`native_legacy_formats[5]`，display 自己管子实际取帧数）与 `disp_ret` **1:1 同步增长**是最硬的在屏证据（`v52` 实测 `88→162→210`）；`DAGU-DPU: startDirect skipped state=0x…` 表示本次没走直扫。

## 已知偏差 / 未验证

| 项 | 现状 | 风险 |
|---|---|---|
| 槽 242 返回值 | stub 返回 success + id=0，不是真实 IOSurface id | UI 若校验真实 id 会失败；GPU 已可用，可回归真实现 |
| `installDefaultSurface()` | 官方组件只留调用点，我们仍未实现；靠槽 174/242 绕过 | 需要时再填 `+0x1600`/`+0x1618`；**不得复用合成器 surface**（曾致首帧 copy 前卡死） |
| 槽 211 / 306 soft-guard | 只返回 success、不填调用方结构 | 调用方当前都丢弃返回值（反汇编确认）；若读结构会有问题 |
| 槽 213 帧信息 | 固定 `count=1, mask=0, 空 key` | 基于参考机 e5 记录；本板未做其它取值验证 |
| 零拷贝覆盖面 | **已验证 120 Hz**（`v55b`：面板原生 120 Hz + `INTF1` 硬扫铁证）、单平面、双 VIG 拓扑；60 Hz（`v52`–`v54`）与 120 Hz（`v55b`）两档均有实证 | 换拓扑（如旋转目标）仍需重新回读 `DAGU-DPU: ready` 的几何；跨刷新率验证已于 `v55b` 完成 |
| 直扫下截屏时效 | 靠 `native_legacy_direct_snapshot()` 把在屏面回拷，与 DPU 存在一帧级竞态 | 实测肉眼无撕裂；需逐像素精确定格时再加同步 |

## 横屏专题（90°/270°，✅ 2026-12-18 已实机验收通过）

- **Display D1 重构（`d7b3e0b`）**：`DaguDisplayGlue.cpp` 收敛为单一 POD 真源 `DaguDisplayMode`，移除伪 boot 描述符回退，核实 `10240-B` padded `1600×2560` stride 并补齐 `SWAP-GEOM` / stride 诊断。
- **GPU 用户态旋转渲染（`5cfd5c3` + `fbdc322`）**：不改 `UniXNU/`，通过 `patches/dagu-gpu-metal-rotation-shadow.patch`（`NativeMetalRotation.rs`）+ `package/drivers/Adreno650/shaders/rotate_convert.ll` 为 `framebufferOnly` 旋转纹理建立逻辑影子纹理（经 `_work/modules/gpu/scripts/verify_rotation_oracle.py` 验证 Apple 20/20 `rotated-planes-*.json` 逐字节通过）；针对 21H461 `QuartzCore` `setRotation: 3` 的读写不对称契约（`capture_backdrop` 对同一 `MTLTexture` 传物理竖屏 UV），经 `PlaneBinding::physical_texture()` + `CommandState::take_dirty_except()` 修复横屏小组件四角与时钟/Dock 毛玻璃错位。回退开关：`DAGU_METAL_ROTATION=0` / `dagu-metal-rotation=0`。
- **实机验收**：`gen/img/boot-landscape-backdrop-fix-20261218-1519.img`（SHA-256 `2f88f052…617a5e`）左右横屏旋转、小组件圆角、时钟与 Dock 毛玻璃全部正常。

## 最近镜像

| 镜像 | sha256 | 结果 |
|---|---|---|
| `gen/img/boot-landscape-backdrop-fix-20261218-1519.img` | `2f88f0528c404bc66ef07ae5e039ff96da1572aa75b2d2cc4f85c32ce8617a5e` | **Display D1 + 90°/270° 横屏 & `CABackdropLayer` 验收版**（`d7b3e0b`+`5cfd5c3`+`fbdc322`）：左右横屏旋转、小组件四角与毛玻璃全绿 |
| `gen/img/boot-landscape-rotation-d1-20261218-1312.img` | `e440a9eb8e3f7390926be4f80711f64dcee9b76f706c1566168cf504277d60e3` | 横屏首通版：横屏点亮，暴露 `CABackdropLayer` 采样方向错位（已在 `1519` 根治） |
| `gen/img/boot-v55b-display-120hz-datawait-20261210.img` | `7dfe3247e48930e0a5698be5677b6a553cb2486da3b2909f091ad57d3907b180` | **M4-A3 120 Hz 零拷贝验收版**：`disp_hz=120`、`disp_cp=0`、`INTF1 per=427×2742`、`log.screen=0`；同版含 `46a81ef` 的 Data 卷 10 s 退避等待 |
| `gen/img/boot-v54-epss-mode1-20261210.img` | `8d3de472943f741a6630bc315ec404c9d9460c617f143f9cae160b91644b11bc` | M4-B EPSS 调频版（CPU 侧事项，`dagu-epss=1`）；**显示侧回归**：零拷贝 `disp_cp=0` 不变、自动 `log.screen=0` 同步通过 |
| `gen/img/boot-v52-dpu-scanout-20261210.img` | `8cec362bba31df060ef3c6544d93a3858cf334da935f090650fa8d5d59359cd6` | DPU 直扫一次验收：`disp_cp=0`、`disp_dir`/`disp_ret` 1:1、`backboardd` `1.46%`；`usbmux list` 与 `audio.survey` 回归正常 |
| `gen/img/boot-v51-display-vsync60-20261210.img` | `b437eae08dc2586dfce9740b0de0643d89e117088db801d1b9bc9110b56e3970` | `vsync=60` 门控：空闲 CPU `31.3%`→`9.6%`，`ll` 旋转不再 25 s 卡死 |

## 下一步

1. **本模块收尾**：用真实 `installDefaultSurface` 替换槽 242 stub；在 `v55b`（120 Hz）下复验 `IOMFBDisplayRefresh` 与 vsync 回调计数；核对 `screen.start` 连续流在直扫下的帧率/撕裂，必要时给 `native_legacy_direct_snapshot()` 加 DPU 同步。
2. **M4-A3（`v55b`）✅ 已验收**：零拷贝直扫已切到面板原生 120 Hz，`INTF1`/`INTF2` 只读回读证实物理扫描 120 Hz（`per=0x11dd92 = 427 × 2742`）、`disp_hz=120`/`disp_cp=0`/`log.screen=0`，**时序常量无需改动**。显示主线当时移交 M4-C GPU M6 真中断（GIC SPI 300 / INTID 332）——**该事项后续已由 `v56b` 真机一次验收通过**（`gpu_fence == count == wakes` 1:1:1、`sleeps` 同步上升、`errs=0 hangs=0`），显示侧无需再跟进；EPSS CPU 调频（M4-B）已于 `v54` 验收、不属本模块。
3. **横屏专题 ✅ 已收口（2026-12-18）**：Display D1（`d7b3e0b`）+ 用户态 `AdrenoMetal` 逻辑影子纹理与 `CABackdropLayer` 物理平面采样（`5cfd5c3` + `fbdc322`）已于 `boot-landscape-backdrop-fix-20261218-1519.img` 实机全绿通过。

## 历史

2026-12-01 因 GPU 缺失暂停时的快照原存于 `modules/display/park.md`，该文件已随文档清理删除（不要按旧链接找）；其结论是「GPU 待达成、显示已过 M4-A1/A2 双里程碑」，此后 GPU 已 A6 达成、显示 M4-A3 也已于 `v55b` 验收，过程记录不再单独保留。
