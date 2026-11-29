# 跨模块知识（≥2 个模块会用到才写；单模块结论放该模块 `notes.md`）

每条一行：`- 结论 — 级别（已实测 / 已读取 / 待验证 / 已排除）— 来源`

## 启动链与身份

- 启动链：`PBL → XBL → ABL → BootShim → Mu-Silicium UEFI → UniXNU 菜单 → DarwinBoot → XNU → userland` — 已读取 — `_work/archive/PROJECT-GUIDE.md:13`（原文「启动链条」代码块）
- 板级身份：dagu = 小米平板 5 Pro 12.4，型号 22081281AC，SM8250-AC（kona v2.1，`soc_id 356` rev 2.1），8 GB；`board.toml` 的 `chip_id = 0x164` — 已读取 — `_work/archive/MEASUREMENTS.md` Identity 节 + `board.toml:305`
- OS profile：`ipados-17.7.11-21H461`（iPad 7,1 / arm64）；不要用 27 系 profile 的证据套到本线 — 已读取 — `board.toml:11`、`_work/archive/DISPLAY-STATUS.md` 末节
- 内核参数基线：`-v serial=3 native-ufs-root=1 native-ufs-diagnostics=1 log=1 ...`，改 `board.toml` 后必须重建 payload + bootimg，否则镜像里是旧配置 — 已读取 — `board.toml:178`、`AGENTS.md` §4.5

## 190 槽 ABI（storage / display / gpu 共用）

- 21H461 的 `IOBlockStorageDevice` / `IOMobileFramebufferLegacy` 等类按 **190 槽** vtable 布局绑定；无符号表，只能靠内容锚点 + vtable 重定位定位方法 — 已读取 — `_work/archive/ABI-DISCOVERY.md:79`（「190/190 slots, all key slots match」）
- 只绑部分符号、不绑完整 vtable ⇒ 调用到 null 槽即跳飞（曾以 `NativeUfsBlock::doSynchronize` 槽 172 崩溃现形） — 已读取 — `_work/archive/MILESTONE-2026-11-16-UFS-DUALBOOT.md` §五

## 环境

- 旧环境要求每个新 shell 设 `UNIXNU_PROBE_CAVE_BASE=0xFFFFFFF0073F92D8`（不设内核构建失败）与四段 PATH — 已读取（历史环境） — `_work/archive/PROJECT-GUIDE.md` §二「每次开新 shell 必设」、`AGENTS.md` §3.3
- 本机（2026-11-30）`~/.zshrc` 未包含上述 export；`INPUTS/`、`out/`、`uefi-dagu/Build/` 均不存在 ⇒ 构建链未在本机验证 — 已实测 — 本会话 `grep -n "UNIXNU\|llvm-env" ~/.zshrc`（无输出）+ 目录枚举

## 通用坑

- `[adt.chosen.u32] "display-scale"` 缺失 ⇒ SpringBoard 与 mediaserverd 一起死（`FBSDisplayMode cannot be configured as requested`） — 已实测（历史环境） — `_work/archive/DISPLAY-STATUS.md` §二.1
- `dts/dagu.dts` 里加 `&ufs`/`&ufsphy` 节点会让启动冻在 DarwinBoot 绿条，无内核日志 — 已实测（历史环境） — `_work/archive/PORTING-LOG.md` 末节「Adding the UFS nodes to the board DTS killed the boot」
- defconfig / `config_fragments` 改动不会让旧 `.config` 自动失效，必须重跑 `unixnu defconfig` — 已读取 — `AGENTS.md` §4.1
- 设备 `scripts/` 与官方同相对路径文件会**静默覆盖**官方版，收不到上游修复 — 已读取 — `AGENTS.md` §2.3 / §4.2
- `tree/scripts/` 只叠加不清理，移动/删除脚本后必须 `rm -rf out/dagu` 再重建 — 已读取 — `AGENTS.md` §4.4
- F2FS 在线缩容（`F2FS_IOC_RESIZE_FS`）会「部分成功」但 Android 拒绝挂载；正确顺序是「先写新 GPT，再在 TWRP 里 Format Data」，不是反向缩容 — 已实测（历史环境） — `_work/archive/MILESTONE-2026-11-16-UFS-DUALBOOT.md` §三.1

## 跨模块的「旧阻塞怎么过的」

- AMFI 杀 launchd（`unsuitable CT policy 0`）的解法 = payload 带 `--owner-trust-cache`；`scripts/verify-boot-artifacts.py` 已把它做成构建门禁 — 已读取 — `_work/archive/BUILD-GUIDE-20261121.md:151-152`（kernel / userland 共用）

## 文档之间的冲突（引用前必须先判）

- 「桌面是否需要 GPU」两份文档口径相反：`_work/archive/DISPLAY-STATUS.md:298-303` 说「未决，可能必须 GPU」；`_work/archive/GPU-KERNEL-NOTES.md:45,165,171` 说「iOS 窗口服务在 CPU 上合成，GPU 不是出桌面前置」 — 待验证 — 判定方法：读 e5 的 `gpu-r390-evidence.json` 确认出桌面时 GPU 是否启用
- `_work/archive/PROJECT-GUIDE.md` §六（AMFI 阻塞）停在 2026-11-17，晚于它的 `_work/archive/DISPLAY-STATUS.md:10` 已是 131 进程 284 s ⇒ 以较新的实测文档为准 — 已读取 — 两处对照
- `boot_a/boot_b` 槽位切换：`_work/archive/` 全量检索无 `--set-active`/`current-slot`/从 boot_b 启动的实测记录，只有容量与哈希对比 — 已实测 — `grep -rn` 无命中；详见 `modules/dualsys/status.md`

## 悬空引用（文件已不存在，引用前先核）

- 原 `docs/research/`（旧仓库目录，`PLAN-BASE-DRIVERS.md`、`GPU-KERNEL-NOTES.md` 多处引用）**从未入库/已不存在**；归档里仍留引用 — 已实测 — `ls` → No such；2026-11-30
- 原 `docs/SPRINGBOARD-TRAP-STATUS.md`（SpringBoard 结案文档，`_work/archive/DISPLAY-STATUS.md:116` 引用）**本仓从未有过** — 已实测 — `ls` → No such file
- `plans/PROJECT-STATUS.md`（`_work/archive/DISPLAY-STATUS.md:118` 引用）— 已实测 — 仓库内无 `plans/` 目录
- 原 `docs/STOCK-FDT-ANALYSIS.md`（`uefi-dagu/README-PORT.md:20` 引用）**本仓从未有过** — 已实测 — `ls` → No such file
- `UniXNU-私有设备仓库迁移方案.md`（`AGENTS.md:321` 证据索引引用）— 已实测 — `find` → 无；实际是 `_work/archive/MIGRATION.md`
