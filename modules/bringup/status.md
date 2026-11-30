# bringup 状态（真机启动）

更新：2026-11-30（首次用本机构建产物上真机）
目标：顺利进入 iPadOS 桌面（SpringBoard）。
阶段：**卡在苹果 logo**（`data-reset=1` 之后已有本质进展，见下）。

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

## 下一步（实验镜像已备）
- `gen/img/boot-nokdp-20261130-1345.img`（sha `721304be…`）：把 `kdp_match_name=disabled serial=1` 注入 kernel args，跳过 serial KDP，让真正的 fault 直接 panic 并被 BootLog 捕获。
- 真机 `fastboot boot` 后最多等 10 分钟再抓日志：
  - 若出现新的 panic 文本 → 按真实 fault 修（预计在显示/用户态启动路径）；
  - 若不再 panic 且进入桌面 → 收工；
  - 若不再 panic 但仍卡 logo → 转 UI/显示会话诊断。

## 最近验证
- 2026-11-30 第一次：用户态可达、Data 写全失败（store 未初始化）。
- 2026-11-30 第二次（data-reset）：Data store 正常、SpringBoard/显示客户端起来了、frameinfo 成功，但 153 s 因 debugger/stackshot 上下文二次崩溃。
## 已排除
- `display-scale` 缺失（`board.toml:340` 已 =2）；`debug-enabled` 缺失（`board.toml:341` 已 =1）。
- AMFI/trust cache 阻塞（系统已进用户态，launchd 及大量 daemon 在跑）。
- UFS 根卷只读路径（根已挂载、容器路径可读）。
