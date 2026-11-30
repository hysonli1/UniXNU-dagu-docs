# UniXNU-dagu 工作记录（`_work`）

更新：2026-11-30
项目：用 UniXNU（XNU 内核移植）把 iPadOS 17.7.11（21H461）跑到小米平板 5 Pro 12.4（dagu，SM8250-AC，8+128）；与 Android 双系统（`boot_a`/`boot_b`，`unixnu` 分区 48 GiB）。
焦点：**真机首启卡苹果 logo**（用户态已起、Data 卷写路径失败，见 `modules/bringup/status.md`）。刚做完日志分析，已生成一次性 `data-reset=1` 镜像；下一步按该镜像重启并复测 store/SpringBoard。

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
