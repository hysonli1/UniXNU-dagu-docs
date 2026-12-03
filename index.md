# UniXNU-dagu 工作记录（`_work`）

更新：2026-12-04
项目：用 UniXNU（XNU 内核移植）把 iPadOS 17.7.11（21H461）跑到小米平板 5 Pro 12.4（dagu，SM8250-AC，8+128）；与 Android 双系统（`boot_a`/`boot_b`，`unixnu` 分区 48 GiB）。

**焦点（2026-12-04）：Adreno 650 GPU / Metal 接入 —— M3「设备建出后不崩」。**
- 内核侧全链路已通（GMU 冷启动 → CP 自检 `0x5AFE1234` → fence → IOKit 发布 → ABI v2 → 隧道/mailbox → 插件连上）。
- 插件已能**建出 Metal 设备**（打点 `0x6814 + 0x6802`），但 **backboardd 在 1.4~2.0 s 内崩溃**
  （`Process[N] crashed: … Too many corpses`），因此 **`Submit` 从未发生**；
  我们看到的 `clientClose` 是内核拆「死者连接」，不是客户端主动关闭。
- **崩溃报告没有落盘**：Data 卷 `CrashReporter/` 里 100 份 stackshot（288）、34 份真实崩溃（309，全是 liveactivitiesd）、
  **0 份 backboardd**；stackshot 中 backboardd 无一帧落在我们的 plugin/turnip 里。
- 已排除（不要再追）：floor 拒绝、ABI 结构不一致、沙箱为主因、6 MiB 连续物理、"客户端放弃"。
- **计划与进度（单一事实来源）**：[`../package/Gpu/PLAN.md`](../package/Gpu/PLAN.md)（§0 现状、§3 当前节点、§7 变更记录）
- **架构与判据**：[`../package/Gpu/ARCHITECTURE.md`](../package/Gpu/ARCHITECTURE.md)
- 模块状态：[`modules/gpu/status.md`](modules/gpu/status.md)（旧的 `modules/gpu/living-plan.md` 已过时，以 `PLAN.md` 为准）

## 路由

| 想知道 | 去哪 |
|---|---|
| 构建链命令、环境、bootstrap、产物哈希 | `knowledge/build-chain-2026-11-30.md` |
| **改了什么之后该编译/打包哪些**（组合与预设） | `tools/README.md` §2 |
| 每个脚本的用途/用法 | `tools/README.md` §1 |
| 工具与脚本清单（谁被配置引用） | `knowledge/scripts-catalog.md` |
| 硬件事实（地址/拓扑） | `knowledge/hardware.md` |
| 仓库落点、禁止项、提交规范 | `knowledge/repo-placement.md` |
| 构建机制（三棵树、同名覆盖、补丁分层） | `knowledge/project-mechanics.md` |
| 官方 UniXNU 流程 | `knowledge/unixnu-official-flow.md` |
| 环境/工具就绪状态 | `modules/env/status.md` |
| 真机启动状态/卡点分析 | `modules/bringup/status.md`、`modules/bringup/notes.md` |
| **GPU 计划与进度** | `../package/Gpu/PLAN.md` |
| **GPU 架构与当前卡点** | `../package/Gpu/ARCHITECTURE.md`、`modules/gpu/status.md` |
| 决策历史 | `decisions.md` |
| 当天工作记录 | `log/2026-11-30.md` |

## 文件地图（新增/删除 md 必须改这张表）

| 文件 | 性质 | 更新时机 |
|---|---|---|
| `index.md` | living | 路由/地图/焦点变化 |
| `decisions.md` | 只追加 | 方向性决定 |
| `assets.md` | living | 仓库/资产/产物变化 |
| `knowledge/build-chain-2026-11-30.md` | living | 构建链结果变化 |
| `knowledge/hardware.md` | living | 硬件事实增补 |
| `knowledge/repo-placement.md` | living | 落点/禁止清单变化 |
| `knowledge/project-mechanics.md` | living | 构建机制变化 |
| `knowledge/unixnu-official-flow.md` | living | 官方流程变化 |
| `knowledge/scripts-catalog.md` | living | 脚本增删/引用变化 |
| `modules/env/status.md`、`notes.md` | living / 追加 | 环境状态 |
| `modules/bringup/status.md`、`notes.md` | living / 追加 | 真机启动状态 |
| `tools/README.md` | living | 工具增删或用法变化 |
| `log/<日期>.md` | 只追加 | 当天工作 |

## 规则（2026-11-30 起）

- **新起点**：旧的 docs 总结与历史归档已清理（D-018）；不再保留独立 archive，需要旧材料时查设备仓 git 历史。
- 现行知识只写 `knowledge/`；单模块状态/细节写 `modules/<x>/`（按需建，现在是 `env` 一个）。
- 构建入口统一是 `_work/tools/build/build-all.sh`；`scripts/` 只留 9 个随代码提交的构建脚本。
- 产物归档到工作区 `gen/img/`、owner 密钥备份到 `gen/key/`（都不在 git 内）。
