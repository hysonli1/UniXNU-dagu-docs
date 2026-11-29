# kernel 状态

更新：2026-11-30（从 docs/ 旧输出重建；最后实测 2026-11-20，**历史环境**）

阶段：内核 bring-up 的主要坎已过（能到 `bsd_init: done` 并起 userland）；内核面当前没有开着的工作，后续观察点已划到 `display` / `userland` 模块。
目标：内核稳定启动到 `/sbin/launchd` 及之后；任何内核面回归（panic / 冻机 / 看不到日志）都能用 BootLog 定位。

在做：无（本模块只保留「内核怎么配、补丁什么顺序、日志怎么取」的事实）。
卡住：内核面无 blocker。**AMFI 阻塞已在后续解法中找到**：payload 必须带 `--owner-trust-cache`（否则 AMFI 判 `unsuitable CT policy 0` 杀 pid 1），`scripts/verify-boot-artifacts.py` 已把这项做成构建失败门禁（`docs/BUILD-GUIDE.md:151`）；详见 `userland/notes.md`。`PROJECT-GUIDE.md` §六 那段仍是 2026-11-17 的中间状态。

下一步：
1) 在 docs/ 里定位 2026-11-17 → 11-20 之间「AMFI/launchd 怎么通」的记录（trust cache？VerifiedRoot？boot-arg？），补进 `userland/notes.md`。
2) 本机重建内核，核对 `kernel.macho` sha256 与旧产物是否可比（旧产物 sha 见 `docs/archive/PORTING-LOG.md` 的 Artifacts 节）。
3) 把 BootLog 取日志流程（`docs/bootlog-tools/pull-bootlog.py`）在本机跑通一次，证明「内核日志可取证」这条链在本机成立。

最近验证：2026-11-20 131 进程 / 284 s / 零崩溃（`docs/DISPLAY-STATUS.md:10`，历史环境）；2026-11-17 `bsd_init: done`（`docs/archive/PROJECT-GUIDE.md:465`）。
已排除（试过并被推翻）：194 槽解释（真因是 macOS SDK 多插 4 个 OSX-only 方法，真机 190 槽）；QEMU `gdb-stop.json` + `audit-storage-interface.py` 路线；「补齐 194 槽符号绑定」；8 MiB 日志缓冲（内核起不来）；UFS DTS 加 `interrupts`（冻死）。详见 `notes.md`。
