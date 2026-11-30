# UniXNU-dagu 工作记录（`_work`）

更新：2026-11-30
项目是什么：用开源项目 UniXNU（XNU 内核移植）把 iPadOS 17.7.11（21H461）跑到小米平板 5 Pro 12.4（dagu，SM8250-AC，8+128）裸机上；与 Android 双系统共存——目标形态是 Android 走 `boot_a`、iPadOS 走 `boot_b`（**注意：旧 docs 无槽位切换实测记录，见 `modules/dualsys/status.md`，当前只是目标**），把 Android `userdata` 缩容、切 **48 GiB** 作 iPadOS 的 `unixnu` 系统分区（这部分已实测落地）。
焦点：① **本机全链已跑通**（kernel/package/firmware/payload/bootimg/userdata，`build-all.sh all` 一键复现，verify OK）；② 下一步设备侧只读复核（槽位/分区）与刷机验证；③ `scripts/` 已瘦身到 9 个代码绑定脚本，封装/工具迁入 `_work/tools/`（见 tools/README.md）；④ 产物已归档到工作区 `gen/img`、owner 密钥备份到 `gen/key`；⑤ 首次安装资产（Data seed/trust bundle）在 device `.cache/firmware/`，必须保留。

| 想知道 | 去哪 |
|---|---|
| 某模块现在什么样 | `modules/<模块>/status.md` |
| 做过什么决定（含放弃的路线） | `decisions.md` |
| 手上有哪些仓库 / 工具 / 外部输入 | `assets.md` |
| 跨模块知识（启动链、190 槽 ABI、通用坑） | `knowledge.md` |
| 官方 UniXNU 流程（配置→构建→打包→记录） | `knowledge/unixnu-official-flow.md` |
| 历史原文与证据链（只查证、不更新） | `_work/archive/`（2026-11-30 从 `docs/` 整体迁入；行号引用有效） |

## 当前一句话事实（截至 2026-11-25 最后一次实测；历史环境，本机尚未复现）

- 启动链已通到 XNU userland：UEFI → DarwinBoot → XNU → UFS/GPT/APFS 根卷 → `bsd_init: done`；131 进程、稳定 284 s、零崩溃；屏幕能显示干净苹果 logo。
- 卡在：SpringBoard 不进桌面（显示/UI 会话）——优先；触控（Himax SPI）与背光（KTZ8866）未开始。
- GPU（A650）：硬件正常（Android 下满速），卡在 **GPU SMMU 数据通路**，需安全侧 TZ/PIL 初始化，AP 侧手段已穷尽 → 2026-11-25 冻结。
- 双系统：`userdata` 已缩到 62,997,397,504 B（58.67 GiB），新增 `unixnu`(sda35) 51,539,607,552 B（48 GiB），根镜像已刷入并校验。
- 环境：旧「Mac VM(`mymac`) 编译 + Windows 设备操作」双机流程**作废**；本机工具链基本齐（python3 3.12 / clang 17 / dtc / llvm-nm / cmake / qemu-system-aarch64 / adb / fastboot / hdiutil），但 `out/`、`inputs/`、`uefi-dagu/Build/` 均未重建 → 构建链**未在本机验证**。

## 文件地图（新增/删除 md 必须改这张表；表里没有的算黑户）

| 文件 | 性质 | 谁写 | 更新时机 |
|---|---|---|---|
| `index.md` | living | 父 | 路由 / 地图 / 焦点变化 |
| `decisions.md` | 只追加 | 父 | 每个方向性决定或放弃 |
| `assets.md` | living | 父 | 新增参考仓库 / 工具 / 外部输入 |
| `knowledge.md` | living | 父 | 出现跨 ≥2 模块复用的结论 |
| `knowledge/unixnu-official-flow.md` | living | 父 | 官方流程变更 |
| `knowledge/hardware.md` | living | 父 | 硬件事实增补 |
| `knowledge/ufs-facts.md` | living | 父 | 存储细节增补 |
| `knowledge/build-pipeline.md` | living | 父 | 构建链变化 |
| `knowledge/scripts-catalog.md` | living | 父 | `scripts/` 增删或被引用关系变化 |
| `knowledge/build-chain-2026-11-30.md` | living | 父 | 构建链实测结果变化 |
| `tools/README.md` | living | 父 | `_work/tools/` 结构或入口变化 |
| `knowledge/scripts-removal-plan.md` | living | 父 | `scripts/` 去留决策变化 |
| `archive/` | 只读 | 父 | 历史原文与证据链（不更新） |
| `knowledge/project-mechanics.md` | living | 父 | 构建机制/验证最小集变化 |
| `knowledge/repo-placement.md` | living | 父 | 落点/禁止清单/提交规范变化 |
| `modules/<模块>/status.md` | living | 父 | 每次收工 |
| `modules/<模块>/notes.md` | 只追加 | 父 | 有新结论/新排除 |
| `modules/<模块>/log/<日期>.md` | 只追加 | 父 | 当天有实际动作 |
| `modules/<模块>/park.md` | 快照 | 父 | 该模块长期停手时 |
| `log/<日期>.md` | 只追加 | 父 | 跨模块的单日工作记录（多模块同时改动时用） |

根目录另有 `work-rules.md`（工作方式准则，D-005），不属于 `_work`，由外层仓库跟踪。

模块清单：`env`（主机/工具链/构建环境）、`kernel`（XNU 补丁/启动/userland 前的内核面）、`uefi`（Mu-Silicium、DaguPkg、BootShim、菜单、ACPI/DTB）、`storage`（ShengUfs、GPT、APFS 根卷）、`dualsys`（boot_a/boot_b、48 GiB 分区、Android 保活、双系统脚本）、`display`（GOP/DPU/DSI、面板、背光、UI 会话）、`gpu`（A650/GMU/SMMU）、`userland`（iPadOS 根镜像、init/AMFI、skip-setup、MobileGestalt）。

## 重建说明

- 本 `_work` 于 2026-11-30 从 `docs/` 约 1.3 万行旧输出重建。**`docs/` 已于同日后半段撤销**（D-011）：可用知识提炼进 `knowledge/` 与各模块 `notes.md`，历史原文整体搬进 `_work/archive/`。规则：现行知识只写 `_work`；历史只查证、不更新。
- 旧文档里的 `/Users/mymac/Desktop/work/unixnu-dagu-3`、`D:\...`、Windows/VMware 双机流程属**历史环境**（见 `decisions.md` D-002），不要照抄路径。
- 每轮开工只读本页焦点 + 目标模块 `status.md`；冷文件（`log/`、`notes.md`、`park.md`）先 grep 再读窗口。
