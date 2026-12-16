# 仓库落点与改动规范（从旧 AGENTS.md 抽离并更新到 2026-11-30 现状）

> 回答「要改的东西放哪、什么不能改、怎么提交」。旧 `AGENTS.md` 的双主机/子模块口径已过时，这里以**当前 checkout** 为准。
> 权威来源：本文件 + `../AGENTS.md`（精简版，只管铁律与入口）。

## 1. 仓库职责

| 路径 | 职责 | 能改吗 |
|---|---|---|
| `UniXNU/`（官方） | 构建系统 `scripts/unixnu/`、组件目录 `components.toml`、OS profile、通用 UEFI 包、平台补丁 | ❌ **零修改**；需要改就提上游 PR，不在工作区落改动 |
| `UniXNU-dagu/`（设备） | `board.toml`、defconfig、DTS、板级补丁、设备脚本、`package/`（Power / NativeUfs-dagu / A650 / 显示 glue）、`_work/`（唯一知识入口） | ✅ 主修改区 |
| `uefi-dagu/` | Mu-Silicium 固件：`Platforms/Xiaomi/daguPkg/`、BootShim、固件 DTB、SEC 入口交接 | ✅ 可改 |
| 仓库外 `inputs/` | IPSW、原厂 FDT、交叉工具链 | ⚠️ 只读；**本机目前不存在** |
| 仓库外 `refs/` | 参考实现（sm8250-common、小米内核、其他机型移植） | ❌ 只读 |
| `out/`、`dagu-measured/` | 构建产物 / 历史镜像 | 不入库、不手改；`out/.../tree/build/` 有**不可重建**的 owner 密钥 |

## 2. 落点速查（当前真实目录）

| 要改的东西 | 落点 |
|---|---|
| 板级开关 / 组件 / archives / ADT / 存储几何 / 内核参数 | `board.toml`、`configs/dagu_defconfig` |
| 设备树 | `dts/dagu.dts`（**只放内存节点**；加 `&ufs` 会冻死启动，详见 `knowledge/build-chain-2026-11-30.md` 的教训汇总） |
| XNU 板级补丁 | `patches/xnu/*.patch` + 登记进 `patches/xnu/series` |
| 显示组件补丁 | `patches/dagu-display-*.patch`（由 `scripts/dagu/dagu-gop-display.py` 的 `BOARD_PATCHES` 应用，不走 series） |
| 板级内核/驱动构建与门禁脚本 | `scripts/`（含 `check-device.sh` 离线全仓门禁与根 3 个入口）+ `scripts/dagu/`（GNU Make 核心 `dagu.mk`/`module.mk`/`dagu-cc.py`/`dagu-make.py` + 4 个特异内核脚本 + 用户态/打包脚本 + `check-modules.py`）+ `patches/scripts/dagu-ufs-archive-path.patch`；`dual_sys/` 已迁 `_work/tools/dual_sys/` |
| **UFS 驱动（vendored）** | `package/NativeUfs/`（来源 `UniXNU/ShengUfs @ dc3a1d6`，`build.mk` + `dagu-ufs-native.py` → `libNativeUfs.a`） |
| GPU（A650）驱动/诊断 | `package/Adreno650/`（5 块分层目录 + `build.mk` → 单 `libDaguAdreno650.a`；架构见 `package/Adreno650/ARCHITECTURE.md`）；进度见 `package/Adreno650/PLAN.md`，硬件事实/取证在 `_work/modules/gpu/` |
| **Layer 0 通用底座**（`libDaguCommon.a`） | `package/Common/`（`types.h`、`mmio/`、`DebugUtil/`+`DaguCmdRegistry`、`hwmonitor/` v3、`bootlog/`、`fs/`、`init/DaguInitTable`、`gate/macho_gate.py`） |
| **Layer 1 SM8250 SoC 底座**（`libDaguQcom.a`） | `package/_Qcom/`（`rpmh/`、`spmi/`、`clk/`、`pinctrl/`、`geni/`、`scm/`、`ipc/`、`smmu/`，单一硬件主权） |
| **Layer 1.5 系统 Hook**（`libDaguSysHook.a`） | `package/_SysHook/`（内核声明式挂载/白名单驱动 + `hooks/<os-profile>/` TOML 清单，由 `scripts/dagu/compose-hooks.py` 单趟编排） |
| **Layer 2 板级真源与编排**（`libDaguBoard.a`） | `package/Board/`（`dagu/` 5 张真源表 `Dagu{Pin,Bus,Smmu,Pas,Power}Map.h` + `DaguBoardInit.{h,cpp}` + `DaguBoardCmds.{h,cpp}`） |
| **Layer 3 外设与媒体驱动（1 目录 = 1 `.a`）** | `package/Display/`、`Backlight/`、`Touch/`、`Buttons/`、`KeyStore/`、`Performance/`（`epss/`）、`Power/`（`platform/battery/charging/rtc`）、`Sensors/`（`qcom/dagu/simulated/hub`）、`Audio/`（含用户态 `hal/`）、`Video/`（`core/hfi/codec/services`）、`Bluetooth/`、`Wifi/`、`UsbDagu/`（各目录配 `build.mk`） |
| 显示 glue（纯显示呈现） | `package/Display/DaguDisplayGlue.cpp`、`scripts/dagu/dagu-gop-display.py`（12 路非显示启动钩子已迁 `DaguBoardInit`；`Backlight`/`Touch`/`KeyStore` 已拆出独立归档） |
| 板级 UEFI 驱动/日志 | `../uefi-dagu/Platforms/Xiaomi/daguPkg/Driver/DaguLogDxe/`（`DaguLogDxe` 与 `Include/DaguLogBuffer.h`，2026-12-06 从 `package/DaguPkg/` 迁入）、`package/Common/bootlog/BootLog.cpp`（`DaguDebugLib` 已于 2026-12-05 删除） |
| 双系统分区工具 | `_work/tools/dual_sys/` |
| 固件平台代码 | `uefi-dagu/Platforms/Xiaomi/daguPkg/` |
| 知识/状态 | `_work/knowledge/`（现行）、`_work/modules/env/`（环境状态）、`_work/modules/gpu/`（GPU 硬件事实与取证）、`_work/tools/`（工具） |
| 工作记录/状态 | `_work/`（独立 git；状态唯一来源） |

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
- 在 `inputs/` 内增删改。

## 5. 提交与文档

- 提交前缀：`feat(<area>)` / `fix(<area>)` / `build(<area>)` / `docs` / `chore`；一个提交一件事；通用修复与板级改动**不许混提**。
- 提交前：`git -C ../UniXNU status` 干净；`git status` 只含本次文件；`git diff --cached --stat` 无意外大件。
- 文档描述**现状**，与代码同提交或紧随其后；改了落点/路径，同一次提交里更新引用（历史教训：脚本搬家后多处文档路径悬空）。
- 重构/清理后跑一次引用检查（见 `../work-rules.md` §9 收工门），确保没有指向已删除/已归档文件的链接。
