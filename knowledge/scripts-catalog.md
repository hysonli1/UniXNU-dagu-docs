# `scripts/` 目录手册（2026-11-30 整理后的现状）

> 这份文件替代原来的「脚本散在目录里、靠注释互相解释」。**`scripts/` 本身不能整体删除**：其中 8 个文件被 `board.toml`/`configs`/`unixnu.local.toml` 直接引用（见 §1），删掉会让构建配置悬空。
> 用途：知道某个脚本该不该跑、被谁调用、要什么输入。跑之前的完整流程见 `_work/knowledge/build-pipeline.md`。
> **整目录清除的可行性、代价与三个选项**见 [`scripts-removal-plan.md`](scripts-removal-plan.md)；优化后的全套副本在 `_work/archive/scripts-20261130/`。

## 0. 位置（2026-11-30 迁移后）

| 位置 | 内容 |
|---|---|
| 设备仓 `scripts/`（9 个，随代码提交） | `build-{arm-driver,native-ufs-dagu,dagu-a650-gmu,platform-power-dagu,gop-display-dagu}.py`、`prepare-dagu-firmware.py`、`seed-data-dagu-prefs.py`、`package.sh`、`build-owner-systemos-policy.py` |
| `_work/tools/build/` | `build-all.sh`、`build-boot.sh`、`build-userdata.sh`、`defconfig-dagu.sh`、`config-freshness.py`、`inject-menu-ui.py`、`make-sparse.py`、`verify-boot-artifacts.py` |
| `_work/tools/forensics/` | `abi-scripts/`、`bootlog-tools/`、`fdt_inventory.py`、`dump-data-store.py`、`rebuild-data-image.py`、`tests/` |
| `_work/tools/dual_sys/` | 双系统分区/恢复工具 |

本目录下文按「用途」列脚本，位置以上表为准；`tree/scripts` 只复制设备仓 `scripts/` 的 9 个 + 官方脚本。

## 0. 实测状态（2026-11-30）

整条链在本机实跑到 firmware 成功；这 8 个脚本全部实际执行过，调用点与产物见 `build-chain-2026-11-30.md` §5。

## 1. 构建链必需（被配置直接引用，不要删/改名）

| 文件 | 作用 | 被谁引用 |
|---|---|---|
| `build-arm-driver.py` | **同名覆盖**官方脚本：prepend iOS `TargetConditionals.h`，拿 190 槽 ABI（`-DNATIVE_VERIFIED_BLOCK=1` 变体） | `board.toml [kernel] archives` |
| `build-native-ufs-dagu.py` | 编译 vendored UFS 驱动（`package/NativeUfs-dagu`）+ IOBlockStorageDevice + BootLog → `libShengUfs.a`；**构建时自动应用 190 槽修正** | `archives` |
| `build-dagu-a650-gmu.py` | 编译 A650 GMU kit / 诊断探针（`package/A650`）→ `libShengUfs.a` | `archives` |
| `build-platform-power-dagu.py` | PMGR shim（`CONFIG_XNU_SHENG_PMGR=1` 时必需）→ `libShengPlatformPower.a` | `archives` |
| `build-gop-display-dagu.py` | 显示 archive：`GopFramebuffer` 是 embedded 组件，必须由本脚本产出 late.a + `build-report.json`；同时应用两个显示补丁（`BOARD_PATCHES`） | `archives` + `[kernel.embedded_components]` |
| `prepare-dagu-firmware.py` | 固件构建 preflight：把 `Binaries/pipa` 拷成 `Binaries/dagu`（已知偏差） | `board.toml [firmware] preflight` |
| `seed-data-dagu-prefs.py` | `--skip-setup` 的板级 wrapper：跑官方 skip-setup 工具后追加一个偏好（`--no-auto-dim` 相关） | `board.toml [payload] skip_setup_tool` |
| `package.sh` | 官方打包入口（`unixnu release` 的板级壳），读 `[package] unixnu` | `board.toml [package]` |

> `build-owner-systemos-policy.py` 不在这 8 个里，但 bootstrap 步骤会从 `tree/scripts` 里跑到它（设备脚本覆盖 kit 版本）；签名/校验 SystemOS 虚拟介质，别删。

## 2. 构建辅助入口（人工跑，或 §1/§2 互相调用）

| 文件 | 作用 | 备注 |
|---|---|---|
| `build-all.sh` | 一键全量/单步编译（kernel/package/firmware/payload/bootimg；`userdata` 委托 sparse 打包），内置 CA 根与 verified-root 归档路径，末尾跑 verify | 首推入口；`all`/`full` 已实测通过 |
| `build-boot.sh` | 内核→可刷 boot.img 的可复现路径：注入 `--owner-trust-cache`（默认 device `.cache/firmware/ipsw-21H461-trust.bundle`）、Data seed、`[ui] scale=4`，最后跑 verify | AMFI/菜单的必需环节 |
| `build-userdata.sh` | 从 IPSW 生成 `userdata-root.img` + Android sparse（9.4 GB raw 不能直接 flash）；需 `IPSW=` | 实测产出 8.74 GiB + 8.2 GiB |
| `defconfig-dagu.sh` | 唯一受支持的 `.config` 刷新入口：跑 `unixnu defconfig` 并记录输入 sha256 | 改 defconfig 后必须跑 |
| `config-freshness.py` | 守卫：`.config` 的输入（defconfig/fragments/profile）变了就拒绝编译 | 被 `defconfig-dagu.sh`/`build-all.sh` 使用 |
| `verify-boot-artifacts.py` | 构建门禁：`trust_cache_sha256` 非 null、FAT 有 `kernel.macho.trustcache`、`[ui] scale==4`，否则构建失败 | 不要绕过 |
| `inject-menu-ui.py` | payload 重建后把 `[ui]` 写回 `unixnu.toml`（`unixnu build payload` 不写它） | 被 `build-boot.sh` 调用 |
| `make-sparse.py` | 纯 Python 的 Android sparse v2 打包（无第三方 img2simg 依赖） | 被 `build-userdata.sh` 调用 |

## 3. 取证 / 分析工具（人工按需）

| 文件 | 作用 |
|---|---|
| `abi-scripts/verify-abi.py` | 190 槽 ABI 最终验证（`RESULT: PASS — 190/190 slots`）；`UNIXNU_WORKSPACE`/`UNIXNU_UFS_BUILD` 可覆盖路径 |
| `abi-scripts/{trace-slots,wide-slots,compare-original-table,find-callsite7}.py` | 从 kernelcache 调用点反推 vtable 布局（方法见 `modules/kernel/notes.md`） |
| `bootlog-tools/pull-bootlog.py` | 一键取 BootLog：`fastboot boot TWRP` → `adb dd` → `adb pull` → 解码；`ADB`/`FASTBOOT`/`TWRP_IMG`/`SHENG_DECODER` 环境变量可覆盖 |
| `bootlog-tools/read-sheng-log.py` | msgbuf 解码器（`--decode`） |
| `bootlog-tools/README.md` | 日志窗布局与手动步骤 |
| `fdt_inventory.py` | 把原厂 FDT 导成 Markdown 硬件清单；`UNIXNU_STOCK_FDT` 指定 FDT（默认 `inputs/stock.fdt`） |
| `dump-data-store.py` | 导出 UFS Data store 的已写页（排障 `/private/var`） |
| `rebuild-data-image.py` | 由 Data seed + dump 重建可只读挂载的 Data 卷镜像 |

## 4. 双系统（设备操作，写分区前先读 `modules/dualsys/status.md`）

`dual_sys/` 内的脚本：`gpt.py`（GPT 校验/预留）、`partition.py`（inspect/plan/apply/verify）、`write_gpt.sh`（只写表）、`restore_gpt.py`+`restore.sh`（回滚 GPT，不回滚 F2FS）、`f2fs-shrink.c`（F2FS 缩容，需交叉编译）、`twrp.sh`（bundle 内运行）、`test_dual_sys.py`（离线测试）。
`tests/test-data-store-dump.sh`：Data store dump 的冒烟测试。

## 5. 2026-11-30 删除的脚本（不可用，历史在 git）

| 文件 | 删除理由 |
|---|---|
| `dagu_build.py` | 旧「Windows 通过 SSH 驱动 Mac 构建」的封装；单机后无对象 |
| `parse_fdt.py` | 被 `fdt_inventory.py` 取代（功能子集） |
| `audit-storage-interface.py` | 依赖 QEMU `gdb-stop.json` 的旧审计路线已废弃，且断言 194 槽（真机 190）；由 `abi-scripts/verify-abi.py` 取代 |
| `bootlog-tools/pull-bootlog.ps1` | 纯 Windows PowerShell 版；单机用 `.py` |
| `.DS_Store` | 垃圾文件 |
