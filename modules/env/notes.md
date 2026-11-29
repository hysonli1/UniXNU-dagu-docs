# env 笔记（本机实测，2026-11-30）

每条：`结论 — 级别 — 命令 @ 时间 → 输出`

- 主机 = MacBookPro，Darwin 24.6.0，**x86_64**（不是 Apple Silicon），macOS 15.8.3（24H241），用户 `lihaisong` — 已实测 — `uname -a; sw_vers @ 2026-11-30 02:44` → `RELEASE_X86_64` / `ProductVersion: 15.8.3`
- 工作根 = `/Users/lihaisong/Desktop/work/unixnu/unixnu-dagu`，下含 `UniXNU/`、`UniXNU-dagu/`、`uefi-dagu/` 三仓；**没有** `inputs/`、`refs/`（refs 在 `/Users/lihaisong/Desktop/work/unixnu/refs/`，仓库外）— 已实测 — `ls -d /Users/lihaisong/Desktop/work/unixnu/unixnu-dagu/*/ @ 02:47`
- python3 = 3.12.10（`/Library/Frameworks/Python.framework/Versions/3.12/bin/python3`）— 已实测 — `python3 -V @ 02:50`
- git 2.39.5（Apple Git-154）、clang 17.0.0（Apple）、dtc（MacPorts `/opt/local/bin/dtc`）、llvm-nm 20（MacPorts）、cmake、**qemu-system-aarch64**、**adb**、**fastboot**、hdiutil 全部在 PATH — 已实测 — `command -v <tool>` 逐个 @ 02:50
- `qemu-system-aarch64` 与 `adb`/`fastboot` 存在 ⇒ 旧环境两个硬缺口（QEMU 离线观测、Windows 才有设备操作）在本机都不再是阻塞 — 已实测 — 同上
- `~/.zshrc` **没有** `UNIXNU_PROBE_CAVE_BASE` 与 `llvm-env`/`dtc` 相关 PATH 配置 — 已实测 — `grep -n "UNIXNU\|llvm-env" ~/.zshrc @ 02:50` → 无输出
- `UniXNU-dagu/out/`、`UniXNU-dagu/.cache/`、`UniXNU-dagu/inputs/`、`uefi-dagu/Build/` 都不存在 ⇒ 本机从未构建过 — 已实测 — `ls -d ... @ 02:50`
- 三仓 HEAD：`UniXNU` = `4765758`（2026-11-29）、`UniXNU-dagu` = `ac4c9bc`（2026-11-25）、`uefi-dagu` = `0e90a69`（2026-11-25）— 已实测 — `git -C <repo> log -1 @ 02:49`
- 三仓工作区状态：`UniXNU` 干净、`UniXNU-dagu` 干净、`uefi-dagu` 仅 1 个未跟踪 `.DS_Store` — 已实测 — `git status --short @ 02:49`
- 官方 `UniXNU-dagu`（`wayyoungboy/UniXNU-dagu`）在官方 docs 里是 planned 骨架，**不是本仓库进度**；本项目进度以本仓 `docs/` 与本 `_work` 为准 — 已读取 — `UniXNU/docs/devices/dagu.md:3`
- 原 `docs/research/`（`PLAN-BASE-DRIVERS.md` 多处引用的交叉复核报告目录）**本仓从未有过** ⇒ 那些引用已悬空 — 已实测 — `ls docs/research @ 02:52` → `NO docs/research`

## 待修：代码里硬编码的旧机器路径（2026-11-30 发现，重构轮处理）

- `scripts/fdt_inventory.py:12`、`scripts/parse_fdt.py:2` — 硬编码 `/Users/mymac/.../inputs/stock.fdt`（旧机绝对路径）— 已实测 `grep` — 应改为 `UNIXNU_STOCK_FDT` 环境变量 + 默认 `inputs/stock.fdt`
- `scripts/dagu_build.py:41` — `DEFAULT_REPO = "/Users/mymac/.../UniXNU-dagu"` — 应改为相对当前文件推导
- `scripts/abi-scripts/{trace,wide,verify,compare,find-callsite7}-*.py` — 硬编码 `/Users/mymac/.../UniXNU` 与 `UniXNU/out/...`；现在产物在设备仓 `out/`，需改为 env/相对路径
- `scripts/bootlog-tools/pull-bootlog.py:17-18` — 硬编码 `D:\...\TWRP\boot.img` 与 Windows 侧 decoder 路径；`read-sheng-log.py` 已在本目录可用
- `scripts/bootlog-tools/pull-bootlog.ps1` — 纯 Windows 脚本，单机后已无用途（保留待定）
