# bringup 状态（真机启动）

更新：2026-11-30（首次用本机构建产物上真机；下方各节均为当时的原始记录）

> **2026-12-17 顶层现状（本节为最新真值，优先于下方历史）**：
> - 存储栈已是**单 47 GiB 动态 APFS 整盘容器**（`package/drivers/UfsDisk/`，Wave 2 真机验收通过），不再有 `NativeUfs` 三容器 + RAM 影子盘 + overlay 的 Data 写失败模式；旧驱动归档在 `package/_NO_USE/NativeUfs/`。
> - `owner-staged-apps=1`（33 个预装系统应用叠挂 + `IconState.plist >= 2500 B` 自愈）已真机验收通过：`UniXNU-dagu@61f3cdb`，黄金镜像 `gen/img/boot-staged-apps-selfheal-20261217-0845.img`。
> - `package/` 已重组为 **`core/`、`soc/`、`drivers/`、`_NO_USE/` 四层**（`Common`/`Board`/`SysHook` 在 `core/`，`Qcom` 在 `soc/`，外设驱动在 `drivers/`）；用户态脚本在 `scripts/dagu/userland/`，SysHook Phase 3 已收口（`compose-hooks.py` 唯一编排 + `build/hooks/hooks-build.env` 自动加载）。
> - 下方「本次启动」到「第七次」记录的是 **2026-11-30 早期三容器阶段**的 bring-up 过程，作为历史证据链保留；其中的 `disk2s1`、`NativeUfs`、Data store/overlay 现象均属该阶段。

目标：顺利进入 iPadOS 桌面（SpringBoard）。
阶段（2026-11-30）：**已突破**——`boot-nokdp` 不再 panic，用户态持续存活，显示管线已连续提交全屏帧（1600×2560×4）。现在需要确认屏幕内容（是否已出 UI / 卡在某静态画面）。

## 本次启动
- 镜像：`gen/img/boot-unixnu-full-20261130-0813.img`（`fastboot boot`，未写分区）。
- 日志：`gen/bootlog/boot-unixnu-full-20261130-0813/untagged-2ffc20a56/`（`msgbuf.txt` 1 MiB 环，仅保留最后 ~100 s：uptime 796→896 s；早段被刷屏覆盖）。
- 结果：用户态大量服务正常启动；UI 未出现；随后 panic。

## 关键证据
- `disk2: device is not ready` ×5,406；`IOBlockStorageDriver; executeRequest: request failed to start!` ×4,720（msgbuf.txt:1-10 起，全程）。
- `apfs_vnop_pageout ... disk2s1 ... returned 16 (EBUSY)` ×127（如 msgbuf.txt:111）。
- `nx_corruption_detected` / `obj_checksum_verify` 失败 ×275（APFS 元数据校验和错误）。
- `ustate: caching container path {...}` 持续出现 ⇒ `/private/var` 已挂载、用户态在跑（但写缓存失败）。
- 尾部 panic：`thread wait info count mismatch while capturing snapshots for task ... @kern_stackshot.c:3451`（msgbuf.txt:11875）。

## 判断（根因方向）
持久 Data store 未按本次 seed 初始化：store 在 `unixnu` 分区尾部（约 15 GiB 起、32 GiB 大），只有 `data-reset=1/2` 才会丢弃旧内容并重建。旧 store（上一个安装）与本次新 Data seed 不匹配时，RamBlock 保留旧 store 但不启用 overlay，于是**每次写返回 kIOReturnNotReady** → APFS 循环报错（设备源码注释已写明此失败模式：`board.toml:232-233`、`NativeRamBlock.cpp:210-260`）。

## 下一步
1. 用一次性 `data-reset=1` 镜像启动（重建 store）：`EXTRA_KERNEL_ARGS="data-reset=1" build-boot.sh` → `fastboot boot` 该镜像。
2. 再次正常启动 08:13 版 boot.img，抓新日志确认 `disk2` 报错消失、SpringBoard 是否起。
3. 若 store 正常但仍卡 logo：转入显示/UI 会话诊断（重点 `backboardd` / `SpringBoard` / `FrontBoard` / `IOSurface` 的 copy 次数与崩溃点），display-scale 与 debug-enabled 已配置，不再是首要嫌疑。

## 2026-11-30 第二次启动（`boot-data-reset-20261130-1310.img`，已修 Data store）
- 日志：`gen/bootlog/boot-data-reset-20261130-1310/untagged-44116b6d/`（1 MiB 环，51.9→153.5 s；`msg_bytes=201306`）。
- **Data store 已正常**：`device is not ready` 0 次；`NativeRamBlock: driver started`（57.0 s）；`disk2s1 volume Data` mount-complete（68.23 s，uuid `31F4E510…`），`tx_flush: disk2 xid 51` 成功；APFS 无损坏日志。
- **用户态比上次深很多**：`SpringBoard[27]`（119.9 s）、`runningboardd[26]`、`backboardd` 容器（137.3 s）、`IOMobileFramebufferUserClient` 映射 display type 0（137.5 s）、`DAGU-FRAMEINFO: call=1 count=1 mask=0 Success`（137.7 s，说明 frame-info 补丁已生效且被 UI 调用）。
- 显示链路：`IOMobileFramebufferLegacy` 元类/尺寸匹配（P1）、`start=1 publish=1`（P3，67.48 s）、presenter `attached=1 started=1`（P5）。
- 其他现象：`vm_swap_create_file failed @ 67 secs`（在 Data 挂载前，属启动顺序噪声）；`serial=3` 初始化了 serial KDP（本板无串口）。
- **仍 panic**（153.5 s）：`pmap.c:3514 Assertion failed: not_in_kdp`。符号化：`posix_spawn → vm_map_destroy → pmap_destroy → pmap_destroy_internal → pmap_tt1_deallocate`；`not_in_kdp` 定义于 `vm/vm_map.c:827`（初值 1），只在 `handle_debugger_trap` 期间被置 0 —— 说明 panic 时**另一颗 CPU 正在 debugger/stackshot 上下文**。
- 与已知失败链吻合：显示会话若停滞 → watchdog 发 stackshot → stackshot 里二次崩溃（脚本注释记录的 93 s data-abort）。本次的二次表现是 pmap 断言；`serial=3` 的 serial KDP 会把真正的第一次 fault 静默挂起，因此看不到原始原因。

## 第三次启动（`boot-nokdp`，已跳过 serial KDP）
- 日志：`gen/bootlog/boot-nokdp-20261130-1345/untagged-44399ba3/`（52.2→199.9 s；`state=2`，无 panic）。
- **不再 panic**：`kdp_match_name=disabled serial=1` 绕开 serial KDP 后，之前的 `pmap.c:3514 not_in_kdp` 断言消失（间接证明它是 debugger/KDP 上下文的二次现象）。
- **显示管线真实出帧**（158.6–161.1 s，共 6 帧）：
  - `DAGU-SWAP: validate=N accepted=1`、`reqdims=1600x2560`、`prepare_scanout -> true`；
  - `DAGU-DISPLAY P5: copy=N ticks=... bytes=16384000` → `transfer=N status=0x0` → `retire=N`（16,384,000 B = 全屏 4 B/px）。
  - 之后（161–200 s）无新帧，但系统仍活着（`ustate: caching container path` 持续），说明不是 panic，而是 UI 停在某个静态画面/等待输入。
- 时间线：Data mount 68.2 s（`disk2s1 volume Data`，uuid `31F4E510…`）→ SpringBoard[27] 122.2 s → frameinfo 127.8 s → 首帧 158.6 s。

## 第四次（日常镜像）
- `board.toml` 默认加入 `kdp_match_name=disabled`（本板无串口，serial KDP 会吞真 fault）→ 重打 `gen/img/boot-normal-20261130-1400.img`（sha `407d6af5…`，29 args，verify OK）。
- 顺带修 `build-boot.sh` 在 bash 3.2 + `set -u` 下空数组展开报 unbound 的 bug。

## 第五次（显示判定实验）
- 现象：`boot-nokdp` 日志里 `DAGU-VIDEO: console released to the compositor`（159.8 s，内核控制台已让出），6 帧 `copy/transfer/retire` 全部成功，但**屏幕仍停在苹果 logo**。
- 判定：可能是「我们写的 framebuffer 不是面板扫描的地址」，也可能是「DPU 已停扫、面板自刷新保留旧图」。
- 已准备 `gen/img/boot-fb-paint-20261130-1400.img`（sha `4e7f6bc4…`，kernel `952f79e3…`）：`dagu-paint=2` 会在**每次 transfer 后**把 4 条色带（红/绿/蓝/白）写进 `gBootVirtual` 并记录 3 点 readback。
  - 屏幕变成 4 色带 → 扫描映射正确，问题在 UI 帧的源/格式；
  - 屏幕仍是 logo → 面板扫描的不是这个地址（或 DPU 已停扫），需查 DPU/DSI 实际扫描地址与 vsync。

## 第六次（paint=2 判定结果）
- 真机：屏幕出现红/绿/蓝/白 4 条横带 → **面板扫描的就是 `gBootVirtual`（0x9c000000）**，内核写入可见；`DAGU-PAINT ... readback=00ff0000/0000ff00/00ffffff` 也证明内存写入正确。
- 但 paint=2 是每帧重刷，无法区分「合成器帧有没有写进来」。已准备 `boot-fb-paint1-20261130-1410.img`（`dagu-paint=1`，只在首帧后刷一次）：后续合成器帧若真写进扫描缓冲，会把色带覆盖掉。
  - 色带被覆盖成 logo/其他画面 → copy 路径正常，那 6 帧就是 boot-progress/logo 内容，问题在 UI 栈没出画面；
  - 色带一直保留 → 合成器的 copy 没落到扫描缓冲（目标地址/路径问题）。

## 第七次（paint=1：又 panic，但排除了 KDP）
- `dagu-paint=1` 镜像在 ~124 s 又以同一个 `pmap.c:3514 not_in_kdp` panic（本次 `kdp_match_name=disabled` 已生效）→ **不是 serial KDP**，而是有另一条 debugger/stackshot 路径把 `not_in_kdp` 清 0（上次 nokdp 活到 200 s 只是没撞上）。
- 该镜像 panic 早于出帧（上轮首帧 ~158 s），所以「合成器帧是否落到扫描缓冲」仍未判定。
- 新增诊断补丁 `patches/xnu/dagu-debug-trace.patch`（series 已登记）：`handle_debugger_trap` 打 `DAGU-DBG: trap exc/code/sub/op/nik`，stackshot 入口打 `DAGU-DBG: stackshot enter count`。镜像 `gen/img/boot-dbgtrace-20261130-1430.img`（sha `154d31d6…`）。
- 下次启动若再 panic，日志会直接显示 trap 的 op（2=stackshot）与次数，可判定是 watchdog stackshot 还是别的 trap。

## 下一步
1. **需要真机观察**：屏幕现在显示什么（苹果 logo / Hello / 语言选择 / 锁屏 / 桌面）？是否响应触摸/按键？
2. 若画面静态且无输入设备：确认触摸驱动是否缺失（`IOHIDFamily` 已加载，但没有触摸 controller 的组件日志），需要补触摸或先用串口/USB 键盘。
3. 若画面应为 UI 但显示异常（黑屏/花屏）：给显示驱动加**帧内容校验**（copy 后算 CRC/直方图），确认提交的帧不是全黑/全零。

## 最近验证
- 2026-11-30 第一次：用户态可达、Data 写全失败（store 未初始化）。
- 2026-11-30 第二次（data-reset）：Data store 正常、SpringBoard/显示客户端起来了、frameinfo 成功，但 153 s 因 debugger/stackshot 上下文二次崩溃。
## 已排除
- `display-scale` 缺失（`board.toml:340` 已 =2）；`debug-enabled` 缺失（`board.toml:341` 已 =1）。
- AMFI/trust cache 阻塞（系统已进用户态，launchd 及大量 daemon 在跑）。
- UFS 根卷只读路径（根已挂载、容器路径可读）。
