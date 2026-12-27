# `scripts/` 目录手册（2026-12-17：GNU Make `dagu.mk` + Wave 2 单容器 + SysHook 编排后的现行布局）

> 这份文件替代原来的「脚本散在目录里、靠注释互相解释」。2026-12-16（`UniXNU-dagu@72b02b3`）已删除 17 个重复的每模块 Python 构建脚本，统一收敛为 **GNU Make `dagu.mk` + 19 个 `package/{core,soc,drivers}/*/build.mk`** 体系（2026-12-17 重组为 4 层目录）。
> **2026-12-17 同步**：脚本按「谁来跑」分层定型——设备仓 `scripts/` 根只剩 2 个；内核引擎/内核特异模块/固件与镜像/SysHook 编排与门禁仍留在 `scripts/dagu/`；**7 个手工触发的用户态/GPU 编译脚本下沉到 `scripts/dagu/userland/`**；单 47 GiB APFS 容器构建器 `build-single-apfs-image.py` 与其端到端测试进入正式清单（旧的 `build-userdata.sh` + `make-sparse.py` 退役）。
> 用途：知道某个脚本该不该跑、被谁调用、要什么输入。组合选择见 `_work/tools/README.md`。

## 0. 位置总览（2026-12-17 现行）

| 位置 | 数量与内容 |
|---|---|
| 设备仓 `scripts/`（根 **2 个脚本** + `dagu/` 目录，随代码提交） | `build-arm-driver.py`（同名覆盖官方）、`check-device.sh`（一键离线全仓门禁，**4 阶段**） |
| 设备仓 `scripts/dagu/`（顶层 **16 文件**：14 `.py` + 2 `.mk`） | ① 内核统一 Make 层与门禁（5，含 `macho_gate.py`）；② 含特异流程的内核模块脚本（4）；③ 固件与镜像（3）；④ SysHook 编排与信任/首选项（3）；⑤ 离线检查器（1）。详见 §1.2–§1.6 |
| 设备仓 `scripts/dagu/userland/`（**7 个**） | 手工触发的用户态/GPU/音频/信任/蓝牙/Wi-Fi/诊断编译脚本，**不被 `dagu.mk` 自动调用**。详见 §1.7 |
| 设备仓 `scripts/dagu/tests/`（**1 个**） | `test_single_apfs_builder.py`：单容器镜像构建器端到端测试（`hdiutil` 挂到 `/tmp` 下的显式 mountpoint，手工跑） |
| 设备仓 `package/{core,soc,drivers}/*/build.mk`（**19 个**） | 严格「1 个模块目录 = 1 个 `.a`」（`core` 3 + `soc` 1 + `drivers` 15），由 `scripts/dagu/dagu.mk` 显式 `include`（注释该行即禁用） |
| 设备仓 `scripts/build/`（**6 个现役**，2026-12-27 自 `_work/tools/build/` 迁入） | `build-all.sh`（新增 `hooks` 子步骤）、`build-boot.sh`（自动加载 `build/hooks/hooks-build.env`）、`defconfig-dagu.sh`、`config-freshness.py`、`inject-menu-ui.py`、`verify-boot-artifacts.py`。详见 §2 |
| `_work/tools/{forensics,monitor,web-diag,dual_sys}/` | 性能取证（`dagu-trace.py`/`dagu-cdc.py`）、串口监控、Web 测试台与双系统工具 |

**2026-12-17 归档/清理**（都能从 git 历史取回；`package/_NO_USE/` 不参与构建）：

- `scripts/build-owner-systemos-policy.py` → `package/_NO_USE/scripts/`（旧三容器 owner 签名介质，Wave 2 单容器不再需要）。
- `scripts/dagu/dagu-ufs-native.py` → `package/_NO_USE/scripts/`（旧 `NativeUfs` 三容器归档的构建器，由 `dagu-ufs-disk.py` 取代）。
- 根目录 `package.sh`（`unixnu release` 的板级壳）已删除；它读的模板 `porting.toml` / `unixnu.local.toml.example` / `local.toml.example` 一并清理（现役只用 `unixnu.local.toml` + `unixnu.lock`）。
- `_work/tools/build/build-userdata.sh` 与 `make-sparse.py` **随 Wave 2 退役**：单 47 GiB APFS 整盘镜像已不需要「9.4 GB raw 不能直接 flash」的三容器 userdata 路线，raw + Android sparse 编码与自检都由 `scripts/dagu/build-single-apfs-image.py` 自带（见 §1.4）。

## 1. 设备仓 `scripts/` 与 `scripts/dagu/` 完整清单

### 1.1 根目录脚本（2 个）

| 文件 | 作用 | 被谁引用 |
|---|---|---|
| `build-arm-driver.py` | **同名覆盖**官方脚本：prepend iOS `TargetConditionals.h` 拿 190 槽 ABI | `board.toml [kernel]` / 官方驱动构建 |
| `check-device.sh` | 一键全仓离线门禁，**4 阶段**：① `scripts/dagu/macho_gate.py --self-test`；② `dagu-cc.py` 自测（含 `apply-patches` 幂等）；③ `check-modules.py`（board 接线 / `dagu.mk` 模块 / `-force_load` 路径 / `../UniXNU/` 零改动）；④ 自动发现并运行 `package/**/run-host-tests.sh`（**跳过 `package/_NO_USE`**，逐个跑完再汇总，不硬编码套件数） | 人工 / 提交前必跑 |

### 1.2 内核模块统一 Make 构建层与门禁（5 个，新体系核心）

| 文件 | 作用 | 被谁引用 |
|---|---|---|
| `dagu/dagu-make.py` | 薄入口：供 `board.toml [kernel] archives` 一行调用 `make -f dagu.mk all`（`all`/`<Module>`/`list`/`clean`，`--tree`、`-j`） | `board.toml [kernel] archives` |
| `dagu/dagu.mk` | 总控 Makefile：显式 `include` 19 个 `package/{core,soc,drivers}/*/build.mk`、按 `DEPS` 自动补编依赖 `.a`、`-j` 并行；内核模块构建前调 `apply-patches`（`:123`）把 `patches/scripts/*.patch` 幂等打到 `$(TREE)` | `dagu-make.py` |
| `dagu/module.mk` | 单模块规则模板（`.c/.cpp/.S` 经 `dagu-cc.py` 编译 + `.d` 增量依赖 + `ar` + `macho_gate` 门禁；`CUSTOM_BUILD` 可整体接管） | 各模块 `build.mk` |
| `dagu/dagu-cc.py` | 薄助手：改写 XNU `.cpo.json` 调 clang、固件/ABI 生成、调 `macho_gate.py` 4 类门禁；子命令 `apply-patches` 逐条 `git apply --check -R` 判已打、否则 `git apply`，天然幂等；自带 self-test | `module.mk` / `dagu.mk` / `check-device.sh` |
| `dagu/macho_gate.py` | Mach-O 静态门禁（原 `package/Common/gate/macho_gate.py`，2026-12-17 迁入）：ctor/slot、入口弱符号、重复/越权拦截、运行期字符串 4 类硬红线；自带 `--self-test` | `dagu-cc.py` / `check-device.sh` / host 测试 |

### 1.3 含特异流程的内核模块脚本（4 个，由各自 `build.mk` 的 `CUSTOM_BUILD` 调用）

| 文件 | 作用 | 引用点 |
|---|---|---|
| `dagu/dagu-gop-display.py` | 审计 21H461 `kernel.macho` 358+207 槽 vtable、生成 `IOHIDDevice.h` 与 233 条 `.set` 绑定、给上游 `GopFramebuffer` 打 5 个板级补丁（`BOARD_PATCHES`，`:135`；`apply_board_patches()`，`:709`）、`--with-presenter` 接显示 glue | `package/drivers/Display/build.mk` |
| `dagu/dagu-media-video.py` | 解析 Venus PAS 9 多分片固件生成 `.incbin` 汇编表，编译 `package/drivers/Video/` 全部内核 TU 并产出单 `libVideo.a`（13 个 `.o` + 生成汇编） | `package/drivers/Video/build.mk` |
| `dagu/dagu-wifi.py` | 编译 `package/drivers/Wifi/` 的 Phase A/B（PCIe + 十路 GCC + QMP PHY + iATU + Apps SMMU/MHI），打包 4 份 QCA6390 固件，并用 `libtool -static` 合并外部 `libDaguAth11kWifi.a` | `package/drivers/Wifi/build.mk` |
| `dagu/dagu-ufs-disk.py` | **Wave 2 现役存储构建器**：产出 `libUfsDisk.a`（`package/drivers/UfsDisk` 的 hal/engine/iokit/compat + 外部 `IOBlockStorageDevice.o`/`BootLog.o`/`NativeRamBlock.o` 三个对象）。不能用通用 `dagu-cc.py` 规则的原因写在 `package/drivers/UfsDisk/ARCHITECTURE.md` §7：要以 `TARGET_OS_OSX=0` 编 190 槽 iOS ABI、改写注册宏、清 `__DATA,__mod_init_func` 类构造器并 globalize。归档路径供 `CONFIG_XNU_NATIVE_UFS_ARCHIVE={tree}/build/dagu/libUfsDisk.a` | `package/drivers/UfsDisk/build.mk` |

> 已归档：`dagu/dagu-ufs-native.py`（旧三容器 `package/NativeUfs` 构建器）→ `package/_NO_USE/scripts/`；它产出的 `libNativeUfs.a` 只在 `dagu.mk` 注释里保留回退说明。

### 1.4 固件与镜像（3 个 + 1 个测试）

| 文件 | 作用 | 被谁引用 |
|---|---|---|
| `dagu/prepare-dagu-firmware.py` | 固件构建 preflight 依赖检查 | `board.toml:68` `[firmware] preflight` |
| `dagu/build-dagu-ath11k-wifi.py` | 交叉编译 freestanding `libDaguAth11kWifi.a`（把 `package/drivers/Wifi/ath11k/` 的 dagu 适配层叠到 Ath12kWifi workspace，arm64-apple-ios17.0、内部符号 `_nwk` 前缀、只导出 `_nw_wifi_*`） | `dagu-wifi.py` 合并前的前置产物 |
| `dagu/build-single-apfs-image.py` | **离线单 47.00 GiB APFS 整盘镜像构建器**：98,566,144×512 B（12,320,758×4 KiB）、保护 MBR + 主/备 GPT（`first_usable=40`，LBA 40 起 4 KiB 对齐的 `Apple_APFS`）、容器内恰好两个卷（OS `Role=SYSTEM` 保留原 UUID / Data 新建）；一次产出 **raw + Android sparse v2 + JSON 清单**（层表 / GPT CRC / Data UUID 自检）。需 `sudo` 与本机 `newfs_apfs`/`hdiutil`；`--skip-setup` 决定是否预置首选项 | 人工；`build-all.sh userdata` 只打印它的完整命令 |
| `tests/test_single_apfs_builder.py` | 上述构建器的端到端测试：在 `/tmp/dagu-apfs-test-<pid>/` 内用 1 GiB→3 GiB 的 mock 容器（`nx_max_file_systems` 随容器大小变化，256 MiB 撑不住两个卷）跑完整 add-volume 路径，并离线核对 47 GiB 几何；`hdiutil` 全部显式 `-mountpoint`，不会在 `/Volumes` 下留卷。运行 `python3 scripts/dagu/tests/test_single_apfs_builder.py` | 人工（`hdiutil`/`newfs_apfs` 需求，不进 `package/**` 自动门禁） |

### 1.5 SysHook 编排、信任与首选项（3 个）

| 文件 | 作用 | 被谁引用 |
|---|---|---|
| `dagu/compose-hooks.py` | OsProfile / SysHook 单趟编排器：读 `package/core/OsProfile/hooks/<profile>/*.toml`，产出 `build/hooks/<profile>-addon.bin`（NGPUADD2 + `hooks.manifest`）、`hooks-trust.json`、`hooks-build.env`（导出 `GPU_ADDON` / `HOOKS_TRUST_MANIFEST` / `OWNER_TRUST_BUNDLE`） | `build-all.sh hooks` / 手工（改了 hooks 目录或 launchd delta 后） |
| `dagu/build-dagu-owner-trust.py` | 生成含 `category=7`（daemon）的自定义 AMFI TrustCache（`--manifest` 输出至 `build/hooks/owner-trust.bundle`） | `build-boot.sh` |
| `dagu/seed-data-dagu-prefs.py` | `--skip-setup` 板级 wrapper，注入 `CAEnableDeepFramebuffer=False` 等首选项 | 无（旧三容器 Data seed `--skip-setup` 备用，2026-12-17 已从 `board.toml` 摘除） |

### 1.6 离线检查器（1 个）

| 文件 | 作用 | 被谁引用 |
|---|---|---|
| `dagu/check-modules.py` | 检查 `board.toml` 引用、`dagu.mk` 的 19/19 `build.mk`、`scripts/**/*.py` 可编译、`CONFIG_XNU_EXTRA_LD_ARCHIVES` 每条 `-force_load` 路径存在、各归档 0 重复强符号、`CONFIG_XNU_NATIVE_UFS_ARCHIVE` 时 `patches/scripts/dagu-ufs-archive-path.patch` 必须在（`:370-375`）、`--check-unixnu-clean` 验 `../UniXNU/` 零改动 | `scripts/check-device.sh` |

### 1.7 用户态 / GPU 编译脚本（`scripts/dagu/userland/`，7 个，手工触发）

| 文件 | 作用 |
|---|---|
| `dagu/userland/dagu-gpu-metal-bridge-variant.py` | 编译 GPU 用户态 Metal→Vulkan 桥接库 `libadreno_metal_bridge.a`；把 `patches/dagu-gpu-metal2vulkan-floor-a6xx.patch`（`:36`）打到 staging 的 translator 树（`:56-59` 先 `--reverse --check` 再 `git apply`），并校验 `build/dagu-bridge` 与「pin + 已记录补丁」一致 |
| `dagu/userland/dagu-gpu-metal-plugin-variant.py` | 编译并签名 GPU 用户态 Metal 插件 `AGXMetal13_3.bundle`；把 `patches/dagu-gpu-metal-frontend-ios17-xr10.patch`（`:55`）打到 staging 的 `NativeBridgeMetalFrontend.mm`（`:158-161`），并核对 identity 里的 `device_patch` / translator 哈希 |
| `dagu/userland/build-dagu-media-audio-hal.py` | 编译并签名 CoreAudio 用户态插件 `DaguAudio.driver`（源码在 `package/drivers/Audio/userland/`） |
| `dagu/userland/dagu-lockdown-pairtrust.py` | 二进制修补 `lockdownd`（USB 配对信任 + `create_cesm_context` 4 B 跳过补丁）并签名 |
| `dagu/userland/dagu-bt-userland.py` | 修补、签名并打包蓝牙用户态 `BlueTool` / `bluetoothd` 覆盖层 |
| `dagu/userland/dagu-wifi-userland.py` | 编译签名 `unixnu-wpa_supplicant`、打包 Wi-Fi 覆盖层与壁纸叠加 |
| `dagu/userland/dagu-diag-userland.py` | 编译签名板载诊断守护进程 `dagu-diagd`（`package/core/Common/hwmonitor/diagd/`） |

> 这 7 个脚本**不进 `dagu.mk`**：用户态产物由 OsProfile / SysHook manifest（`package/core/OsProfile/hooks/<profile>/*.toml`）声明挂载，改完后跑 `build-all.sh hooks` 重新编排，再 `build-boot.sh` 重打 payload/bootimg。

## 2. 构建辅助入口（主仓 `scripts/build/`，6 个现役；`_work/tools/build/*.sh` 仅留转发壳）

| 文件 | 作用 | 备注 |
|---|---|---|
| `build-all.sh` | 一键全量/单步编译：`kernel` / `package` / `firmware` / `payload` / `bootimg` / `verify`，内置 CA 根与 verified-root 归档路径（`board.toml` 动态读取 `name`/`os_profile`），末尾跑 verify。**新增 `hooks` 子步骤**：只跑 `compose-hooks.py`，产出 `build/hooks/{<profile>-addon.bin,hooks-trust.json,hooks-build.env}`；默认全量链**不含**该步（只改内核/固件时不必重编 hooks），改了 `package/core/OsProfile/hooks/` 才显式 `build-all.sh hooks payload bootimg`。`userdata` 子命令**已下线**：只打印 `build-single-apfs-image.py` 的完整命令并非 0 退出，绝不静默退回旧三容器路径 | 首推入口；`plan` 打印「改了什么 → 该跑什么」 |
| `build-boot.sh` | 内核→可刷 `boot.img` 的可复现路径：注入 `--owner-trust-cache`（默认 device `.cache/firmware/ipsw-21H461-trust.bundle`）、Data seed、`[ui] scale=4`，最后跑 verify。**自动加载 `build/hooks/hooks-build.env`**（优先级：显式 `HOOKS_ENV`/`HOOKS_TRUST_MANIFEST`/`GPU_ADDON` > 自动加载 > `NO_HOOKS=1` 裸 payload）；脚本自身**从不**编排 hooks | AMFI/菜单的必需环节 |
| `defconfig-dagu.sh` | 唯一受支持的 `.config` 刷新入口：跑 `unixnu defconfig` 并记录输入 sha256 | 改 defconfig 后必须跑 |
| `config-freshness.py` | 守卫：`.config` 的输入（defconfig/fragments/profile）变了就拒绝编译 | 被 `defconfig-dagu.sh`/`build-all.sh` 使用 |
| `inject-menu-ui.py` | payload 重建后把 `[ui]` 写回 `unixnu.toml`（`unixnu build payload` 不写它） | 被 `build-boot.sh` 调用 |
| `verify-boot-artifacts.py` | 构建门禁：`trust_cache_sha256` 非 null、FAT 有 `kernel.macho.trustcache`、`[ui] scale==4`，否则构建失败 | 不要绕过 |

> **已退役**：`build-userdata.sh`（从 IPSW 产 `userdata-root.img` + sparse）与 `make-sparse.py`（纯 Python Android sparse v2 打包）。
> Wave 2 只有一张单 47 GiB APFS 整盘镜像（OS + Data 同容器），raw/sparse 编码、GPT、Data UUID 自检全在
> `scripts/dagu/build-single-apfs-image.py` 内完成；`build-all.sh userdata` 保留为「指向替代命令的失败出口」。

## 3. 取证 / 分析工具（`_work/tools/forensics/`，人工按需）

| 文件 | 作用 |
|---|---|
| `abi-scripts/verify-abi.py` | 190 槽 ABI 最终验证（`RESULT: PASS — 190/190 slots`）；`UNIXNU_WORKSPACE`/`UNIXNU_UFS_BUILD` 可覆盖路径 |
| `abi-scripts/{trace-slots,wide-slots,compare-original-table,find-callsite7}.py` | 从 kernelcache 调用点反推 vtable 布局（方法：对 kernelcache 调用点反推，历史说明已清理） |
| `bootlog-tools/pull-bootlog.py` | 一键取 BootLog：`fastboot boot TWRP` → `adb dd` → `adb pull` → 解码；`ADB`/`FASTBOOT`/`TWRP_IMG`/`SHENG_DECODER` 环境变量可覆盖 |
| `bootlog-tools/read-sheng-log.py` | msgbuf 解码器（`--decode`） |
| `bootlog-tools/decode-window.py`、`read-state-block.py` | 按时间窗解读 msgbuf / 读状态块 |
| `data-store/dump-data-store.py`、`rebuild-data-image.py` | Data 卷离线取证（dump store → 重建可挂载镜像）；**现役**，用法见 `_work/modules/display/notes.md` §4 |
| `fdt_inventory.py` | 把原厂 FDT 导成 Markdown 硬件清单；`UNIXNU_STOCK_FDT` 指定 FDT（默认 `inputs/stock.fdt`） |

## 4. 双系统（`_work/tools/dual_sys/`，设备操作，写分区前先备份并记录当前 GPT/槽位）

`dual_sys/` 内的脚本：`gpt.py`（GPT 校验/预留）、`partition.py`（inspect/plan/apply/verify）、`write_gpt.sh`（只写表）、`restore_gpt.py`+`restore.sh`（回滚 GPT，不回滚 F2FS）、`f2fs-shrink.c`（F2FS 缩容，需交叉编译）、`twrp.sh`（bundle 内运行）、`test_dual_sys.py`（离线测试）。
> 旧 `tests/test-data-store-dump.sh` 随 `forensics/tests/` 一起删除，目录已不存在；Data store 取证脚本仍在 `_work/tools/forensics/data-store/`（见 §3）。

## 5. 已删除 / 已归档的脚本（不可用，历史在 git）

| 文件 | 现状与理由 |
|---|---|
| `scripts/package.sh` | **2026-12-17 删除**：旧三容器时代的 `unixnu release` 板级壳；现役镜像由 `build-single-apfs-image.py` 直接产出 |
| 根模板 `porting.toml`、`unixnu.local.toml.example`、`local.toml.example` | **2026-12-17 删除**：只剩 `unixnu.local.toml` + `unixnu.lock` 两个真源，模板已无人引用 |
| `scripts/build-owner-systemos-policy.py` | **2026-12-17 归档** → `package/_NO_USE/scripts/`：单容器已无 owner 签名镜像集可校验 |
| `scripts/dagu/dagu-ufs-native.py` | **2026-12-17 归档** → `package/_NO_USE/scripts/`：由 `dagu-ufs-disk.py`（单 47 GiB APFS）取代；回退三容器时把它取回并改 `dagu.mk`/`dagu_defconfig` 两处 |
| `_work/tools/build/build-userdata.sh` | **2026-12-17 随 Wave 2 退役**：三容器 userdata 不再生成，`build-all.sh userdata` 打印替代命令 |
| `_work/tools/build/make-sparse.py` | **2026-12-17 随 Wave 2 退役**：sparse 编码已并入 `build-single-apfs-image.py` |
| `_work/tools/build/dagu_build.py` | 2026-11-30 删除：旧「Windows 通过 SSH 驱动 Mac 构建」的封装；单机后无对象 |
| `_work/tools/build/parse_fdt.py` | 2026-11-30 删除：被 `fdt_inventory.py` 取代（功能子集） |
| `_work/tools/forensics/audit-storage-interface.py` | 2026-11-30 删除：依赖 QEMU `gdb-stop.json` 的旧审计路线已废弃，且断言 194 槽（真机 190）；由 `abi-scripts/verify-abi.py` 取代 |
| `_work/tools/forensics/bootlog-tools/pull-bootlog.ps1` | 2026-11-30 删除：纯 Windows PowerShell 版；单机用 `.py` |
