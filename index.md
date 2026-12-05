# UniXNU-dagu 工作记录（`_work`）

更新：2026-12-06
项目：用 UniXNU（XNU 内核移植）把 iPadOS 17.7.11（21H461）跑到小米平板 5 Pro 12.4（dagu，SM8250-AC，8+128）；与 Android 双系统（`boot_a`/`boot_b`，`unixnu` 分区 48 GiB）。

**焦点（2026-12-06）：Adreno 650 GPU / Metal 接入 —— A6 达成（`fl55` 出全彩桌面），转 M5。**
- **A1–A6 全部真机通过**：内核 GPU 上电/CP 自检/SMMU/ABI v2 → 首次真实 `SubmitIbs` 207 µs 无 fault（`fl44` `0xF47` WB-IS）→ sRGB+XR10 前端跨过 `'b3a8'`（`fl43`）→ 8 槽多客户端（`fl52`）→ **ZAP 走 SCM PAS 13 退出安全模式（`fl55`）**。
- **A6 证据（`fl55`，`boot-fl55-20261205-2310.img` sha256 `2ec3aef7`）**：`backboardd`(slot 0) / `SpringBoard`(slot 1) / `WidgetRenderer_Default`(slot 2) 并发用 GPU，18 次 `DAGU-SWAP` 1600×2560 全 `accepted=1`，`crashed=0` / `ring timeout=0` / SMMU fault=0。真机日志 `gen/bootlog/boot-fl55-20261205-2310/untagged-232200/msgbuf.txt`。
- **关键教训**：CP 上电默认在**安全模式**（`RBBM_SECVID_TRUST_CNTL(0xf400)=0x1`）；不加载 ZAP 时提交要么 `CP_OPCODE_ERROR` 要么 `ring timeout`——这是 `fl53`/`fl54` 两轮失败的真因。
- **下一阶段 M5**：异步 `Submit`（Job 表）、每进程 GPU 页表、GIC SPI 300 真中断、`GetSurfaceGen`(20)。
- **计划与进度（单一事实来源）**：[`../package/Adreno650/PLAN.md`](../package/Adreno650/PLAN.md)（§0 现状、§1 验收阶梯、§5.2 镜像谱系、§7 变更记录）
- **架构与判据**：[`../package/Adreno650/ARCHITECTURE.md`](../package/Adreno650/ARCHITECTURE.md)
- **GPU 参考文档（现行）**：[`modules/gpu/`](modules/gpu/) —— `hardware/`（硬件事实：`power-clock`、`smmu-programming`、`smmu-initcontext`、`gmu-hfi`、`cp-sqe-zap`、`agx-abi`）、`evidence/`（取证：`vendor-boot-trace`、`vendor-kernel-rev`、`xnu-io`、`reverse/`）、`known-facts.md`、`sk-verify.md`、`gpu-audit-master.md`、`irq-design.md` + `irq-attach.patch`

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
| **GPU 计划与进度** | `../package/Adreno650/PLAN.md` |
| **GPU 架构与判据** | `../package/Adreno650/ARCHITECTURE.md` |
| **GPU 硬件/取证参考** | `modules/gpu/`（目录布局见上「焦点」末条） |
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
| `modules/gpu/hardware/*` | living | 硬件事实订正（寄存器/序列/ABI） |
| `modules/gpu/evidence/*` | 只追加 | 新取证材料（trace/反编译/日志分析） |
| `modules/gpu/known-facts.md`、`sk-verify.md`、`gpu-audit-master.md`、`irq-design.md` | living | 事实清单、骨架回归判据、审计结论、中断方案 |
| `tools/README.md` | living | 工具增删或用法变化 |
| `log/<日期>.md` | 只追加 | 当天工作 |

## `_work/` 目录布局（2026-12-06 清理后）

```
_work/
├── index.md  decisions.md  assets.md        顶层：路由 / 决策 / 资产
├── knowledge/                                现行通用知识（6 份）
├── modules/                                 单模块：env/ bringup/ display/ gpu/
│   └── <m>/tmp/                             ← 模块专属临时产物（gitignore）
├── tools/                                    build/ dual_sys/ forensics/ + README.md
├── third-party/LLM-Docs/                    上游文档副本
├── log/                                      当天工作记录（只追加）
└── tmp/                                      ← 跨模块临时产物（gitignore）
```

> 已删除（git 历史可取回）：`patch-work/`、`patches-draft/`、`tools/gpu-user/`、`tools/forensics/bootlog-tools/hosted/`、空文件 `pdev`。

## 规则（2026-11-30 起）

- **新起点**：旧的 docs 总结与历史归档已清理（D-018）；不再保留独立 archive，需要旧材料时查设备仓 git 历史。
- 现行知识只写 `knowledge/`；单模块状态/细节写 `modules/<x>/`（现在是 `env`、`bringup`、`gpu`）。
- GPU 的**进度**只写 `../package/Adreno650/PLAN.md`、**架构**只写 `ARCHITECTURE.md`；`modules/gpu/` 只放硬件事实与取证，不再保留第二份 status/plan/living-plan（2026-12-06 清理了 55 份过期过程文档）。
- 构建入口统一是 `_work/tools/build/build-all.sh`；设备仓共 **15 个**随代码提交的构建脚本，分两处：`scripts/` 根 3 个（`build-arm-driver.py`、`build-owner-systemos-policy.py`、`package.sh`）+ `scripts/dagu/` 12 个设备专属脚本（`dagu-<module>.py` 命名；`__pycache__` 不入库）。`board.toml` 里 dagu 脚本写 `dagu/<name>.py`（相对 `tree/scripts/`），另一类写 `scripts/dagu/<name>.py`（相对树根）。
- 产物归档到工作区 `gen/img/`、owner 密钥备份到 `gen/key/`（都不在 git 内）。
- **临时产物一律写 `tmp/`**：`_work/tmp/` 为跨模块共用，模块专属用 `_work/modules/<m>/tmp/`；两者都在 `.gitignore` 内，不提交、不放参考材料。
- 本仓 `_work/` 不再保留草稿区：`patch-work/`、`patches-draft/`、`tools/gpu-user/`、`bootlog-tools/hosted/` 已于 2026-12-06 删除（需要时查本仓 git 历史），实验性补丁草案只放 `tmp/` 或直接按 `package/Adreno650/PLAN.md` 的正式补丁路径落地。
