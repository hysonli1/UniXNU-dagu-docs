# `scripts/` 目录手册（2026-12-16 GNU Make `dagu.mk` 重构后现状）

> 这份文件替代原来的「脚本散在目录里、靠注释互相解释」。2026-12-16（`UniXNU-dagu@72b02b3`）已删除 17 个重复的每模块 Python 构建脚本，统一收敛为 **GNU Make `dagu.mk` + 19 个 `package/*/build.mk`** 体系。
> 用途：知道某个脚本该不该跑、被谁调用、要什么输入。组合选择见 `tools/README.md`。

## 0. 位置总览（2026-12-16 现行）

| 位置 | 数量与内容 |
|---|---|
| 设备仓 `scripts/`（根 4 个，随代码提交） | `build-arm-driver.py`（同名覆盖官方）、`build-owner-systemos-policy.py`、`package.sh`、`check-device.sh`（一键离线全仓门禁：31/31 host + 符号/脚本校验） |
| 设备仓 `scripts/dagu/`（21 文件：19 `.py` + 2 `.mk`） | 按职责分 5 类（详见 §1）：① 内核统一 Make 层（4）；② 含特异流程的内核脚本（4）；③ 用户态/插件/外部库构建器（8）；④ Boot/Payload/SysHook 打包链（4）；⑤ 离线检查器（1） |
| 设备仓 `package/*/build.mk`（19 个） | 严格「1 个一级目录 = 1 个 `.a`」，由 `scripts/dagu/dagu.mk` 显式 `include`（注释即禁用） |
| `_work/tools/build/` | `build-all.sh`、`build-boot.sh`（支持 `HOOKS_ENV=build/hooks/hooks-build.env`）、`build-userdata.sh`、`defconfig-dagu.sh`、`config-freshness.py`、`inject-menu-ui.py`、`make-sparse.py`、`verify-boot-artifacts.py` |
| `_work/tools/{forensics,monitor,diag,web-diag,dual_sys}/` | 性能取证（`dagu-trace.py`/`dagu-cdc.py`）、串口监控、设置体检、Web 测试台与双系统工具 |

## 1. 设备仓 `scripts/` 与 `scripts/dagu/` 完整清单

### 1.1 根目录脚本（4 个）

| 文件 | 作用 | 被谁引用 |
|---|---|---|
| `build-arm-driver.py` | **同名覆盖**官方脚本：prepend iOS `TargetConditionals.h` 拿 190 槽 ABI | `board.toml [kernel]` / 官方驱动构建 |
| `build-owner-systemos-policy.py` | 签名/校验 SystemOS 虚拟介质（覆盖 kit 版本，别删） | bootstrap / payload |
| `package.sh` | 官方打包入口（`unixnu release` 的板级壳） | `board.toml [package]` |
| `check-device.sh` | 一键全仓离线门禁：`macho_gate` 自测 + `dagu-cc` 自测 + `check-modules.py` + 31/31 host 单测 | 人工 / 提交前必跑 |

### 1.2 内核模块统一 Make 构建层（4 个，新体系核心）

| 文件 | 作用 | 被谁引用 |
|---|---|---|
| `dagu/dagu-make.py` | 薄入口：供 `board.toml [kernel] archives` 一行调用 `make -f dagu.mk all` | `board.toml [kernel] archives` |
| `dagu/dagu.mk` | 总控 Makefile：显式 `include` 19 个 `package/*/build.mk`、按 `DEPS` 自动补编依赖 `.a`、`-j` 并行 | `dagu-make.py` |
| `dagu/module.mk` | 单模块规则模板（`.c/.cpp/.S` 经 `dagu-cc.py` 编译 + `.d` 增量依赖 + `ar` + `macho_gate` 门禁） | 各 `package/*/build.mk` |
| `dagu/dagu-cc.py` | 薄助手：改写 XNU `.cpo.json` 调 clang、固件/ABI 生成、调 `macho_gate.py` 4 类门禁、幂等应用 `patches/scripts/dagu-ufs-archive-path.patch` | `module.mk` / `check-device.sh` |

### 1.3 4 个含特异流程的内核模块脚本（由各自 `build.mk` 调用）

| 文件 | 作用 |
|---|---|
| `dagu/dagu-gop-display.py` | 审计 21H461 `kernel.macho` 358+207 槽 vtable、生成 `IOHIDDevice.h` 与 233 条 `.set` 绑定、给上游 `GopFramebuffer` 打板级补丁（`package/Display/build.mk`） |
| `dagu/dagu-media-video.py` | 解析 Venus PAS 9 多分片固件生成 `.incbin` 汇编表并合并 `services/` 产出单 `libDaguVideo.a`（`package/Video/build.mk`） |
| `dagu/dagu-wifi.py` | 打包 4 份 QCA6390 固件并用 `libtool -static` 合并外部 `libDaguAth11kWifi.a`（`package/Wifi/build.mk`） |
| `dagu/dagu-ufs-native.py` | 编译 `package/NativeUfs` + `IOBlockStorageDevice` 基类 → `libNativeUfs.a`（配合 `CONFIG_XNU_NATIVE_UFS_ARCHIVE` 与 `patches/scripts/dagu-ufs-archive-path.patch`，`package/NativeUfs/build.mk`） |

### 1.4 用户态二进制 / 驱动插件 / 外部库构建器（8 个，按需运行）

| 文件 | 作用 |
|---|---|
| `dagu/build-dagu-ath11k-wifi.py` | 交叉编译 freestanding `libDaguAth11kWifi.a`（供 `dagu-wifi.py` 合并） |
| `dagu/build-dagu-media-audio-hal.py` | 编译并签名 CoreAudio 用户态插件 `DaguAudio.driver`（源码在 `package/Audio/hal/`） |
| `dagu/dagu-gpu-metal-bridge-variant.py` | 编译 GPU 用户态 Metal→Vulkan 桥接库 `libadreno_metal_bridge.a` |
| `dagu/dagu-gpu-metal-plugin-variant.py` | 编译并签名 GPU 用户态 Metal 插件 `AGXMetal13_3.bundle` |
| `dagu/dagu-bt-userland.py` | 修补、签名并打包蓝牙用户态 `BlueTool` / `bluetoothd` 覆盖层 |
| `dagu/dagu-wifi-userland.py` | 编译签名 `unixnu-wpa_supplicant`、打包 Wi-Fi 覆盖层与壁纸叠加 |
| `dagu/dagu-lockdown-pairtrust.py` | 二进制修补 `lockdownd`（USB 配对信任 + `create_cesm_context` 4B 跳过补丁）并签名 |
| `dagu/dagu-diag-userland.py` | 编译签名板载诊断守护进程 `dagu-diagd`（`package/Common/hwmonitor/diagd/`） |

### 1.5 Boot 镜像 / SysHook / 门禁脚本（5 个）

| 文件 | 作用 | 被谁引用 |
|---|---|---|
| `dagu/compose-hooks.py` | SysHook 单趟编排器：读 `package/_SysHook/hooks/<profile>/*.toml`，产出 `addon.bin` + `hooks.manifest` + `launchd.plist(.sig)` + `hooks-trust.json` + `hooks-build.env` | 手工 / 用户态更新后 |
| `dagu/build-dagu-owner-trust.py` | 生成含 `category=7`（daemon）的自定义 AMFI TrustCache（`--manifest` 输出至 `build/hooks/owner-trust.bundle`） | `build-boot.sh` |
| `dagu/seed-data-dagu-prefs.py` | `--skip-setup` 板级 wrapper，注入 `CAEnableDeepFramebuffer=False` 等首选项 | `board.toml [payload] skip_setup_tool` |
| `dagu/prepare-dagu-firmware.py` | 固件构建 preflight 依赖检查 | `board.toml [firmware] preflight` |
| `dagu/check-modules.py` | 检查 `board.toml`、`dagu.mk` 19/19 `build.mk`、脚本语法、`force_load` 0 重复强符号、`../UniXNU/` 零改动 | `scripts/check-device.sh` |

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
| `abi-scripts/{trace-slots,wide-slots,compare-original-table,find-callsite7}.py` | 从 kernelcache 调用点反推 vtable 布局（方法：对 kernelcache 调用点反推，历史说明已清理） |
| `bootlog-tools/pull-bootlog.py` | 一键取 BootLog：`fastboot boot TWRP` → `adb dd` → `adb pull` → 解码；`ADB`/`FASTBOOT`/`TWRP_IMG`/`SHENG_DECODER` 环境变量可覆盖 |
| `bootlog-tools/read-sheng-log.py` | msgbuf 解码器（`--decode`） |
| `bootlog-tools/decode-window.py`、`read-state-block.py` | 按时间窗解读 msgbuf / 读状态块 |
| `data-store/dump-data-store.py`、`rebuild-data-image.py` | Data 卷离线取证（dump store → 重建可挂载镜像）；**现役**，用法见 `modules/display/notes.md` §4 |
| `fdt_inventory.py` | 把原厂 FDT 导成 Markdown 硬件清单；`UNIXNU_STOCK_FDT` 指定 FDT（默认 `inputs/stock.fdt`） |

## 4. 双系统（设备操作，写分区前先备份并记录当前 GPT/槽位）

`dual_sys/` 内的脚本：`gpt.py`（GPT 校验/预留）、`partition.py`（inspect/plan/apply/verify）、`write_gpt.sh`（只写表）、`restore_gpt.py`+`restore.sh`（回滚 GPT，不回滚 F2FS）、`f2fs-shrink.c`（F2FS 缩容，需交叉编译）、`twrp.sh`（bundle 内运行）、`test_dual_sys.py`（离线测试）。
> 旧 `tests/test-data-store-dump.sh` 随 `forensics/tests/` 一起删除，目录已不存在；Data store 取证脚本仍在 `_work/tools/forensics/data-store/`（见 §3）。

## 5. 2026-11-30 删除的脚本（不可用，历史在 git）

| 文件 | 删除理由 |
|---|---|
| `dagu_build.py` | 旧「Windows 通过 SSH 驱动 Mac 构建」的封装；单机后无对象 |
| `parse_fdt.py` | 被 `fdt_inventory.py` 取代（功能子集） |
| `audit-storage-interface.py` | 依赖 QEMU `gdb-stop.json` 的旧审计路线已废弃，且断言 194 槽（真机 190）；由 `abi-scripts/verify-abi.py` 取代 |
| `bootlog-tools/pull-bootlog.ps1` | 纯 Windows PowerShell 版；单机用 `.py` |
| `.DS_Store` | 垃圾文件 |
