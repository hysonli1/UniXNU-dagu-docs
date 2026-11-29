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

## 旧机器硬编码路径（2026-11-30 已处理大部分）

- ✅ `fdt_inventory.py` 改 `UNIXNU_STOCK_FDT`；`parse_fdt.py` 直接删除（被前者取代） — 2026-11-30
- ✅ `dagu_build.py` 删除（旧 Windows-over-SSH 构建封装，单机无对象） — 2026-11-30
- ✅ `scripts/abi-scripts/*` 改为 `UNIXNU_WORKSPACE`/`UNIXNU_UFS_BUILD` 环境变量 + 相对当前文件推导（默认 workspace/UniXNU、设备仓 out） — 2026-11-30
- ✅ `pull-bootlog.py` 改为 `ADB`/`FASTBOOT`/`TWRP_IMG`/`SHENG_DECODER` 环境变量，decoder 默认同目录 — 2026-11-30
- ✅ `pull-bootlog.ps1` 删除 — 2026-11-30
