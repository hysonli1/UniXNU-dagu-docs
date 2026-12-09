# display 状态

更新：2026-12-10（M4-A2 `v52` 零拷贝直扫实机验收；同日更早 M4-A1 `v51` 验收）
阶段：**M4 Display 主线进行中** —— M4-A1 ✅（`v51`）、M4-A2 ✅（`v52`）；下一步 **M4-B SM8250-AC EPSS CPU 调频（`v53`）→ M4-C GPU M6 真中断**。90°/270° 横屏为独立专题，已定因、延后。
范围：IOMobileGraphicsFamily 的板级适配（`NativeLegacyDisplay`）、GOP 扫描输出、swap 提交/拷贝/transfer/retire、DPU 零拷贝直扫与显示侧 stage 1、`IOMobileFramebufferUserClient` 的 default-surface 查询。
不含：GPU（A650/AGX/GMU）本身（见 [`modules/gpu/`](../gpu/)、[`PLAN.md`](../../../package/Adreno650/PLAN.md)）；EPSS CPU 调频属 M4-B，不在本模块。

## 状态一句话

**内核显示链路完整可用，且已从「每帧 CPU 拷贝」切到「DPU 直接扫合成器的 IOSurface」**：M4-A1（`v51`）修掉 `vsync=60` 刷新属性门控（`backboardd` 空闲 CPU `31.3%`→`9.6%`），M4-A2（`v52`）打开 `dpu-scanout=2` 零拷贝直扫（单帧 CPU 拷贝 `23.1–24.2 ms` → **`0 µs`**，`backboardd` 空闲 CPU → **`1.46%`**）。**90°/270° 横屏画面不转不是本模块缺陷**——真因在用户态 `AdrenoMetal` 拒绝 `rotation != 0` 的 texture（见「横屏专题」）。

## 基本参数（dagu / iPadOS 17.7.11 21H461）

| 项 | 值 |
|---|---|
| 面板模式 | 1600 × 2560，BGRA8888（`'BGRA'`） |
| 行宽 stride | 6400 B（`0x1900`，与 DPU 侧回读一致） |
| 每帧字节 | 16,384,000 B（1600×2560×4） |
| DPU 拓扑 | 双 VIG 各 `800×2560`，共享平面基址 `0x9c000000`；`VIG1.SRC_XY.x = 0x320`；`CTL0_FLUSH = 0x1018`（dagu 的 DPU 9.2 布局） |
| 扫描输出物理地址 | `0x9c000000`（DPU/GOP 共用窗口，16 MiB） |
| 刷新率 | 60 Hz（`vsync=60`、`vsync-fixed=1`） |
| 零拷贝开关 | `dpu-scanout=2`（`board.toml` `kernel_args`，`2` = 直扫开；缺省/其它值走原 CPU 拷贝） |
| 显示后端开关 | `offline-legacy-{pm,phase,register,gop,transfer,cpu-present,retire,validate}=1`、`gop-dst-wc=1` |
| ADT 显示参数 | `display-scale=2`、`artwork-display-gamut=sRGB` |
| DPU 的 SMMU | SID `0x0820`（掩码 `0x402`）；ABL 预建 SMR → `apps_smmu` bank 4（运行期 `native_ufs_dpu_state = 0x80000004`） |

## 代码与补丁位置

| 角色 | 路径 |
|---|---|
| Apple 显示族（预链接） | `IOMobileGraphicsFamily` / `IOMobileFramebufferLegacy`（kernelcache 内） |
| 官方板级组件 | `UniXNU/drivers/GopFramebuffer/NativeLegacyDisplay.cpp` |
| 设备 glue（我们实现） | `package/Display/DaguDisplayGlue.cpp`（含零拷贝下 console 释放时机） |
| 显示侧 stage 1（DPU SMMU） | `package/NativeUfs-dagu/{NativeUfs.cpp,SmmuTakeover.h}`（`planDpuSmmu` / `dpuAttachFresh` / `native_ufs_dpu_state`） |
| GPU fence 强符号 | `package/Adreno650/service/A650Publish.cpp`（`native_adreno_fences*`、`native_adreno_surface_fence`） |
| ABI 生成器 | `scripts/dagu/dagu-gop-display.py`（`named` 槽表 + `BOARD_PATCHES`，5 个补丁按序应用） |
| 显示补丁（顺序固定） | `patches/dagu-display-{frameinfo,softguard,writecombine,vsync60,scanout-kona}.patch` |
| 直扫下截屏 | `package/UsbDagu/DaguUsbCommands.h`（`native_legacy_direct_snapshot()` 弱导入） |
| 构建 | `_work/tools/build/build-all.sh kernel-boot`（`EXTRA_KERNEL_ARGS` 追加到 boot.img） |

## 已验证里程碑

| 里程碑 | 要点 | 证据 |
|---|---|---|
| 基础链路 | validate → copy → transfer → retire 全通；`default_fb_surface` 两道查询成功、`No Default FB Surface` = 0 | 2026-11-30 日志（历史，快照见 [`park.md`](park.md)） |
| 原厂 VSYNC 真实绑定（v12h） | 6/6 字节校验后绑定 `_native_legacy_vsync_notify` / `_native_legacy_set_refresh_properties`，移除空壳桩 | [`notes.md`](notes.md) §2.1 |
| **M4-A1（`v51`）** | `vsync=60` 刷新属性门控（`hz>60` → `hz>=60`）+ 250 ms idle watch；`backboardd` 空闲 CPU `31.3%`→`9.6%`，`ll` 不再 25 s 卡死，`SpringBoard` `0.09 s` 完成旋转事务 | 提交 `84d88f1`；[`notes.md`](notes.md) §2.2 |
| **M4-A2（`v52`）** | `dpu-scanout=2` 零拷贝直扫：单帧 CPU 拷贝 → **`0 µs`**（`disp_cp=0`）、`backboardd` 空闲 CPU **`1.46%`**、`disp_dir`/`disp_ret` 1:1 增长；回归 `usbmux list` 与 `audio.survey` 4/4 正常 | 提交 `5463893`；[`notes.md`](notes.md) §2.4；镜像 `gen/img/boot-v52-dpu-scanout-20261210.img`（`169,926,656 B`，sha256 `8cec362b…59359cd6`） |

## 运行时判据（USB CDC）

```text
stats        -> ... disp_cp= disp_cp_us= disp_cp_tot_us= disp_tx= disp_ret= disp_vs= disp_hz= ...
                [usb] DPU: dpu_state=0x80000004 disp_dir=<n>     # 零拷贝是否生效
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
| 零拷贝覆盖面 | 只验证了本板 60 Hz、单平面、双 VIG 拓扑 | 换模式/换拓扑（如旋转目标）需重新回读 `DAGU-DPU: ready` 的几何 |
| 直扫下截屏时效 | 靠 `native_legacy_direct_snapshot()` 把在屏面回拷，与 DPU 存在一帧级竞态 | 实测肉眼无撕裂；需逐像素精确定格时再加同步 |

## 横屏专题（90°/270°，延后）

`sensor.orient p`/`ud` 正常；`ll`/`lr` 能触发 iPadOS 旋转事务（`SpringBoard` `0.09 s` 完成 `SBRotateScenesWorkspaceTransaction`），但画面不转。真因：用户态 `AdrenoMetal` 对 `rotation != 0` 的 texture 硬拒（`NativeBridgeMetalFrontend.mm:6269-6295` → `bridge/NativeMetalTexture.rs:73-75`），`backboardd` 连 `[740×1600]`/`[2560×1600]` BGRA framebuffer 都 `Failed to allocate`，内核侧对其零 `BoAlloc`/`BoImport` ⇒ **需在用户态实现旋转渲染目标**（动扫描器/DPU 无效）。完整取证见 [`notes.md`](notes.md) §2.3；用户拍板主线性能优先，专题延后。

## 最近镜像

| 镜像 | sha256 | 结果 |
|---|---|---|
| `gen/img/boot-v52-dpu-scanout-20261210.img` | `8cec362bba31df060ef3c6544d93a3858cf334da935f090650fa8d5d59359cd6` | DPU 直扫一次验收：`disp_cp=0`、`disp_dir`/`disp_ret` 1:1、`backboardd` `1.46%`；`usbmux list` 与 `audio.survey` 回归正常 |
| `gen/img/boot-v51-display-vsync60-20261210.img` | `b437eae08dc2586dfce9740b0de0643d89e117088db801d1b9bc9110b56e3970` | `vsync=60` 门控：空闲 CPU `31.3%`→`9.6%`，`ll` 旋转不再 25 s 卡死 |

## 下一步

1. **本模块收尾**：用真实 `installDefaultSurface` 替换槽 242 stub；在 `v52` 下复验 `IOMFBDisplayRefresh` 与 vsync 回调计数；核对 `screen.start` 连续流在直扫下的帧率/撕裂，必要时给 `native_legacy_direct_snapshot()` 加 DPU 同步。
2. **主线交给 M4-B / M4-C**：EPSS CPU 调频（`v53`）→ GPU M6 真中断；显示侧本阶段不新立功能项。
3. **横屏专题**：等用户重新排期后，在用户态 `AdrenoMetal` 做旋转渲染目标（先补 consumer 侧坐标变换），不回内核/stackshot 方向。

## 历史

2026-12-01 因 GPU 缺失暂停时的快照见 [`park.md`](park.md)（GPU 已 A6 达成、显示已过 M4-A1/A2 双里程碑，该快照仅作过程留档）。
