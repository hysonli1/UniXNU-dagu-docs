# `_work/tools` —— 客制化构建封装与工具

> 设备仓 `scripts/` 与 `scripts/dagu/`（GNU Make `dagu.mk` + 19 个 `package/{core,soc,drivers}/*/build.mk`，详见 `knowledge/scripts-catalog.md`）存放随代码提交的构建/打包/门禁脚本。
> 人用的封装、取证、设备操作工具放这里（`_work` 独立仓），入口统一是 `tools/build/build-all.sh`。

## 1. 工具清单与用法

### 1.1 `build/` —— 构建封装（最常用）

| 脚本 | 用途 | 用法示例 |
|---|---|---|
| `build-all.sh` | **总入口**：按改动选择目标/预设，末尾自动 verify；含 `hooks` 步骤（SysHook 编排）与 `--dry-run` | `build-all.sh plan`；`build-all.sh boot`；`build-all.sh hooks-boot`；`build-all.sh kernel-boot`；`build-all.sh image`；首次树 `build-all.sh hooks all`；`build-all.sh --dry-run` 只打印每步命令 |
| `build-boot.sh` | kernel→可刷 boot.img：**自动加载** `build/hooks/hooks-build.env`（`NO_HOOKS=1` 关）并据此生成 `build/hooks/owner-trust.bundle`、注入 `--gpu-addon`、Data seed、`[ui] scale=4`，跑 verify；不编内核 | `bash _work/tools/build/build-boot.sh`（默认就用上次 compose 的 hooks）；`NO_HOOKS=1 bash …` 出裸 payload；`EXTRA_KERNEL_ARGS="data-reset=1"` 一次性首装镜像；`--help` 看全部开关 |
| `defconfig-dagu.sh` | 唯一受支持的 `.config` 刷新入口（改 defconfig/fragments 后必须跑） | `defconfig-dagu.sh` |
| `config-freshness.py` | 守卫：`.config` 输入变了就拒绝编译（由 defconfig/build-all 调用） | 一般不用手动跑 |
| `inject-menu-ui.py` | 往 payload 的 `unixnu.toml` 写 `[ui]`（裸 `unixnu build payload` 不写） | 由 `build-boot.sh` 调用 |
| `verify-boot-artifacts.py` | 打包门禁：trust cache、`[ui]=4`、kernel/payload/boot 哈希 | 由 build-all/build-boot 末尾调用 |

> SysHook 编排器本身在设备仓 `scripts/dagu/compose-hooks.py`（`build-all.sh hooks` 只是薄封装）：把 `package/core/SysHook/hooks/<os-profile>/*.toml` 一次编成 `build/hooks/{<profile>-addon.bin, hooks-trust.json, hooks-build.env}`，`build-boot.sh` 自动消费最后那个文件。
> 2026-12-17 起 `build-userdata.sh` / `make-sparse.py` 已下沉到设备仓 `scripts/dagu/build-single-apfs-image.py`（Wave 2 单 47 GiB APFS 整盘镜像自带 raw + sparse 编码与自检），本目录不再保留；`build-all.sh userdata` 会打印完整替代命令并非 0 退出。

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
| `dagu-trace.py` | `DebugTrace v2` 事件流取回 → Perfetto（`ui.perfetto.dev`）/ FlameGraph / **逐帧 SQLite**；`--replay` 离线重跑、`--sql-summary` 直出 Top 帧与热点 | `python3 _work/tools/forensics/dagu-trace.py --duration 20 --sql-summary`（详见 §1.5） |
| `dagu-cdc.py` | USB 控制台统一诊断 + **PC 自动符号化**：`status/stats/watch/fps/replay`、`loglevel`（按子模块名算掩码）、`thr --sym`、`sym` | `python3 _work/tools/forensics/dagu-cdc.py loglevel gpu i client,bo --dry-run`（详见 §1.5） |

### 1.3 `dual_sys/` —— 双系统分区（**写操作，先备份**）

`gpt.py`（校验/预留）、`partition.py`（inspect/plan/apply/verify）、`write_gpt.sh`（只写表）、`restore_gpt.py`+`restore.sh`（回滚 GPT，不回滚文件系统）、`f2fs-shrink.c`（需交叉编译）、`twrp.sh`、`test_dual_sys.py`（离线测试）。
设备写操作前必须：记录当前 GPT/槽位、备份到本机、确认回滚路径。

### 1.4 `monitor/` —— 实时性能监控（零依赖 Python 3）

| 脚本 | 用途 | 用法示例 |
|---|---|---|
| `monitor/dagu-monitor.py` | 经 USB CDC `stats.on` 实时监控 CPU 3 簇频率、Adreno 650 负载/OPP、Display FPS/copy 耗时、XNU 内存页与背光；支持终端 TUI、本地 Web+Canvas SSE 曲线与 CSV 落盘 | `python3 _work/tools/monitor/dagu-monitor.py`；`--web 8765`；`--csv out.csv`；`--mock`（离线演示/冒烟测试） |

### 1.5 `forensics/dagu-trace.py` —— Trace 取回与分析（零依赖）

一次运行 = 采集 + 4 份产物，全部落在 `--out`（默认 `gen/trace/<tag>-HHMMSS/`）：

| 产物 | 用途 |
|---|---|
| `trace.json` | Perfetto/Chrome Trace：Complete 横向时间条（`ph:"X"`，居中嵌套）/Instant/ISR 合成轨/`arg0=fence_seq` 的 Flow 箭头/与 `STATS up_ms` 同轴（零校准）的 Counter 轨 |
| `trace.folded` + `trace.svg` | 按 `(pid,tid)` 重建嵌套栈的自身耗时；内置 SVG 火焰图，**不需要** FlameGraph 工具链 |
| `trace.db` | SQLite 三表 `events` / `counters` / `frames`：按相邻 `DISPLAY.paint.Retire`/`DISPLAY.swap.Swap` 切片，逐帧 `frame_ms`、`submit_cnt/submit_us`、`bo_map_us`、`cache_us`、`smmu_tlbi_us`、`vm_drain_us`、`wptr_us`、`wait_fence_us`、`irq_cnt` |
| `raw/page-*.txt` + `meta.json` | 原始帧，可与 `--replay` 一起喂回，离线复现同一个分析结果 |

```bash
python3 _work/tools/forensics/dagu-trace.py --duration 20          # 默认 200ms STATS 采样
python3 _work/tools/forensics/dagu-trace.py --dump-only --sql-summary  # 读设备上已冻结的 ring，不清空
python3 _work/tools/forensics/dagu-trace.py --replay gen/trace/dagu-143012/raw --out /tmp/again
python3 _work/tools/forensics/dagu-trace.py --self-test            # 3 页合成数据全链路自检
```

协议（v115b 实测）：

```
log.off → [stats.on 200] → trace.clear → trace.on → 等待 --duration → stats.off
        → trace.off → trace.status → 循环 trace.dump <first> 160 → trace.clear → log.on
```

- **`first` 是 1-based**（内核拒绝 `first=0`）：起点 `max(1, total - count + 1)`，下一页 `first + n`，`n` 变小即收尾，`n == 0` / `first > total` 停。
- **`stats.off` 必须在 `trace.status` / `trace.dump` 之前**：仍在流的 `STATS` / `GPU-PERF` 行会插进页里。交错行本身也容错——CRC 只算 `E` 行。
- 每页 = `[trace] page v=2 cap=4096 freq=19200000 first=1 n=5 total=2788 lost=0 dropped=0` 头 + `E` 行 + `[trace] end n=5 crc=0xec13` 尾；**CRC 在尾行**（CRC16-CCITT，poly `0x1021`/init `0xFFFF`，覆盖该页全部 `E` 行，每行含 `\n` 不含 `\r`），坏页最多重试 3 次。
- **`freq` 从 `trace.status` / 页头动态读取**（dagu = 19200000），驱动 tick→µs；`--ticks-hz` 只作兜底。
- **事件 phase**：`X` = 有耗时的 span（`ticks` 是**起点**，`durUs` 是长度）、`i` = 瞬时标记；旧 `B`/`E`（`ticks` 是终点）仍兼容。
- **`--dump-only`**：`log.off → stats.off → trace.off → trace.status → 分页 dump → log.on`，**不发 `trace.clear` / `trace.on`**，用于读设备上已冻结的 ring；产物与常规采集一致（含 `--sql-summary`）。出错时同样保证 `log.on` 恢复。

事件名解析优先读 `package/core/Common/debug/TraceEvents.def`（枚举符号经 `DebugTags.def` 翻译），
文件缺失时用内置同源映射表兜底；`--self-test` 会比对两者是否一致，防止漂移。

### 1.6 `forensics/dagu-cdc.py` —— 诊断 + PC 符号化（零依赖）

```bash
python3 _work/tools/forensics/dagu-cdc.py status                    # 一次性板级状态
python3 _work/tools/forensics/dagu-cdc.py stats                     # 一次性 STATS（monitor ABI 行）
python3 _work/tools/forensics/dagu-cdc.py watch --interval 1.0 --out run.log
python3 _work/tools/forensics/dagu-cdc.py fps --interval 0.5 --count 3   # 实时 FPS/提交率（Ctrl-C 停）
python3 _work/tools/forensics/dagu-cdc.py fps --interval 1 --csv /tmp/fps.csv
python3 _work/tools/forensics/dagu-cdc.py replay --out boot.log      # 控制台日志环形区
python3 _work/tools/forensics/dagu-cdc.py loglevel gpu i client,bo --dry-run
python3 _work/tools/forensics/dagu-cdc.py thr 72 --sym               # usb.thr + pc/lr 还原
python3 _work/tools/forensics/dagu-cdc.py sym 0xfffffff00700e514 0x100004a20
```

- `fps [--interval 1.0] [--count 0] [--csv PATH]`：发 `stats.on <ms>` 收 `STATS v=1` 流，每收到**连续两行**就算一条样本，打印一行
  `up/fps/sub/s/gpu/disp/gpu_busy/mem_free`；`--count 0` 一直跑，Ctrl-C 优雅停，**退出时一定发 `stats.off`**，并打印
  `samples=N avg_fps=... min_fps=... max_fps=... avg_sub=.../s (skipped=N)`。`--csv` 写入（覆盖）标准表头 + 每样本一行（`ts,up_s,dup_s,fps,sub_per_s,gpu_mhz,disp_hz,gpu_busy_pct,gpu_busy_mhz,mem_free_mib`）。
  **换算口径（单位已核实，勿再猜）**：`fps = Δdisp_ret/Δup_s`（真实送显帧率，不是 `disp_cp`/`disp_tx`——零拷贝路径上恒 0）；
  `sub/s = Δgpu_fence/Δup_s`（`gpu_fence` 报的是 **retired**，UINT32）；`gpu_busy` 是 GMU `XOCLK_0` 的**累计 19.2 MHz XO tick 计数**
  （`DAGU_MONITOR_GPU_XO_HZ`，1 tick = 52.083 ns，**不是百分比/ns/GPU 周期**），故 `gpu_busy% = Δticks/(Δup_s×19.2e6)×100`；
  `mem_free` 是**空闲页数**（×`mem_pg` 才是字节）。`Δup_ms<=0` 或计数器回退（重启 / 32-bit fence 回绕）只打 `[skip]` 不计样本，不崩。
- 实跑口径示例（`gen/trace/fps-check/meta.json` 的 15 行真机 `STATS` 回放）：`samples=14 avg_fps=73.71 min_fps=53.92 max_fps=114.43 avg_sub=80.41/s (skipped=0)`；
  单条 200 ms 样本天然抖动（11~23 帧/窗），要看稳态取 `avg_fps` 或加长 `--interval`。
- `loglevel <mod> <v|d|i|w|e> <sub1,sub2|all|0>`：掩码由 `DebugTags.def` 按**子模块名**算（写错名字直接报错并列出可用项），不再手算 hex；`--dry-run` 只打印命令。
- **内核地址**（`>= 0xfffffff000000000`）：自动找 `build/*/kernel.macho` / `out/ipsw/*/kernelcache*`（或 `--kernel`），`xcrun llvm-nm -n --defined-only` 一次导出后缓存到 `/tmp/dagu-ksym-<mtime>.json`，Python `bisect` 出 `symbol+0xoff`；`--kslide` 折算 KASLR。
- **用户态地址**：找本地 `dyld_shared_cache*`（或 `--dsc`）后调 `/usr/local/bin/ipsw dyld a2s` 给 `dylib!symbol+off`；找不到就明确降级为 `(no dyld_shared_cache; pass --dsc)`，**不猜**。
- 绝不手写 Mach-O/dyld 解析：解析器在 `llvm-nm` / `ipsw`，本工具只做调用、缓存与二分。

## 2. 改动 → 编译/打包组合（核心）

入口：`_work/tools/build/build-all.sh <target...>`，多目标按依赖顺序执行。

| 改动位置 | 该跑什么 | 说明 |
|---|---|---|
| 内核 / 驱动(`package/`) / 补丁(`patches/xnu`) / `configs/` / `scripts/` 构建脚本 | `kernel-boot` | kernel → payload → bootimg；kernel 变了 payload 必须重打 |
| 只改 `board.toml` 的 ADT / `kernel_args` / `[payload]` | `boot` | payload 重打（ADT/参数在 payload 里）→ bootimg |
| Data seed / trust bundle / `[ui]` / skip-setup | `boot` | 同上 |
| `uefi-dagu/` 固件代码或 FD | `uefi-boot` | package → firmware → bootimg（boot.img 里嵌 FD） |
| `package/core/SysHook/hooks/`、launchd delta | `hooks-boot` | compose-hooks.py 重编 addon + 信任清单 → payload → bootimg；默认链不跑 hooks，`build-boot.sh` 自动用上一次的 `hooks-build.env` |
| 单 47 GiB APFS 整盘镜像（`OS.dmg` / `SystemOS.dmg`） | 不在本脚本 | `sudo python3 scripts/dagu/build-single-apfs-image.py --skip-setup` → `gen/img/unixnu-single-apfs-47g-*.{raw,sparse.img,json}`；刷 `fastboot flash unixnu …sparse.img` |
| 只想校验已有产物 | `verify` | 不编译 |
| 全新树 / 不确定 | `hooks all` | 干净树首次需两遍 kernel（Pass1 给 `dagu-gop-display.py` 提供 candidate），见 `knowledge/project-mechanics.md` |

单独目标的语义：`kernel`、`package`、`firmware`、`hooks`、`payload`、`bootimg`、`verify`——可以自由组合，例如 `build-all.sh hooks payload verify`。`userdata` 已下线（调用即打印单 47 GiB APFS 镜像的完整命令并以非 0 退出）；`full` 因此等同 `all`。

## 3. 环境

```bash
export CLANG_BIN=/opt/local/libexec/llvm-20/bin     # 固件：clang/lld 同版本
# userdata 已下线：单 47 GiB APFS 整盘镜像用 `sudo python3 scripts/dagu/build-single-apfs-image.py --skip-setup`（不再需要 IPSW）
# payload 的 hooks 来源由 build/hooks/hooks-build.env 自动决定，一般不用手动 export HOOKS_ENV；`NO_HOOKS=1` 可关
# 网络不稳时只在本进程给 git 挂镜像（不改全局）：
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.https://ghproxy.net/https://github.com/.insteadOf" GIT_CONFIG_VALUE_0="https://github.com/"
```

首次建树要点、owner 密钥保护（`out/.../tree/build/verified-root-host/keys/`）与 `.DS_Store` 防坑见 `knowledge/project-mechanics.md` 与 `assets.md`。

## 4. 清理说明

- 2026-11-30：`forensics/tests/`（旧 Data 卷冒烟测试）删除；`dump-data-store.py`/`rebuild-data-image.py` **保留**，已移到 `forensics/data-store/`，仍是 `modules/display/notes.md` §4 的现役 Data 卷取证路线。
- 2026-12-06：删除 `forensics/bootlog-tools/hosted/`（默认路径已坏且跟踪了 `last-run.log`）与 `gpu-user/`（陈旧 ABI 二进制/dSYM），需要时查 `_work` 仓 git 历史。
- 2026-12-17：`build/` 对齐 Wave 2 单 47 GiB APFS 容器 —— `git rm build/build-userdata.sh build/make-sparse.py`（历史在 `_work` git 里），`build-all.sh` 新增 `hooks` 步骤与 `--dry-run`，`build-boot.sh` 自动加载 `build/hooks/hooks-build.env`（`NO_HOOKS=1` 关）。
- 路径：`build/*.sh` 的 `SCRIPT_DIR` = `_work/tools/build`，设备仓由 `$SCRIPT_DIR/../../..` 推得；同级脚本用 `$SCRIPT_DIR` 互相调用。
