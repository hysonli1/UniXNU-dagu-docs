# `scripts/` 清除方案（决策待定，2026-11-30）

> 目标（用户）：最终仓库里**没有 `scripts/` 目录**，脚本知识收归 `_work`。
> 现状：37 个文件已优化（旧机器路径已去、废弃脚本已删）并**完整归档到 `_work/archive/scripts-20261130/`**（300 KB，逐字节一致）。
> 本文只回答「能不能删、删了会怎样、怎么删最省事」。**未删**，等决策。

## 1. 机制事实：为什么不能直接删

| 事实 | 源码证据（`UniXNU/`） |
|---|---|
| 构建树只从「root / soc / device」各自仓库的 `scripts/` 目录**复制**脚本进 `tree/scripts/` | `scripts/unixnu/tree.py:78-83`（`bases = [root, soc, device]`，`_copy_scripts(base/'scripts', tree/'scripts')`） |
| `[kernel] archives` 的裸文件名解析到 `tree/scripts/<name>`；只接受裸名或**绝对路径** | `scripts/unixnu/kernel.py:178-190`（`ctx.tree / 'scripts' / executable`） |
| `[payload] skip_setup_tool` 同样拼成 `tree/<tool_path>` | `scripts/unixnu/payload.py:114-128`（`ctx.tree / tool_path`） |
| `[firmware] preflight` 与 `[package]` 脚本也走 `tree/scripts` | `scripts/unixnu/firmware.py`、`cli.py` 的 release 步骤 |
| `feeds.toml` 的 `kind="script"` 模块**不会**被复制进 tree（tree 组装时跳过 script 类模块） | `scripts/unixnu/tree.py:67`（`if kind in ('script','soc'): continue`） |
| 官方设备仓契约本身要求 `scripts/package.sh`（"identical in every device repository. Do not edit it"） | 当前 `scripts/package.sh:2-4`；官方 `porting/device-repository.md` |
| **所有参考机型仓库都有 `scripts/`**：marble 12、j716f 11、raphael 48、thyme 15/8、sheng 223、shennong 11 | `refs/other/*/scripts`（2026-11-30 实测） |

**结论**：`scripts/` 是官方设备仓的标准落点。要让目录消失，只能二选一——放弃 board 级构建钩子，或脱离官方设备仓契约。

## 2. 当前依赖（删目录前必须处理）

**A. 配置直接引用（8 个）**
`board.toml`：`[kernel] archives` 里 5 个（`build-arm-driver.py`、`build-native-ufs-dagu.py`、`build-dagu-a650-gmu.py`、`build-platform-power-dagu.py`、`build-gop-display-dagu.py`）、`[kernel.embedded_components]` 里 `GopFramebuffer` 的命令、`[firmware] preflight`（`prepare-dagu-firmware.py`）、`[payload] skip_setup_tool`（`seed-data-dagu-prefs.py`）、`[package]` 的 `package.sh`。
**B. 间接依赖（被 A 或人工入口调用）**
`build-all.sh`（首推入口）→ `defconfig-dagu.sh` + `config-freshness.py`；`build-boot.sh` → `inject-menu-ui.py` + `verify-boot-artifacts.py`；`build-userdata.sh` → `make-sparse.py`；bootstrap → `build-owner-systemos-policy.py`。
**C. 纯工具/设备操作**：`abi-scripts/`、`bootlog-tools/`、`fdt_inventory.py`、`dump-data-store.py`、`rebuild-data-image.py`、`dual_sys/`、`tests/`。

## 3. 三个选项

### 选项 A（推荐，保留官方契约）：scripts/ 只留必需，知识在 `_work`
- 保留 A 类 8 个 + B 类 6 个（共 14 个）；C 类移入 `_work/archive/scripts-20261130/`（已归档）后从仓库删除。
- 代价：目录仍存在（14 个文件）；收益：`unixnu build/release` 全程可用，符合官方设备仓。
- 结论：**不满足「目录清除」**，但最稳。

### 选项 B（满足目标）：清空并摘引用
- 步骤：① 归档（已完成）；② `git rm -r scripts/`；③ 从 `board.toml` 摘掉 `archives` 里 5 条设备脚本、`embedded_components`、`preflight`、`skip_setup_tool`、`[package]` 对 package.sh 的依赖；④ `configs/dagu_defconfig` 关掉对应 `CONFIG_XNU_*`/archive 行；⑤ 删除 `unixnu.local.toml`、`porting.toml` 中指向脚本的项；⑥ 记录「板级构建暂停」到 `_work/modules/env/status.md`。
- 代价：**仓库暂时不能产出 kernel/firmware/payload/boot 镜像**（`unixnu release` 与自定义 driver 全部失效），也偏离官方设备仓契约；UFS/显示/GPU/A650/PMDR 都要等重构用官方组件或上游 PR 重建。
- 收益：目录消失，仓库变成「官方骨架 + 设备数据」；与「新的开始」一致。
- 可逆性：git 历史 + `_work/archive/scripts-20261130/` 双保险。

### 选项 C（最干净但需上游）：先收敛再删
- 把 UFS 换回**官方 `ShengUfs` 组件**（`components.toml:123`，recipe=`build-arm-driver.py ShengUfs`），dagu 差异只留补丁；显示 `GopFramebuffer` 是官方 embedded 组件（`components.toml:208`），但 provider 脚本目前无官方替代 → 需要上游支持（如官方提供 board provider 约定或设备 driver 组件），或提 PR。
- 收敛到只剩官方 `package.sh` 后，再讨论是否连它一起删。
- 代价：需要重构 + 可能的上游协作；收益：真正长久、可维护。

## 4. 建议

1. **如果下一阶段就要重写构建链**：选 B（现在满足目标，重构时按官方机制补回），但要把「构建暂停」写进 `env/status.md`，且**不要**在重构前刷机。
2. **如果还想随时能编译验证**：选 A，并把「零 scripts」作为重构后的验收项（选项 C）。

## 5. 已完成的收归（无论选哪个）

- `_work/archive/scripts-20261130/`：37 个优化后脚本的完整副本（300 KB），可直接对照/取回。
- `_work/knowledge/scripts-catalog.md`：每个脚本的作用、被谁引用、输入输出。
- `_work/modules/env/notes.md`：旧机器硬编码路径的修复记录。
