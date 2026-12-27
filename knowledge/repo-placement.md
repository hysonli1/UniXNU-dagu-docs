# 仓库落点与改动规范

> 更新：**2026-12-28**（同步 `package/{core,soc,drivers}` 四层布局、`core/OsProfile`、`soc/Qcom` 18 IP、Wave 2 单 47 GiB APFS、`DaguBoardInit` 统一早启与 D-038 `9823260` 退役清理）。
> 回答「要改的东西放哪、什么不能改、怎么提交」。权威来源：本文件 + `../AGENTS.md`（精简入口）。

## 1. 仓库职责

| 路径 | 职责 | 能改吗 |
|---|---|---|
| `UniXNU/`（官方） | 构建系统 `scripts/unixnu/`、组件目录 `components.toml`、OS profile、通用 UEFI 包、平台补丁 | ❌ **零修改**；需要改就提上游 PR，不在工作区落改动 |
| `UniXNU-dagu/`（设备） | `board.toml`、defconfig、DTS、板级补丁、设备脚本（含 `scripts/build/`）、`package/{core,soc,drivers}`、`_work/`（唯一知识入口） | ✅ 主修改区 |
| `uefi-dagu/` | Mu-Silicium 固件：`Platforms/Xiaomi/daguPkg/`、BootShim、固件 DTB、SEC 入口交接 | ✅ 可改 |
| 仓库外 `refs/` | 参考实现（`sm8250-common`、小米内核、其他机型移植） | ❌ 只读 |
| `out/`、`../../gen/` | 构建产物 / 归档镜像与密钥备份 | 不入库、不手改；`out/.../tree/build/verified-root-host/keys/` 含**不可重建** owner 密钥 |

## 2. 落点速查（2026-12-17 真实目录）

| 要改的东西 | 落点 |
|---|---|
| 板级开关 / 组件 / archives / ADT / 存储几何 / 内核参数 | `board.toml`、`configs/dagu_defconfig` |
| 设备树 | `dts/dagu.dts`（**只放内存节点**；加 `&ufs` 会冻死启动） |
| XNU 板级补丁 | `patches/xnu/{core,fixes,debug,build}/*.patch` + 登记进 `patches/xnu/series`（全仓补丁清单见 `patches/README.md`） |
| 显示组件 / Metal 前端补丁 | `patches/display/dagu-display-*.patch`（`scripts/dagu/dagu-gop-display.py` 应用）、`patches/gpu/dagu-gpu-metal*.patch`（`scripts/dagu/userland/dagu-gpu-metal-{plugin,bridge}-variant.py` 应用） |
| 脚本补丁 | `patches/scripts/dagu-ufs-archive-path.patch`（`dagu.mk` → `dagu-cc.py apply-patches` 幂等应用） |
| 构建、编排与门禁脚本 | `scripts/`（`build-arm-driver.py`、`check-device.sh`）+ `scripts/dagu/`（GNU Make 核心 `dagu.mk`/`module.mk`/`dagu-cc.py`/`dagu-make.py`/`macho_gate.py`，19 个模块全部统一走 `module.mk` + `dagu-gop-display.py` ABI/报告辅助器 + `build-single-apfs-image.py` + `compose-hooks.py` + `check-modules.py`）+ `scripts/dagu/userland/`（7 个手工用户态/GPU 脚本） |
| **Core 通用底座**（`libCommon.a`） | `package/core/Common/`（`types.h`、`mmio/`、`debug/`+`DaguCmdRegistry`、`hwmonitor/` v3、`bootlog/`、`fs/`、`init/DaguInitTable`） |
| **Core 板级真源与编排**（`libBoard.a`） | `package/core/Board/`（5 张真源表 `Dagu{Pin,Bus,Smmu,Pas,Power}Map.h` + `DaguBoardInit` L0–L6 含 `dagu_board_init_run_bsd()` + `DaguBoardCmds`） |
| **Core OS 适配与 Hook**（`libSysHook.a`） | `package/core/OsProfile/`（挂载/白名单/动态 TC + `PacCompat.h`、`OsIdentity.h`、`DaguHidStage.h`、`profiles/<os-profile>/OsAbiOffsets.h` + `hooks/<os-profile>/*.toml`，由 `scripts/dagu/compose-hooks.py` 单趟编排） |
| **SoC SM8250 单一主权层**（`libQcom.a`） | `package/soc/Qcom/`（`QcomSocConfig.h` + 18 IP：`adc/`、`apr/`、`clk/`、`dpu/`、`epss/`、`geni/`、`ipc/`、`iris/`、`pcie/`、`pinctrl/`、`rpmh/`、`scm/`、`slpi/`、`smmu/`、`spmi/`、`tsens/`、`ufs/`、`usb/`） |
| **Drivers 存储（UFS / 单 APFS）** | `package/drivers/UfsDisk/`（`build.mk` + `dagu-cc.py prepare-ufs-abi` → `libUfsDisk.a`；架构见 `package/drivers/UfsDisk/ARCHITECTURE.md`；旧三容器 `NativeUfs` 已随 D-038 `9823260` 退役移除，历史见 git） |
| **Drivers GPU（Adreno 650）** | `package/drivers/Adreno650/`（5 块分层目录 + `build.mk` → 单 `libAdreno650.a`；权威在 `package/drivers/Adreno650/ARCHITECTURE.md`，硬件事实/取证在 `_work/modules/gpu/`） |
| **Drivers 其余外设与媒体（严格 1 模块 = 1 `.a`）** | `package/drivers/{Audio(kernel/+userland/),Backlight,Bluetooth,Buttons,Display,KeyStore,Performance(governor/thermal),Power(platform/battery/charging/rtc),Sensors(hub/sink/simulated),Touch,Usb(libUsb.a),Video(codec/core/services),Wifi}/` |
| 板级 UEFI 驱动/日志 | `../uefi-dagu/Platforms/Xiaomi/daguPkg/Driver/DaguLogDxe/`、`package/core/Common/bootlog/BootLog.cpp` |
| 封装 / 取证 / 双系统 / 监控 / Web 诊断 | `_work/tools/{build,forensics,dual_sys,monitor,web-diag}/` |
| 知识 / 状态 / 决策 | `_work/`（独立 git 仓；状态唯一来源） |

## 3. 同名覆盖（技术债，需登记）

- 现行唯一遮蔽：`scripts/build-arm-driver.py`（设备版覆盖官方同名脚本，2026-11-16 分叉，加 iOS `TargetConditionals` 以拿到 190 槽 ABI）。
- 代价：**静默**、收不到上游修复、易脱节。收敛路径：把 `TARGET_OS_OSX` 处理做成官方脚本可接受的参数 → 提上游 PR → 合并后删除覆盖。
- 规则：新增全局脚本遮蔽**必须先问用户**；任何遮蔽都要在提交信息与本节登记。

## 4. 禁止清单

- 改 `UniXNU/` 任何文件（含「顺手小修」）。
- 未经明确许可 `git push` / 建 PR / 触发远端发布。
- 把设备专属文件放进 `UniXNU/`。
- 提交 IPSW、kernelcache、磁盘镜像、trust cache、厂商固件等专有二进制（清单进 `proprietary-files.txt`）。
- 手改 `out/` 或 `tree/` 让构建「过」。
- 修改受 SHA-256 钉死的 ABI 头文件（如 `package/drivers/Bluetooth/userland/qbt_ios17_layout.h`）。

## 5. 提交与文档

- 提交前缀：`feat(<area>)` / `fix(<area>)` / `build(<area>)` / `docs` / `chore`；一个提交一件事；通用修复与板级改动**不许混提**。
- 提交前：`git -C ../UniXNU status` 干净；`git status` 只含本次文件；`git diff --cached --stat` 无意外大件；`bash scripts/check-device.sh` 全绿（纯文档改动注明跳过构建）。
- 文档描述**现状**，与代码同提交或紧随其后；改了落点/路径，同一次提交里更新引用并跑全仓死路径检查。
