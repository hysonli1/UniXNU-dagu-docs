# display 状态

更新：2026-12-01 02:10（暂停；最后真机：`boot-canoaccel3-smp0-20261130-2245.img`）
阶段：**暂停**——内核显示链路已验证，卡点转到 GPU/Metal；快照见 `park.md`。
范围：IOMobileGraphicsFamily 的板级适配（`NativeLegacyDisplay`）、GOP 扫描输出、swap 提交/拷贝/transfer、`IOMobileFramebufferUserClient` 的 default-surface 查询。
不含：GPU（A650/AGX/GMU）本身，见 `modules/gpu/`（待建）。桌面出不来是 GPU 依赖，不是本模块的未完成项。

## 状态一句话

**内核侧显示输出链路已全部验证通过**：全屏帧能 validate → copy → transfer → retire，`default_fb_surface` 的两道查询返回成功；**屏幕仍停在启动进度画面，因为 WindowServer 在创建 Metal 上下文时被 GPU 缺失卡住**，与显示驱动无关。

## 基本参数（dagu / iPadOS 17.7.11 21H461）

| 项 | 值 |
|---|---|
| 面板模式 | 1600 × 2560，BGRA8888（`'BGRA'`） |
| 行宽 stride | 6400 B（1600 × 4） |
| 每帧字节 | 16,384,000 B（1600×2560×4） |
| 扫描输出物理地址 | `0x9c000000`（GOP framebuffer，16 MiB 窗口） |
| 内核虚拟映射 | 启动时建立，代码中记作 `gBootVirtual`（每次启动不同，例如 `0xfffffff17de23000`） |
| 刷新率 | 60 Hz（`vsync=60`，`vsync-fixed=1`） |
| 显示后端开关 | `offline-legacy-gop=1` 等 offline-legacy-* 系列（`board.toml`） |
| ADT 显示参数 | `display-scale=2` |

## 代码与补丁位置

| 角色 | 路径 |
|---|---|
| Apple 显示族（预链接） | `IOMobileGraphicsFamily` / `IOMobileFramebufferLegacy`（kernelcache 内） |
| 官方板级组件 | `UniXNU/drivers/GopFramebuffer/NativeLegacyDisplay.cpp` |
| 设备 glue（我们实现） | `UniXNU-dagu/package/DaguDisplayGlue.cpp` |
| ABI 生成器 | `UniXNU-dagu/scripts/build-gop-display-dagu.py`（`named` 槽表） |
| 帧信息补丁 | `patches/dagu-display-frameinfo.patch`（槽 213 `supportedFrameInfo`） |
| soft-guard 补丁 | `patches/dagu-display-softguard.patch`（槽 211/306） |
| default-surface 补丁 | `patches/dagu-display-defaultfb.patch`（槽 174 override；当前含 242 stub） |
| 构建 | `_work/tools/build/build-all.sh kernel-boot`（`EXTRA_KERNEL_ARGS` 追加到 boot.img） |

## 已验证（附证据）

1. **vtable 绑定正确**（`kernel.macho` 实测）：
   - `__ZTV+0x580` → `NativeLegacyDisplay::opaque174Ejj`（对象 `vptr+0x570`，即 default-surface 存在性查询）；
   - `__ZTV+0x7a0` → `IOMobileFramebufferLegacy::opaque242Ev`（对象 `vptr+0x790`，id 查询，Apple 原实现）；
   - `__ZTV+0x6a8` → `opaque211E...`、`__ZTV+0x6b8` → `supportedFrameInfo...`、`__ZTV+0x9a0` → `opaque306E...`；
   - `__ZTV+0x920` → `kickSwapQueue`、`__ZTV+0x950` → `validateSwap`。
2. **swap 全链路连续成功**（最近日志 `boot-canoaccel3-smp0-20261130-2245/untagged-44eba3fb/msgbuf.txt`）：
   - `DAGU-SWAP: validate=4 accepted=1 reason=0 request=... display=1600x2560`；
   - `DAGU-DISPLAY P5: copy=4 ticks=... bytes=16384000`、`transfer=4 status=0x0`；
   - 每帧完整离开内核（retire 无错误）。
3. **default_fb_surface 修复生效**：
   - `DAGU-DEFAULT: slot174 requested, cached=... -> 1`（槽 174 返回存在）；
   - `DAGU-DEFAULT: slot242 -> success id=0`（槽 242 由我们的 stub 回答）；
   - `No Default FB Surface` 计数 **0**。
4. **帧信息查询**：`DAGU-FRAMEINFO: call=1 count=1 mask=0 Success`（槽 213 按 e5 记录返回）。
5. **危险探针已停用**：`dagu_dump_surface_slots()` / `dagu_probe_surface()` 不再执行（曾因解引用未映射堆指针导致 copy 前进展中断）。

## 已知偏差 / 未验证

| 项 | 现状 | 风险 |
|---|---|---|
| 槽 242 返回值 | **stub 返回 success + id=0**，不是真实 IOSurface id | 若未来 UI 某阶段校验真实 id，会失败；需在 GPU 可用后回归验证 |
| `installDefaultSurface()` | 官方组件只留调用点，**无实现**；我们未实现 | 原厂在此创建默认 IOSurface 并填 `+0x1618`；当前靠 slot 174/242 绕过 |
| `+0x1600` / `+0x1618` | 语义已逆出：`+0x1600` = `IOCoreSurfaceRoot` 服务，`+0x1618` = 默认 IOSurface；我们**不再填**（曾填合成器 surface 导致首帧 copy 前卡死） | 需要真实实现时再填，且不能复用合成器 surface |
| `IOMFBDisplayRefresh` 发布 | `native_legacy_set_refresh_properties()` 仍是 `return false`（实验实现曾在 `registerService` 触发栈保护 panic，已回退） | vsync 客户端仍为 0；但根因是 GPU 阻塞，不是该属性 |
| vsync 通知 | `DAGU-VSYNC: notify` 始终 0 | 与 render server 未建立一致；GPU 可用后需复查 |
| 槽 211 / 306 soft-guard | 只返回 success，不填调用方结构 | 当前 walk 能通过；若后续调用方读结构可能出问题 |
| 槽 213 帧信息 | 固定 `count=1, mask=0, 空 key` | 基于 e5 记录；本板未做其它取值验证 |

## 当前阻塞（不在本模块内）

最近一次 stackshot（`stacks+bluetoothd-*.ips`，ipsw 符号化）：

```
backboardd 主线程:
  ___semwait_signal ← _usleep(100ms 循环)
  ← ___CAMetalContextCreate_block_invoke
  ← _CAMetalContextCreate
  ← CA::WindowServer::AccelServer::renderer()
  ← CA::WindowServer::AppleDisplay::new_server()
  ← -[CAWindowServer _detectDisplays]
SpringBoard 主线程:
  _mach_msg2_trap ← BKSDisplayServicesGetMainScreenInfo
  ← BKSDisplayServicesStart ← FBSystemShellInitialize
```

- A650 GPU 9 个阶段全部 `shell: not run`，`DAGU-ADRENO: ... refusing to publish`；
- `CA_NO_ACCEL=1` 通过内核 exec 注入已验证执行（`DAGU-CA: injected ... pid=1` ×6），但 UI 仍 4 帧：iOS 17 的 WindowServer **没有软件 server**（`new_server` 只在 LCD/TVOut 两个 AccelServer 之间选），CPU 合成等于重写 render server，不作为路线。

## 最近镜像 / 日志

| 镜像 | sha256 | 结果 |
|---|---|---|
| `gen/img/boot-canoaccel3-smp0-20261130-2245.img` | `a3a8e4a15bff97023212ff2aa6e33c62e2fab1356be96577f6d4b11d28087a8c` | 4 帧、无 panic、`DAGU-CA` 注入确认、`DAGU-DEFAULT` 成功 |
| 日志 | `gen/bootlog/boot-canoaccel3-smp0-20261130-2245/untagged-44eba3fb/` | 1 MiB msgbuf，uptime 473 s |

## 下一步（本模块）

1. **暂无独立功能开发**：display 输出链路已通，桌面受 GPU 阻塞；
2. GPU 可用后回归：
   - 用真实 `installDefaultSurface` 替换 slot 242 stub（填 `+0x1600/+0x1618`，创建独立 IOSurface，不复用合成器 surface）；
   - 复查 `vsync notify` 与 `IOMFBDisplayRefresh` 发布；
   - 验证 211/306 结构填充是否仍为 soft-guard 即可。
3. 收尾：把已验证的最小修复（槽 174 + 探针移除 + 60Hz 发布条件）与实验性改动（242 stub、CA_NO_ACCEL 补丁）分开整理，功能确认后再提交。
