# 归档区（`_work/archive/`）

> 这里放 **2026-11-30 之前**的历史文档、证据链与参考源码副本。**只查证，不更新、不往里补内容。**
> 现行知识在 `_work/knowledge/`，现行状态在 `_work/modules/<x>/status.md`，工作方式见 `../../work-rules.md`。
> 行号引用仍然有效（文件内容未改）；引用路径统一写成 `_work/archive/<文件名>:行号`。

## 1. 迁移说明

2026-11-30「docs 收口」：`UniXNU-dagu/docs/` 整体撤销（根 10 份 + 原 `_work/archive/` 13 份 + `_work/archive/gpu-re/` + `_work/archive/ref-adreno740/` + 两个工具目录）。
- 工具移到仓内可用位置：`scripts/abi-scripts/` → `scripts/abi-scripts/`，`scripts/bootlog-tools/` → `scripts/bootlog-tools/`。
- 其余全部原文搬到本目录，**未删证据**；唯一删除的是与新版重复的 `BUILD-GUIDE-FULL.md`（内容已并入 `BUILD-GUIDE-20261121.md`）。
- 生效名称冲突：现版 `PROJECT-GUIDE.md` / `BUILD-GUIDE.md` 分别改名 `PROJECT-GUIDE-20261130.md` / `BUILD-GUIDE-20261121.md`，旧版保留原名。

## 2. 索引

### 2.1 构成「现行知识」的原稿（已提炼，通常不必细读）

| 文件 | 内容 | 现用替代 |
|---|---|---|
| `PROJECT-GUIDE-20261130.md` | 2026-11-30 重写版入门（单机环境） | `_work/index.md` + `knowledge/{repo-placement,project-mechanics,hardware}.md` |
| `BUILD-GUIDE-20261121.md` | 完整构建指南（旧机器实测：bootstrap/密钥/构建链/刷写） | `knowledge/build-pipeline.md` |
| `ABI-DISCOVERY.md` | 190 槽 ABI 静态定位法（kernelcache + radare2） | `modules/kernel/notes.md` |
| `BOOTLOG-SUMMARY.md` | BootLog 架构、日志窗布局、取日志流程 | `modules/kernel/notes.md` |
| `DISPLAY-STATUS.md` | 显示子系统状态与 P4 计划（2026-11-20） | `modules/display/status.md`、`modules/display/notes.md` |
| `HW-INVENTORY.md` | dagu 硬件清单（SoC/内存/时钟/UFS/显示/触控/GPU…） | `knowledge/hardware.md` |
| `MEASUREMENTS.md` | 设备实测值（身份、内存、UFS 几何、显示/输入） | `knowledge.md`、`modules/dualsys/notes.md` |
| `MENU-LAYOUT.md` | UniXNU 菜单布局算术与 `[ui] scale` 修法 | `modules/uefi/notes.md` |
| `PLAN-BASE-DRIVERS.md` | 驱动路线图（GPU 冻结、显示/触控/音频/视频） | 各模块 `status.md`、`knowledge/hardware.md` |
| `UFS-INVENTORY.md` | UFS 控制器/PHY/SMMU/ICE/分区/根卷全量事实 | `knowledge/ufs-facts.md` + `modules/storage/notes.md` |

### 2.2 历史过程（只有查证时才读）

| 文件 | 内容 | 现用替代 |
|---|---|---|
| `PROJECT-GUIDE.md` | 旧双主机（Mac VM `mymac` + Windows）入门，路径失效 | 见 2.1 |
| `BUILD-GUIDE.md` | 旧 333 行编译指南 | `BUILD-GUIDE-20261121.md` / `knowledge/build-pipeline.md` |
| `CONFIGURATION.md` | 2026-11-18 配置快照 | `board.toml`（权威） |
| `PORTING-LOG.md` | 早期 bring-up 流水（2026-11-14~） | `modules/{kernel,uefi,storage}/notes.md` |
| `MIGRATION.md` | 14 个设备文件从官方仓搬回的迁移记录 | `knowledge/repo-placement.md` §1 |
| `MILESTONE-2026-11-14-MENU.md` | 菜单里程碑 + 当时主机排错 12 条 | `modules/uefi/notes.md` |
| `MILESTONE-2026-11-16-UFS-DUALBOOT.md` | UFS 打通 + 双系统切分 + F2FS 缩容教训 | `modules/{storage,dualsys}/notes.md` |
| `GPU-STATUS.md` | GPU 逐轮实验日志（v 系列镜像） | `gpu-re/00-STATUS.md` → `gpu-re/05-FINDINGS-20261124.md`、`modules/gpu/notes.md` |
| `GPU-KERNEL-NOTES.md` | GPU 内核侧调研（含「桌面走 CPU 合成」论证） | `gpu-re/`、`modules/gpu/notes.md` |
| `DISPLAY-PORT-NOTES.md` | 显示移植 §1–26 逐轮反汇编证据（1538 行） | `modules/display/notes.md` |
| `UFS-DEBUG-SUMMARY.md` | UFS 调试流水 | `UFS-INVENTORY.md`、`knowledge/ufs-facts.md` |
| `GPU-BRINGUP-CHECKPOINT-20261120.md` | 2026-11-20 中途检查点（结论已被推翻/推进） | `gpu-re/05-FINDINGS-20261124.md` |

### 2.3 本次清理过程的记录

| 文件 | 内容 |
|---|---|
| `AGENTS-review-20261130.md` | 对旧 26 KB `AGENTS.md` 的逐条复核（11 项）与处理结果；结论已落地，留作历史 |

### 2.4 证据链与参考源码（原样保留）

| 路径 | 内容 |
|---|---|
| `gpu-re/00-STATUS.md` | GPU 入口：卡在 GPU SMMU 安全侧的结论与已排除项 |
| `gpu-re/05-FINDINGS-20261124.md` | 308 行实验全记录（v23→v71） |
| `gpu-re/01-*` ~ `04-*` | 厂商二进制/内核源/固件三方对照与 diff |
| `gpu-re/A650-GMU-*` | GMU 冷启动寄存器图与 trace |
| `ref-adreno740/` | `UniXNU/drivers/Adreno740` 的上游副本（A7xx 参考实现，76 文件） |
| `scripts-20261130/` | 2026-11-30 优化后的 37 个设备脚本完整副本（300 KB）；是否从设备仓删除见 `knowledge/scripts-removal-plan.md` |

## 3. 使用规则

1. **不更新**：发现归档文档过时/有错，改 `_work` 现行文件或在 `notes.md` 记「已排除」，不要改这里。
2. **引用格式**：`_work/archive/<文件>:<行号>`；不要写 `docs/`（该目录已不存在）。
3. 删除归档内容必须单独决策并记 `decisions.md`（现在默认永久保留）。
