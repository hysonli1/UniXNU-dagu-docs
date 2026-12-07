# display notes（证据与方法）

更新：2026-12-08（补 dagu `kernel.macho` 侧坐标与 v12h VSYNC 真实绑定）

本文件只放**可复核的证据、命令和逆向结论**；状态摘要见 `status.md`。

## 1. vtable 与槽位（21H461 / dagu）

对象布局：`vptr = __ZTV + 0x10`，父类调用 `vptr + N*8` 即 `__ZTV + 0x10 + N*8`。

| 槽 | `__ZTV` 偏移 | 绑定到 | 用途 |
|---|---|---|---|
| 174 | `+0x580` | `NativeLegacyDisplay::opaque174Ejj` | `default_fb_surface` 的“是否存在默认 surface”查询 |
| **178** | `+0x5a0` | **`NativeLegacyDisplay::swap_submit`** = `0xfffffff00578f224`（dagu VA） | 提交 swap；**90°/270° 横屏 stall 的内核嫌疑槽**（v12h 实测零报错） |
| 211 | `+0x6a8` | `NativeLegacyDisplay::opaque211EjPvj` | soft-guard（只回 success） |
| 213 | `+0x6b8` | `NativeLegacyDisplay::supportedFrameInfoEjPjPcS0_` | 帧信息（count=1, mask=0, 空 key） |
| 242 | `+0x7a0` | `IOMobileFramebufferLegacy::opaque242Ev` | 取 surface id；当前由我们 override 成 stub（`success, id=0`） |
| 290 | `+0x920` | `NativeLegacyDisplay::kickSwapQueueEv` | swap 队列推进 |
| 296 | `+0x950` | `NativeLegacyDisplay::validateSwapEPK25OriginalLegacySwapRequest` = `0xfffffff005795bb4`（dagu VA） | 校验（此前我们在此拒绝过 swap，v12h 已解除拒绝） |
| 306 | `+0x9a0` | `NativeLegacyDisplay::opaque306EPvb` | soft-guard（只回 success） |
| **347** | `+0xad8` | **`0xfffffff0057941f8`（dagu VA）** | surface/refresh 路径上的第二个可疑点（v12h 实测零报错） |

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
- 同时移除 `package/Display/DaguDisplayGlue.cpp` 里的空壳桩，并解除 `validateSwap`（槽 296）拒绝与 `surface_fallback` 的 6 次日志盲区。
- 判据：`validateSwap` 不再返回拒绝；`vsync notify` 有真实回调计数；`surface_fallback` 日志不再是 6 条后静默。
- **未解**：90°/270° 横屏稳态 UI-session stall（槽 178/347/296 + `A650BoArena` 内核侧全零报错）⇒ 走 §4 stackshot 取证。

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
