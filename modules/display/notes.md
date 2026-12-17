# display notes（证据与方法）

更新：2026-12-10（补 M4-A1 `v51` 的 `vsync=60` 门控、90°/270° 横屏真实拒因、M4-A2 `v52` 的 DPU 零拷贝直扫；§2.5 勘正 **面板原生刷新率 = 120 Hz**，并新增 §2.5.1 的 `v55b` 实机 `INTF1` 铁证——旧文「原生 60 Hz」与「需重算 DPU VFP 时序」均作废）；**2026-12-17 路径同步**：本文代码路径已按四层 `package/{core,soc,drivers}` 布局更新（`package/drivers/Display/`、`package/drivers/Adreno650/services/`、`package/drivers/UfsDisk/compat/`），旧 `package/NativeUfs-dagu/` 归档 `package/_NO_USE/NativeUfs/`——文中带 `:NNN` 的行号为迁移前旧文件的行号，按符号名在新文件中检索

本文件只放**可复核的证据、命令和逆向结论**；状态摘要见 `status.md`。

## 1. vtable 与槽位（21H461 / dagu）

对象布局：`vptr = __ZTV + 0x10`，父类调用 `vptr + N*8` 即 `__ZTV + 0x10 + N*8`。

| 槽 | `__ZTV` 偏移 | 绑定到 | 用途 |
|---|---|---|---|
| 174 | `+0x580` | `NativeLegacyDisplay::opaque174Ejj` | `default_fb_surface` 的“是否存在默认 surface”查询 |
| **178** | `+0x5a0` | **`NativeLegacyDisplay::swap_submit`** = `0xfffffff00578f224`（dagu VA） | 提交 swap；曾被视为横屏卡点，**2026-12-10 已排除**（内核零报错，真因在用户态 Metal，见 §2.3） |
| 211 | `+0x6a8` | `NativeLegacyDisplay::opaque211EjPvj` | soft-guard（只回 success） |
| 213 | `+0x6b8` | `NativeLegacyDisplay::supportedFrameInfoEjPjPcS0_` | 帧信息（count=1, mask=0, 空 key） |
| 242 | `+0x7a0` | `IOMobileFramebufferLegacy::opaque242Ev` | 取 surface id；当前由我们 override 成 stub（`success, id=0`） |
| 290 | `+0x920` | `NativeLegacyDisplay::kickSwapQueueEv` | swap 队列推进 |
| 296 | `+0x950` | `NativeLegacyDisplay::validateSwapEPK25OriginalLegacySwapRequest` = `0xfffffff005795bb4`（dagu VA） | 校验（此前我们在此拒绝过 swap，v12h 已解除拒绝） |
| 306 | `+0x9a0` | `NativeLegacyDisplay::opaque306EPvb` | soft-guard（只回 success） |
| **347** | `+0xad8` | **`0xfffffff0057941f8`（dagu VA）** | surface/refresh 路径（v12h 实测零报错；横屏已排除在内核之外，见 §2.3） |

**坐标口径（务必分清）**：

- `vptr = __ZTV + 0x10`，父类调用 `vptr + N*8` 即 `__ZTV + 0x10 + N*8`；
- **dagu 自建 `kernel.macho` 的 VA 一律比原厂 `kernelcache.decompressed` 低 `0x1000000`**——本文出现的 `0xfffffff005…` 都是 dagu `kernel.macho` 口径；对原厂 cache 反汇编时要把地址加回 `0x1000000`（例：`IOMobileFramebufferUserClient` 外部方法表首项 dagu `0xfffffff005f354c0` ⇒ 原厂 cache `0x6f354c0` 量级）。

核对方法：

```bash
llvm-nm -n out/dagu/ipados-17.7.11-21H461/dagu/kernel/kernel.macho | grep -E "opaque174|opaque242|swap_submit|validateSwap|ZTV19NativeLegacyDisplay"
# 再按 Mach-O 段把 __ZTV+偏移 处的 8 字节读出来，和符号地址比对
```

## 2. default_fb_surface 的真实路径（逆向）

Apple `IOMobileFramebufferUserClient` 的外部方法表在 `0x6f354c8`（原厂 `kernelcache` 口径；24 字节/项），`default_fb_surface` 项在 `0x6f35508`。**dagu 自建 `kernel.macho` 口径**：方法表首项 `0xfffffff005f354c0`（= 原厂 − `0x1000000`），偏移布局一致。

- function `0x677925c`，`scalarInputSize=2`，`scalarOutputSize=1`；
- helper `0x6777464` 读 `userclient+0xd8` 得到 framebuffer 对象，然后调它的 `vtable+0x570`（即槽 174）；返回 0 → `kIOReturnError (0xe00002bc)`，用户态打印 `No Default FB Surface found`；
- 随后调 `vtable+0x790`（槽 242）取 id。

槽 242 原实现（`0x578b390`）伪代码：

```c
IOReturn fcn_578b390(this, arg2, uint32_t *out)
{
    if (this->surface /* +0x1618 */ == NULL)
        return kIOReturnUnsupported;      // 0xe00002c1
    if (!(hasEntitlement(this, "com.apple.private.allow-explicit-graphics-priority", arg2)
          || this->flag /* +0x189a */))
        return kIOReturnUnsupported;
    return IOSurface_xxx(this->root /* +0x1600 */, arg2, this->surface /* +0x1618 */, out);
}
```

- `+0x1600`：`IOService::waitForService(nameMatching("IOCoreSurfaceRoot"))`，在 Apple `start` 里赋值（`0x67872e8` 附近）；
- `+0x1618`：默认 IOSurface，原厂由板级 `installDefaultSurface()` 创建；
- `+0x189a`：`PE_i_can_has_debugger()` 的结果（本板 `debug-enabled=1`，为真）。

**教训**：把合成器提交的 surface 直接填进 `+0x1618` 会让首帧 copy 前卡死（IOSurface 子系统并发），不要复用。

### 2.1 原厂 VSYNC 真实绑定（v12h 已落地）

旧实现里 `_native_legacy_vsync_notify` / `_native_legacy_set_refresh_properties` 是**空壳桩**，导致 `vsync notify` 恒走空、`surface_fallback` 连打 6 次日志后静默。

- `scripts/dagu/dagu-gop-display.py` 现对两个符号做 **6/6 字节校验**后真实绑定：
  - `_native_legacy_vsync_notify` = `0xfffffff005796720`
  - `_native_legacy_set_refresh_properties` = `0xfffffff00579ebb8`
- 同时移除 `package/drivers/Display/DaguDisplayGlue.cpp` 里的空壳桩，并解除 `validateSwap`（槽 296）拒绝与 `surface_fallback` 的 6 次日志盲区。
- 判据：`validateSwap` 不再返回拒绝；`vsync notify` 有真实回调计数；`surface_fallback` 日志不再是 6 条后静默。
- **已解（2026-12-10，`v51`）**：90°/270° 横屏与槽 178/347/296 无关——内核一直零报错，真因在用户态 `AdrenoMetal` 的 rotation 拒绝，见 §2.3。
- **零拷贝直扫（`v52`）后**：`swap_submit`（178）/`validateSwap`（296）仍只做校验与入队，实际取帧改由 DPU 直扫；判据与拓扑见 §2.4。

### 2.2 `vsync=60` 刷新属性门控与 idle watch（M4-A1，`v51`）

旧 `NativeLegacyDisplay` 的**两处** refresh 属性实现都只认 `hz > 60`：`registerService` 只在 `hz>60` 时发布 `IOMFBDisplayRefresh`，`getRefreshAttributes` 也只在 `hz>60` 时填其字。本板当时稳定跑在 `vsync=60`（**这是策略值，不是硬件上限——面板原生 120 Hz，见 §2.5**）⇒ 不发布 refresh 属性，render server 退回自己的 1/60 s 心跳；且 **idle 之后注册的 vsync 客户端永远不会被 arm**（下一次 swap 之前没有发送者）。

- 修法（`patches/dagu-display-vsync60.patch`，102 行，由 `scripts/dagu/dagu-gop-display.py` 的 `BOARD_PATCHES` 打到组件副本）：把 60 Hz 当普通刷新率同等发布/填充；在既有 vsync 定时器上加 **250 ms idle watch**，使 idle 后注册的客户端也能被服务。
- 实测（`v51`）：`backboardd` 空闲 CPU **`31.3%` → `9.6%`**；`sensor.orient ll` 不再触发 25 s 卡死、`long update sync wait : 58:989fa1e5` 消失；`SpringBoard` **`0.09 s`** 完成 `SBRotateScenesWorkspaceTransaction`。
- 归档：`gen/img/boot-v51-display-vsync60-20261210.img`（`169,926,656 B`，SHA-256 `b437eae08dc2586dfce9740b0de0643d89e117088db801d1b9bc9110b56e3970`）；设备仓本地提交 `84d88f1`。
- ⚠️ **踩坑回顾（勘正）**：当时把 60 Hz 当成「面板原生」，是因为我们自己把 `vsync`/`vsync-fixed` 钉在 60——`v54` 后复核面板参数（§2.5）证明**硬件原生 120 Hz**。这也解释了 `hz>60` 那个门控为什么长期没被本板以外的人发现：对真正的 120 Hz 面板它正好能过；我们人为降到 60 Hz 才正好踩上它。

### 2.3 90°/270° 横屏画面不转的真实拒因（用户态 Metal，2026-12-10 钉死）

`p`/`ud` 可用；`ll`/`lr` 下 iPadOS 旋转事务已完成（`0.09 s`）但**画面仍是竖屏**。三步取证：

1. **像素级**：`sensor.orient ll` 下的实机截图（`_work/tmp/m4-v51-verify/shot-ll-live.png`、`shot-ll-check2.png`）与 `p` 下截图逐像素比对 ⇒ 内容完全一致，没有旋转。
2. **未缓冲 syslog**（`PYTHONUNBUFFERED=1`，`_work/tmp/m4-v51-verify/syslog-v51-ll.txt`）：
   ```text
   backboardd{QuartzCore}[58] <ERROR>: Failed to allocate [740 x 1600] BGRA framebuffer MTLPixelFormatBGRA8Unorm
   backboardd{QuartzCore}[58] <ERROR>: Failed to allocate [2560 x 1600] BGRA framebuffer MTLPixelFormatBGRA8Unorm   (连续多次)
   ```
   `[740×1600]` 是 render server 在横屏下要的尺寸（1600 高 − 状态栏/安全区），`[2560×1600]` 是整屏旋转后的目标。
3. **内核反证**：`gpu bo` verbose 日志里 `pid=58 (backboardd)` 对 `[2560×1600]` **零 `BoAlloc`/`BoImport`** —— 分配请求根本没进内核。

拒绝点（已对当前打包的 `NativeAdrenoMetal` 二进制 `strings` 确认编入）：

| 位置 | 行为 |
|---|---|
| `UniXNU/drivers/AdrenoMetal/NativeBridgeMetalFrontend.mm:6269-6295` | 读 `MTLTextureDescriptor.rotation`（`textureRotation(d)`）后交给 bridge |
| `UniXNU/drivers/AdrenoMetal/bridge/NativeMetalTexture.rs:73-75` | `if self.rotation != 0 { return Err("texture rotation needs the consumer's coordinate transform") }` —— 硬拒 |
| `UniXNU/drivers/GopFramebuffer/NativeLegacyDisplay.cpp:1939-1953` | `validateSwap` 只接受未变换 `1600×2560`（`options==0`、rect 全屏） |

⇒ 横屏**不是**内核 swap/扫描器问题（槽 178/347/296/`surface_fallback`/`A650BoArena` 一直零报错），也不是 UI-session stall：需在**用户态 `AdrenoMetal` 实现旋转渲染目标**（或补齐 consumer 侧坐标变换）。用户已拍板主线性能优先（M4-A2 `dpu-scanout=2` ✅ → M4-B EPSS 调频 ✅ `v54` → M4-A3 `v55` `vsync=120` → M4-C GPU M6 真中断），横屏专题延后。

### 2.4 DPU 零拷贝直扫（M4-A2，`v52`）

目标：把每帧 16 MiB 的全屏 CPU 拷贝（`copy → transfer → retire`）换成 DPU 直接取合成器的 IOSurface——显示侧 stage 1 窗口把合成器缓冲映射给 DPU，`dpu-scanout=2` 打开。四处实证：

1. **先要 stage 1 有窗口**：dagu 冷启动时 `apps_smmu` 是 `sCR0.USFCFG=0` 全局 bypass。实机回读发现 **ABL 原生已为 DPU 的 stream ID `0x0820` 预建带掩码 `0x402`（覆盖 `0x820/0x822/0xc20/0xc22`）的 SMR，挂在 `apps_smmu` bank 4**；旧 `usb.smmu` 只做无掩码精确匹配，所以长期"看不到"它（这也解释了以前为什么每次都得动态建流）。旧 `NativeUfs`（现已归档到 `package/_NO_USE/NativeUfs/`）改为掩码匹配后**一次命中 bank 4**，`dpuEnable()` 接管、零 fault 开启 Stage-1；`planDpuSmmu()`（`SmmuTakeover.h`，纯逻辑、可宿主机单测）与 `dpuAttachFresh()` 保留为**没有可接管 SMR 时的冷启动兜底**——表与 bank 先建、SMR 最后挂，首次 fault 先撤 SMR（DPU 立即回全局 bypass、不黑屏）再拆 bank。**2026-12-17 起**该职责由 `package/drivers/UfsDisk/compat/UfsDpuScanoutBridge.cpp` 承接（导出 `native_ufs_dpu_{map,state,live,smmu,check}`），`SmmuTakeover.h` 随旧驱动归档。
2. **硬件拓扑一行回读**（`startDirect()` 映射 `mdp` 后一次性只读 VIG0/VIG1 与 CTL0）：
   ```text
   DAGU-DPU: ready state=0x80000004 vig0=(sz=a000320 xy=0 addr=9c000000 str=1900) vig1=(sz=a000320 xy=320 addr=9c000000 str=1900) ctl=(l0=1000005 l1=1000028 fl=0)
   ```
   `sz=a000320` 解出 `800×2560`；两路共享平面基址 `0x9c000000`，右半屏 `VIG1.SRC_XY.x = 0x320 (800)`、`stride = 0x1900 (6400 B)`、`CTL0_FLUSH = 0x1018`（hardware clears to 0，读回 `fl=0`）。**dagu 的 DPU 是 9.2 布局**，不是参考板的 `0x15018`/`0xb8000000`/`0x2fa0`：`patches/dagu-display-scanout-kona.patch` 因此改 `kCtlFlush 0x15018 → 0x1018`、`kBootIova 0xb8000000 → 0x9c000000`、`kBootStride 0x2fa0 → 0x1900`，并在 `mode>=2` 但 `native_ufs_dpu_state` 未置 bit31 时打 `DAGU-DPU: startDirect skipped state=0x%x` 说明没走直扫的原因。
3. **每帧 5 s 死锁的真因**：显示侧 `gpuWrote()` 轮询 fence provider，`ADRENO_STUBS_SOURCE` 的弱桩原本一律 `return false` ⇒ 每 200 µs 轮询到 5 s swap 超时（表现为"掉帧/黑屏"，不是缺 GPU）。改由 `package/drivers/Adreno650/services/A650Publish.cpp` 导出真实 `native_adreno_fences` / `native_adreno_fences_detail` / `native_adreno_surface_fence` 强符号（读 `gFenceSeq`，不加锁不阻塞）覆盖；弱桩本身也改成"返回 true + 全 0"，单独编内核时不至于死锁。
4. **截屏与 console 释放时机**：零拷贝后 DPU 不再读 boot framebuffer，`screen.snapshot` / `screen.start` 先调 `native_legacy_direct_snapshot()`（弱导入）把在屏 surface 拷回 framebuffer 再取像素；`dagu_video_console_active` 不能在首帧就清（零拷贝跳过了 CPU 拷贝回调，`log.screen` 会一直为 1 污染截屏），改到首次 `accepted` swap 里清（`package/drivers/Display/DaguDisplayGlue.cpp`）。实测 `log.screen 0` 后截图像素完全锐利无撕裂（`_work/tmp/m4-v52-verify/shot-v52-logscreen0.png`）。

判据：`stats` 末行 `[usb] DPU: dpu_state=0x80000004 disp_dir=<n>`——`dpu_state` bit31 为 1 且低 3 位是 bank 号（`0xdead000n` 表示第 n 步拒绝）；`disp_dir`（`native_legacy_formats[5]`，display 自己管子实际取帧数）与 `disp_ret` 同步 1:1 增长即证明在屏画面来自 DPU 直扫。实测 `disp_cp=0`、`disp_dir 88→162→210`、`backboardd` 空闲 CPU **`1.46%`**（5 s 仅 73 ms）。归档：`gen/img/boot-v52-dpu-scanout-20261210.img`（`169,926,656 B`，SHA-256 `8cec362bba31df060ef3c6544d93a3858cf334da935f090650fa8d5d59359cd6`）；设备仓本地提交 `5463893`。

### 2.5 勘正：L81A 面板原生刷新率 = **120 Hz**（旧文「原生 60 Hz」作废）

§2.2 与 `status.md` 曾把本板面板写成「原生 60 Hz」——**错**。60 Hz 只是我们把 `vsync`/`vsync-fixed` 钉下来的值。三条只读取证：

1. **面板 XML 的刷新率字段**（`.cache/device-dump-20261201/xbl_a.img@0x3513a7` 的 XML 块；同一份文件也作为 RAW blob 收在固件仓 `../uefi-dagu/Binaries/dagu/RawFiles/Panel_L81A_42_04_0a_dualdsi_dphy_lcd_vid.xml`）：
   ```text
   <PanelDescription>L81A 42 04 0a Dual DSI DPHY Vid Mode LCD Panel (1600x2560 24bpp)</PanelDescription>
   <VerticalActive>2560</VerticalActive>
   <VerticalFrontPorch>160</VerticalFrontPorch>
   <VerticalBackPorch>18</VerticalBackPorch>
   <VerticalSyncPulse>4</VerticalSyncPulse>
   <DSIRefreshRate>0x780000</DSIRefreshRate>
   ```
   `0x780000` 是 **Q16.16 定点**：`0x780000 / 0x10000 = 120.0 Hz`（对照：60 Hz 写作 `0x3c0000`；该值在这个 dump 里也出现，但属于**别的**面板——`Panel_J2_*`/`J1S`/`K11A` 等 AMOLED，见固件仓 `RawFiles/`；同为 LCD 的 `K81` 两份 panel XML 也是 `0x780000`）。`VerticalFrontPorch = 160 (0xa0)` 正是 120 Hz 时序的 VFP（`2560+160+18+4 = 2742` 行 × 120 Hz ≈ 329 kHz 行频）。
2. **`DSIInitSequence` 里没有切刷新率的 DCS**（同一 XML 的第 81–107 行，共 20 余条）：`FD 03`（延时）、`39 B9…`/`39 BD…`/`39 E2…`/`39 D1…`/`39 BF…`/`39 BA…`/`39 D9…`/`39 B2…`/`39 E4…`（厂家 Page 切换与 Gamma/亮度表）、`39 35 00`（Set Address Mode）、`39 51 0F FF`（亮度）、`39 53 24`（Backlight Control）、`39 11`（Sleep Out）、`39 29`（Display On）——**没有任何降频/切时序命令**，即面板一上电就以 120 Hz VID 时序运行。
3. **stock FDT 只给这一路面板一组 timing**（`.cache/device-dump-20261201/fdt.dts:30298-30332`，`mi,panel-id = <0x4c383141 0x420400>` 即 **`L81A`**，`0x4c='L' 0x38='8' 0x31='1' 0x41='A'`）：
   ```dts
   qcom,dsi-supported-dfps-list = <0x78 0x3c>;                       /* 120 / 60 Hz */
   qcom,mdss-dsi-pan-fps-update = "dfps_immediate_porch_mode_vfp";   /* 纯 VFP 方式切档 */
   timing@0 {
       qcom,mdss-dsi-panel-framerate = <0x78>;    /* 120 */
       qcom,mdss-dsi-panel-width     = <0x320>;   /* 800 (双 DSI 各半屏) */
       qcom,mdss-dsi-panel-height    = <0xa00>;   /* 2560 */
       qcom,mdss-dsi-v-front-porch   = <0xa0>;    /* 160 */
   };
   ```
   本面板节点内**只有这一处 `timing@0`**（DTS 里其它 `timing@0` 分属别的 panel 节点）；DFPS 是 **120↔60 双档、靠改 VFP 实现**，不是固定 60 Hz。
4. **`../uefi-dagu/` 没有 DSI/DPU 驱动代码**（`Platforms/Xiaomi/daguPkg/` 只通过 `Include/RAW.inc` 把上面那份面板 XML 当 RAW 数据收进来）⇒ 120 Hz 不是固件侧帮我们建的，是我们自己的显示补丁把 `vsync` 钉成 60 才跑 60。

⇒ **结论**：面板硬件原生 **120 Hz**；`vsync=60` 是可控策略值。**M4-A3（`v55b`）** 已把零拷贝直扫切到 `vsync=120` 并实机验收（证据见 §2.5.1）：**实际无需改 DPU 时序常量**——面板上电即以 120 Hz VID 时序运行，`INTF1` 回读的 `per=0x11dd92 = 427 × 2742` 证明扫描侧一直按 `2742` 行时序在跑；拓扑/IOVA `0x9c000000`/`stride=0x1900`/`CTL0_FLUSH=0x1018` 亦不变（§2.4）。下一步 **M4-C GPU M6 真中断（GIC SPI 300 / INTID 332）**。

#### 2.5.1 `v55b` 实机铁证：DPU 已在 120 Hz 物理扫描（无需改 VFP 时序）

M4-A3（`v55b`）以 `"vsync=120"`（配 `vsync-fixed=1`、`dpu-scanout=2`、`dagu-epss=1`）出机；`patches/dagu-display-scanout-kona.patch`（76 行）在既有 `DAGU-DPU: ready state=…` 之后新增一行 **`INTF1`/`INTF2` 只读寄存器回读**（`0x6a800` / `0x6b000`，纯只读、不写），实机抓到：

```text
[45.578699]: DAGU-DPU: intf1=(en=1 per=11dd92 fc=143c) intf2=(en=0 per=11dd92 fc=143c)
```

- `INTF1` `en=1`（接口已使能）；`per=0x11dd92 = 1,170,834 = 427 × 2742`，而 `2742 = 2560 + 160 + 18 + 4` 正是 §2.5 面板 XML/FDT 的 120 Hz 时序总行数 ⇒ **扫描侧确实按 120 Hz 的 `2742` 行时序在跑**，不是我方补丁重算出来的。
- `fc` 是帧计数：同一行 `fc=0x143c = 5180`（`45.58 s` 时），`v55` 在 `65.10 s` 为 `fc=0x1d3d = 7485`，量级与 120 Hz 物理扫描一致。
- `INTF2` `en=0`（本板未使能第二路接口），但 `per`/`fc` 与 INTF1 同值（同源时序寄存器），可作对照。

⇒ **结论**：`vsync=120` 只需把内核侧的刷新率/刷新属性对齐到 120 Hz（`board.toml` 一个开关），**DPU 的 VFP/porch 时序常量不需要重算或修改**；`INTF1`/`INTF2` 回读是纯取证手段。运行态同时满足 `disp_hz=120`、`disp_cp=0`、`dpu_state=0x80000004`、`disp_dir == disp_ret`（`9 → 10 → 14 → 17 → 23`）与 `log.screen=0`（自动释放，截屏无叠字）；120 Hz 空闲开销（12.3 s 窗口）仅 `backboardd +384 ms`（~3.1% 单核）/ `SpringBoard +453 ms`（~3.7% 单核），电池 `24.0°C / 558 mA`。全机回归全绿（EPSS `1517/1766/1978 MHz`、GPU `670 MHz` fence `1261`、sensor `0xf`、audio `amp 0xf`、usbmux `DAGUDBG01`）。

归档：镜像 `gen/img/boot-v55b-display-120hz-datawait-20261210.img`（`169,926,656 B`，SHA-256 `7dfe3247e48930e0a5698be5677b6a553cb2486da3b2909f091ad57d3907b180`）；设备仓本地提交 `8bf2a57`（显示，`board.toml` + 补丁 + `patches/README.md`）与 `46a81ef`（同版 Data 卷 10 s 退避 `patches/xnu/dagu-data-mount-wait.patch`；该补丁已于 2026-12-17 退役删除，Data 卷等待并入 `DaguBoardInit::dagu_board_init_run_bsd()` 的早启序列，见 `patches/xnu/dagu-board-bsd-init.patch`）。

## 3. 实验时间线（2026-11-30 显示相关）

| 镜像 | 变量 | 结果 |
|---|---|---|
| `boot-defaultfb3-smp0-1910` | 174 override 放进编译区 | `No Default FB Surface` 消失；仍 4 帧；`DAGU-SURF` 探针导致 copy 前中断 |
| `boot-defaultfb4-smp0-1925` | 停用 slot dumper | 首帧 copy/transfer 恢复；仍 4 帧 |
| `boot-defaultfb5-smp0-1955` | 242 stub（success,id=0） | 未单独取证（下一版合并） |
| `boot-defaultfb6-smp0-2010` | 填 `+0x1600/+0x1618`（复用合成器 surface） | 首帧 copy 前 panic/卡死（retain 虚调用 far=0x28） |
| `boot-defaultfb7/8` | 简化 hook、只复用 root | root 非空；仍 4 帧 |
| `boot-refresh60-smp0-2055` | `hz>=60` 发布条件 | 探针再次中断 copy |
| `boot-refresh60b-smp0-2110` | 探针彻底停用 + hz>=60 | 4 帧全链路干净；`No Default FB Surface=0`；`notify=0` |
| `boot-defaultfb9-smp0-2035` | 242 stub + 174 override | 两道查询成功；仍 4 帧 |
| `boot-canoaccel2/3` | 内核注入 `CA_NO_ACCEL=1` | 注入确认执行；仍 4 帧；结论：WindowServer 无软件 server |

## 4. 用户态证据链（stackshot）

> 注：90°/270° 横屏已定因到用户态 Metal rotation（§2.3），本节是**通用** userspace 卡点取证手段，不再是该问题的首选路径。

Data 卷取证（TWRP 只读）：

```bash
cd UniXNU-dagu
python3 _work/tools/forensics/data-store/dump-data-store.py \
  --board board.toml --seed .cache/firmware/data-21H461.dbr --out /tmp/store-dump
python3 _work/tools/forensics/data-store/rebuild-data-image.py \
  --manifest /tmp/store-dump/store-manifest.json \
  --pages /tmp/store-dump/store-pages.bin \
  --seed .cache/firmware/data-21H461.dbr --out /tmp/data.img
hdiutil attach -readonly -noverify -nobrowse /tmp/data.img
```

崩溃/卡死报告：`/Volumes/<Data>/mobile/Library/Logs/CrashReporter/stacks+*.ips`（JSON，首行是头）。

符号化（`ipsw` 3.1.756，已安装）：

```bash
D="/Volumes/<SystemCryptex>/System/Library/Caches/com.apple.dyld"
ipsw dyld a2s "$D/dyld_shared_cache_arm64" <0x180000000+frame_offset>
ipsw dyld disass "$D/dyld_shared_cache_arm64" --vaddr <addr> --quiet
```

已知关键帧：

| 地址 | 符号 |
|---|---|
| `0x1cb786394` | `___semwait_signal + 8` |
| `0x18f5ecab0` | `_usleep + 64` |
| `0x189595bd8` | `___CAMetalContextCreate_block_invoke + 220` |
| `0x189563570` | `_CAMetalContextCreate + 88` |
| `0x1894c5f84` | `CA::WindowServer::AccelServer::renderer()` |
| `0x1895c5cc8` | `CA::WindowServer::AccelServer::AccelServer(...)` |
| `0x18959e22c` | `CA::WindowServer::AppleDisplay::new_server()` |
| `0x1896977a8` | `-[CAWindowServer _detectDisplays]` |
| `0x1cb780b58` | `_mach_msg2_trap + 8`（SpringBoard） |
| `0x18f65ccac` | `__BKSDisplayGetMainScreenInfo` |

同一份报告里 `processByPid[27].turnstileInfo`：

```
thread 300: blocked on 380, hops: 2, priority: 47 (com.apple.backboard.display.services)
```

`pid 58 backboardd` 的 `threadById["380"]`：`TH_WAIT`，`dispatch_queue_label=com.apple.main-thread`，`waitEvent=[0, 68836943052]`。

## 5. 为什么不是 CPU 合成

- `QuartzCore` 只有 `CA::WindowServer::AccelServer`；`AppleDisplay::new_server()` 读 `display+0x6bd5` 在 `LCD`/`TVOut` 两个分支间选择，**没有 SoftwareServer**；
- 软件光栅化 API（`CARenderSoftwareSetDestination`、`CA::OGL::SW::*`）面向客户端单棵 layer tree，不是显示服务器；
- 要 CPU 合成 = 实现 `CA::WindowServer::Server` 私有接口 + 替换 AccelServer + 修改签名系统组件，工程量大于 GPU bring-up。

## 6. 取证工具的两个坑（已修）

1. `dump-data-store.py` 的 `adb exec-out dd` 不能带 shell 重定向（`2>/dev/null` 会被 dd 当实参）；
2. toybox `dd` 默认把记录统计打到 stdout，必须加 `status=none`，否则页面数据会被污染。
