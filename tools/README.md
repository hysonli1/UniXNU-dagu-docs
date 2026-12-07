# `_work/tools` —— 客制化构建封装与工具

> 设备仓 `scripts/` 只保留 15 个被 `board.toml`/`configs`/bootstrap 直接引用、必须随代码提交的构建脚本。
> 人用的封装、取证、设备操作工具放这里（`_work` 独立仓），入口统一是 `tools/build/build-all.sh`。

## 1. 工具清单与用法

### 1.1 `build/` —— 构建封装（最常用）

| 脚本 | 用途 | 用法示例 |
|---|---|---|
| `build-all.sh` | **总入口**：按改动选择目标/预设，末尾自动 verify | `build-all.sh plan`；`build-all.sh boot`；`build-all.sh kernel-boot`；`build-all.sh image`；`build-all.sh userdata`；也可 `build-all.sh kernel payload verify` |
| `build-boot.sh` | kernel→可刷 boot.img：注入 owner trust cache、Data seed、`[ui] scale=4`，跑 verify；不编内核 | `build-boot.sh`（全套）/ `--skip-payload`（只重打 boot）；`EXTRA_KERNEL_ARGS="data-reset=1" build-boot.sh` 做一次性首装镜像 |
| `build-userdata.sh` | 从 IPSW 产 `userdata-root.img` + `.sparse.img` | `IPSW=<ipsw> build-userdata.sh [--dry-run]` |
| `defconfig-dagu.sh` | 唯一受支持的 `.config` 刷新入口（改 defconfig/fragments 后必须跑） | `defconfig-dagu.sh` |
| `config-freshness.py` | 守卫：`.config` 输入变了就拒绝编译（由 defconfig/build-all 调用） | 一般不用手动跑 |
| `inject-menu-ui.py` | 往 payload 的 `unixnu.toml` 写 `[ui]`（裸 `unixnu build payload` 不写） | 由 `build-boot.sh` 调用 |
| `make-sparse.py` | raw→Android sparse v2（fastboot 只能流式刷 sparse） | 由 `build-userdata.sh` 调用 |
| `verify-boot-artifacts.py` | 打包门禁：trust cache、`[ui]=4`、kernel/payload/boot 哈希 | 由 build-all/build-boot 末尾调用 |

### 1.2 `forensics/` —— 取证/分析（按需）

| 脚本 | 用途 | 用法 |
|---|---|---|
| `abi-scripts/verify-abi.py` | 190 槽 `IOBlockStorageDevice` ABI 校验 | `verify-abi.py`（`UNIXNU_WORKSPACE`/`UNIXNU_UFS_BUILD` 可覆盖） |
| `abi-scripts/{trace-slots,wide-slots,compare-original-table,find-callsite7}.py` | 从 kernelcache 调用点反推 vtable 布局 | 人工分析，方法见 `knowledge/project-mechanics.md` |
| `bootlog-tools/pull-bootlog.py` | 一键取 BootLog（TWRP boot → adb dd → pull → 解码） | `ADB=adb FASTBOOT=fastboot TWRP_IMG=… pull-bootlog.py` |
| `bootlog-tools/read-sheng-log.py` | msgbuf 解码器 | `read-sheng-log.py --decode bootlog.bin --out bootlog/` |
| `bootlog-tools/decode-window.py`、`read-state-block.py` | 按时间窗解读 msgbuf / 读状态块 | 人工排查用，见脚本头注释 |
| `data-store/dump-data-store.py`、`rebuild-data-image.py` | Data 卷离线取证：dump store → 重建可挂载镜像 | 见 `modules/display/notes.md` §4 |
| `fdt_inventory.py` | 原厂 FDT → Markdown 硬件清单（`knowledge/hardware.md` 由此而来） | `UNIXNU_STOCK_FDT=inputs/stock.fdt fdt_inventory.py > hardware.md` |

### 1.3 `dual_sys/` —— 双系统分区（**写操作，先备份**）

`gpt.py`（校验/预留）、`partition.py`（inspect/plan/apply/verify）、`write_gpt.sh`（只写表）、`restore_gpt.py`+`restore.sh`（回滚 GPT，不回滚文件系统）、`f2fs-shrink.c`（需交叉编译）、`twrp.sh`、`test_dual_sys.py`（离线测试）。
设备写操作前必须：记录当前 GPT/槽位、备份到本机、确认回滚路径。

### 1.4 `monitor/` —— 实时性能监控（零依赖 Python 3）

| 脚本 | 用途 | 用法示例 |
|---|---|---|
| `monitor/dagu-monitor.py` | 经 USB CDC `stats.on` 实时监控 CPU 3 簇频率、Adreno 650 负载/OPP、Display FPS/copy 耗时、XNU 内存页与背光；支持终端 TUI、本地 Web+Canvas SSE 曲线与 CSV 落盘 | `python3 _work/tools/monitor/dagu-monitor.py`；`--web 8765`；`--csv out.csv`；`--mock`（离线演示/冒烟测试） |

## 2. 改动 → 编译/打包组合（核心）

入口：`_work/tools/build/build-all.sh <target...>`，多目标按依赖顺序执行。

| 改动位置 | 该跑什么 | 说明 |
|---|---|---|
| 内核 / 驱动(`package/`) / 补丁(`patches/xnu`) / `configs/` / `scripts/` 构建脚本 | `kernel-boot` | kernel → payload → bootimg；kernel 变了 payload 必须重打 |
| 只改 `board.toml` 的 ADT / `kernel_args` / `[payload]` | `boot` | payload 重打（ADT/参数在 payload 里）→ bootimg |
| Data seed / trust bundle / `[ui]` / skip-setup | `boot` | 同上 |
| `uefi-dagu/` 固件代码或 FD | `uefi-boot` | package → firmware → bootimg（boot.img 里嵌 FD） |
| userdata 窗口 / OS profile / IPSW | `userdata` | 需要 `IPSW=…`；产 raw+sparse |
| 只想校验已有产物 | `verify` | 不编译 |
| 全新树 / 不确定 | `all`（或 `full`=all+userdata） | 干净树首次还要两遍 kernel，见 `knowledge/build-chain-2026-11-30.md` §3 |

单独目标的语义：`kernel`、`package`、`firmware`、`payload`、`bootimg`、`userdata`、`verify`——可以自由组合，例如 `build-all.sh kernel payload verify`。

## 3. 环境

```bash
export CLANG_BIN=/opt/local/libexec/llvm-20/bin     # 固件：clang/lld 同版本
export IPSW=/Users/lihaisong/Desktop/data/ipsw/iPad_Pro_HFR_17.7.11_21H461_Restore.ipsw  # userdata 用
# 网络不稳时只在本进程给 git 挂镜像（不改全局）：
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.https://ghproxy.net/https://github.com/.insteadOf" GIT_CONFIG_VALUE_0="https://github.com/"
```

首次安装资产（Data seed、trust bundle）与一次性 bootstrap 见 `knowledge/build-chain-2026-11-30.md`。

## 4. 清理说明

- 2026-11-30：`forensics/tests/`（旧 Data 卷冒烟测试）删除；`dump-data-store.py`/`rebuild-data-image.py` **保留**，已移到 `forensics/data-store/`，仍是 `modules/display/notes.md` §4 的现役 Data 卷取证路线。
- 2026-12-06：删除 `forensics/bootlog-tools/hosted/`（默认路径已坏且跟踪了 `last-run.log`）与 `gpu-user/`（陈旧 ABI 二进制/dSYM），需要时查 `_work` 仓 git 历史。
- 路径：`build/*.sh` 的 `SCRIPT_DIR` = `_work/tools/build`，设备仓由 `$SCRIPT_DIR/../../..` 推得；同级脚本用 `$SCRIPT_DIR` 互相调用。
