# bringup 状态（真机启动）

更新：2026-11-30（首次用本机构建产物上真机）
目标：顺利进入 iPadOS 桌面（SpringBoard）。
阶段：**卡在苹果 logo**。系统已进入用户态（fileproviderd / medialibraryd / liveactivitiesd / bluetoothd / CoreAnalytics 等在跑），但 Data 卷（`disk2`）写路径全程失败，896 s 后 panic（stackshot）。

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

## 最近验证
- 2026-11-30：首次真机启动，用户态可达、UI 未起、Data 写全失败（见上）。
## 已排除
- `display-scale` 缺失（`board.toml:340` 已 =2）；`debug-enabled` 缺失（`board.toml:341` 已 =1）。
- AMFI/trust cache 阻塞（系统已进用户态，launchd 及大量 daemon 在跑）。
- UFS 根卷只读路径（根已挂载、容器路径可读）。
