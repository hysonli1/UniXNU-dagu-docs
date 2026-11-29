# kernel 笔记（只追加；每条：结论 — 级别 — 来源）

## 配置与版本

- XNU 版本 = `xnu-10063.141.1`（OS profile `ipados-17.7.11-21H461` 决定），不要套用 27 系 profile 的补丁/结论 — 已读取 — `_work/archive/CONFIGURATION.md:182`「xnu-10063.141.1 this profile uses」
- 编译开关入口 = `configs/dagu_defconfig`，当前 23 条 `CONFIG_XNU_*`；关键：`CONFIG_XNU_NATIVE_UFS=y`、`CONFIG_XNU_NATIVE_LEGACY_DISPLAY=y`、`CONFIG_XNU_SOURCE_STORAGE=y`、`CONFIG_XNU_VERIFIED_ROOT_PROBE=y`、`CONFIG_XNU_OWNER_ROOT_TRUST=y`、`CONFIG_XNU_SHENG_PMGR=n` — 已实测 — `grep -c "^CONFIG_XNU" configs/dagu_defconfig` → 23（2026-11-30）
- `[payload] dram_size = 0x1c0000000`（7 GiB，只用 bank1，牺牲约 0.94 GiB）是第一个 bring-up 的取舍；恢复 bank0 需要把 `window-memory-excluded-ranges` 补丁从 xnu-12377 适配到 10063 — 已读取 — `_work/archive/PORTING-LOG.md:18-21`
- 组件 include = `ArmDTPlatform, ArmCpu, SoftwareAES, XnuPrelink, DarwinBoot, ShengUfs, RamBlock, VerifiedRoot` — 已读取 — `_work/archive/CONFIGURATION.md` Components 节

## 补丁序列（device 层，`patches/xnu/series`）

- 生效顺序（device 层内部）：`dagu-driverkit-headers` → 2 条 XnuPrelink 组件补丁 → `arch:sheng-platform-power` → `arch:zzz-boot-progress` → `dagu-video-physical` → `dagu-kprintf-release` → `dagu-source-storage-runtime` → `dagu-panic-logging` — 已实测 — `patches/xnu/series`（2026-11-30 读取）
- 本板用 `board.toml [os_overrides]` 的 `remove = ["kernel.patch_series"]` 停掉官方 os 层 series：官方 `zzz-boot-progress` 与本板重复且会先于 `sheng-platform-power` 应用而在 `bsd_init.c` hunk 4 失败 — 已读取 — `patches/xnu/series` 头部注释
- 顺序硬约束：`zzz-boot-progress` 必须晚于 `sheng-platform-power`（它插入后者新增的 `#if XNU_SHENG_PMGR` 块）；反过来 `git apply` 必失败。官方注释「fails on xnu-10063.141.1」是**误诊**，真因是顺序 — 已读取 — `_work/archive/UFS-INVENTORY.md:740`「the note "fails on xnu-10063.141.1" was a misdiagnosis of an ordering problem」
- `dagu-driverkit-headers.patch`（6200 行）离线补齐新版 XNU 缺的 DriverKit/TrustCache 头（原脚本从 raw.githubusercontent 取，本机不可达） — 已读取 — `patches/xnu/series` 条目说明
- `dagu-panic-logging.patch`（157 行）= capture（panic 文本 + 栈回溯写 `debug_buf`，**不碰控制台**：init 交接后写控制台会挂总线）+ flush（缓冲交 UFS 日志窗） — 已读取 — `patches/xnu/series` 条目说明
- 停用的诊断补丁：`experimental/dagu-process-diagnostics.patch`（848 行，9 个合并为 1 个；SpringBoard 结案后证明无用，trap 环一条都没收到） — 已读取 — `patches/xnu/series` 末尾注释 + `patches/README.md`

## 启动进度

- 内核已走到 `bsd_init: done` 并尝试加载 `/sbin/launchd` — 已读取 — `_work/archive/PROJECT-GUIDE.md:465`「kernel 已起完用户态之前的最后一步，开始加载 /sbin/launchd」
- 2026-11-17 的阻塞是 AMFI：`AMFI: '/sbin/launchd': unsuitable CT policy 0` → `killing pid 1: dyld signature` → panic — 已读取 — `_work/archive/PROJECT-GUIDE.md:472-474`
- **但 2026-11-20 已是「131 进程、稳定运行 284 秒、零崩溃」⇒ AMFI 阻塞已越过**；越过方式已找到：payload 构建必须带 `--owner-trust-cache`（系统二进制是 adhoc 签名，无外挂信任缓存就会被判 CT policy 0）— 已读取 — 越过证据 `_work/archive/DISPLAY-STATUS.md:10`；解法 `_work/archive/BUILD-GUIDE-20261121.md:151`
- 194 槽崩溃的真因：驱动用 macOS SDK 编译（`TARGET_OS_OSX=1` 多插 4 个 OSX-only 方法），vtable 194 槽 vs 真机 190 槽，`reportMediaState` 从 179 挤到 181 → 调错方法 — 已读取 — `_work/archive/PROJECT-GUIDE.md` §六「已解决的历史阻塞」表
- 190 槽正确的修法 = `build-arm-driver.py` 同名覆盖 + prepend iOS `TargetConditionals.h` + 按 190 槽绑定，`scripts/abi-scripts/verify-abi.py` 190/190 PASS — 已读取 — 同上表 + `_work/archive/ABI-DISCOVERY.md:79`

## 日志与取证

- 内核日志链：kprintf/printf/IOLog → `msgbufp` 环形缓冲（~128 KiB）→ BootLog 写入器每 50 ms 一轮 → `native_ufs_log_write()` → unixnu 分区尾部 32 MiB 日志窗 → TWRP `dd`（`skip=12574720 count=8192`）→ `adb pull` → `read-sheng-log.py --decode` — 已读取 — `_work/archive/BOOTLOG-SUMMARY.md:9-25`
- 日志窗布局：header 4 KiB（magic/boot_id/state，**最后写**）+ msgbuf 128 KiB + 诊断文本槽 — 已读取 — `_work/archive/BOOTLOG-SUMMARY.md` 日志窗布局表
- `state=5` 表示 panic 已落盘；`[boot_log] panic flush: round 0` 是 panic 落盘成功的标记 — 已读取 — `_work/archive/PROJECT-GUIDE.md:475`
- 日志缓冲保持 **1 MiB**；加到 8 MiB 会导致内核起不来 — 已读取 — `_work/archive/PROJECT-GUIDE.md` §七「日志缓冲区加大」行
- `native-ufs-diagnostics=1` 让 UFS 失败时 panic 并打印原因而不是静默返回，**调试期务必保留** — 已读取 — `_work/archive/PROJECT-GUIDE.md` §六 前的说明

## 已排除 / 不要再试

- 靠翻拍屏幕读内核日志 → 只有最后几行，会误判；用 BootLog 落盘 — 已排除 — `_work/archive/PROJECT-GUIDE.md` §七「panic 后靠翻拍屏幕看日志」行
- 用 QEMU 产出 `gdb-stop.json` 再跑 `audit-storage-interface.py` → 已废弃，改 radare2 + kernelcache 纯静态定位 — 已排除 — `_work/archive/PROJECT-GUIDE.md` §六 表格
- 「vtable 194 槽是设计如此 / 补齐 194 槽绑定就行」→ 见上，真机是 190 槽 — 已排除 — `_work/archive/PROJECT-GUIDE.md` §六
- 直接改 fetch/子模块来的驱动 → 重新 fetch 后全丢；改为把改动生成 patch 放 `patches/` — 已读取 — `_work/archive/PROJECT-GUIDE.md` §七（注意：现驱动已 vendored 到 `package/NativeUfs-dagu/`，此条口径已过时，见 `_work/AGENTS-review.md` A-2）

## 190 槽 ABI 定位方法（从 archive/ABI-DISCOVERY 提炼）

- 数据源是 IPSW 里的 kernelcache，**不需要 QEMU 或真机**：定位 IOStorageFamily kext → 以 `checkForMedia` 调用点为锚点批量提取调用点 → 反推完整 vtable 布局 — 已读取 — `_work/archive/ABI-DISCOVERY.md:26-78`
- 工具（现位于 `scripts/abi-scripts/`）：`compare-original-table.py`（提 vtable 原型）、`trace-slots.py` / `wide-slots.py`（扫调用点槽位偏移）、`verify-abi.py`（最终验证）— 已读取 — `_work/archive/ABI-DISCOVERY.md:179-187`
- 验收判据：`verify-abi.py` 打印 `RESULT: PASS — 190/190 slots, all key slots match` — 已实测（历史环境） — `_work/archive/ABI-DISCOVERY.md:81`
- ABI 错的后果：内核永远挂不上根卷；194 槽（macOS SDK）会让 `reportMediaState` 从 179 挤到 181 — 已读取 — `_work/archive/ABI-DISCOVERY.md:112-152`
- 修法：构建时 prepend iOS `TargetConditionals.h`（`TARGET_OS_OSX=0`），并保证该 include 路径优先于 `storage-abi/include` — 已读取 — `_work/archive/ABI-DISCOVERY.md:152-209`

## BootLog 取日志（设备操作）

- 一键：`python3 scripts/bootlog-tools/pull-bootlog.py`（自动 `fastboot boot TWRP` → `adb dd` → `adb pull` → `read-sheng-log.py --decode`）— 已读取 — `_work/archive/BOOTLOG-SUMMARY.md:53-60`
- 手动：进 TWRP → `adb shell dd if=/dev/block/by-name/unixnu bs=4096 skip=12574720 count=8192 of=/tmp/bootlog.bin` → `adb pull` → `python3 scripts/bootlog-tools/read-sheng-log.py --decode bootlog.bin --out bootlog/` — 已读取 — `_work/archive/BOOTLOG-SUMMARY.md:65-79`
- panic 场景必须挂 `boot_log_panic_flush`：padding cave 被占时 panic screen 被禁用，不 flush 则 panic 前日志丢失 — 已读取 — `_work/archive/BOOTLOG-SUMMARY.md:91-111`
