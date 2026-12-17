# 项目机制（构建系统怎么把仓库拼起来）

> 从旧 `AGENTS.md` §2 抽出来的**不过时**部分，2026-11-30 对照源码抽查过；2026-12-17 按四层目录重组（`D-037`）与 GNU Make 构建体系（`D-033`）复核。机制细节以官方源码为准；这里只回答「为什么改了不生效」。
> 抽查方式与日期见每条的「核」注。

## 三棵树

- **root** = 官方 `UniXNU/`（构建系统、组件目录、OS profile、共享脚本）；**device** = `UniXNU-dagu/`；**tree** = 每次构建拼出来的暂存树 `out/<device>/<os_profile>/<config>/tree/` — 已读取 — `UniXNU/scripts/unixnu/config.py:7`（`drivers/ kits/ patches/ scripts/ package/` 布局注释）
- `tree/scripts` 是**复制**：按「官方 → SoC → 设备」顺序递归复制，设备副本最后落地 ⇒ 同名文件**静默覆盖**；且复制**从不删除**陈旧文件 — 已读取 — `UniXNU/scripts/unixnu/tree.py:30-43`（`_copy_scripts`）
- 其余模块在 tree 里多为**符号链接**（`package` → 官方 package、`kits/dagu` → 设备 `package/`） — 已读取 — `AGENTS.md` §3.3 原文（旧文档）

## 配置怎么生效

- `out/.../.config` 是**生成物**（`config_fragments` 有序合并 + defconfig 最后应用）；改 defconfig / fragments 后不重跑 `defconfig`，旧 `.config` 照旧生效 — 已读取 — 旧 `AGENTS.md` §4.1（多轮实测）
- `board.toml [kernel] archives` 是**整体替换，不是追加**：设备层必须重列 arch 层条目；条目只认「裸文件名 → `tree/scripts/<name>`」或绝对路径，`device:` 前缀不支持；`component:ID` 走组件 recipe — 已读取 — 旧 `AGENTS.md` §4.5
- `os_overrides` = 把指定 profile 的表合并到板级值上，`remove` 按点分键删除；本板用它 `remove = ["kernel.patch_series"]` 接管补丁序列 — 已实读 — `patches/xnu/series` 头注释 + `board.toml`
- `feeds.toml` 按 `(kind, name)` 覆盖，设备层最后读必然赢；`unixnu.lock` 记录解析结果 — 已读取 — 旧 `AGENTS.md` §2.5 / `UniXNU/scripts/unixnu/feeds.py`
- 设备侧 19 个模块的 `.a` 由 `scripts/dagu/dagu.mk` 显式 `include` 各目录 `build.mk` 决定，**注释掉一行即在构建中禁用该模块**（`D-033`） — 已实读 — `scripts/dagu/dagu.mk`

## 补丁怎么拼

- 分层顺序 `arch → soc → os → device` 串接，逐条 `git apply`，**不是二选一**；同一 patch 出现在两层会硬报错 — 已读取 — `UniXNU/scripts/unixnu/patches.py:10-30`（`plan` 在 `:13`）
- 跨层顺序依赖（`zzz-boot-progress` 必须晚于 `sheng-platform-power`）导致 device 层不够用时，用 `os_overrides` 重写序列，不改官方 OS series — 已读取 — 本仓 `patches/xnu/series` 头注释（2026-11-15 实测）
- 设备层补丁已收敛至 **18 个**，`series` 14 条生效；USB 控制台两条归组 `patches/xnu/usb-console/`，早启统一走 `patches/xnu/dagu-board-bsd-init.patch`（`D-036`） — 已实读 — `patches/xnu/`

## 构建陷阱（症状 → 真因）

| 症状 | 真因 | 处理 |
|---|---|---|
| 改完 defconfig「没生效」 | 旧 `.config` 没重生成 | 重跑 `unixnu defconfig dagu_defconfig` |
| 改了脚本但构建用的还是旧的 | `tree/scripts` 只叠加不清理 | 删对应 tree 下文件或 `rm -rf out/dagu`（**先做下面的 owner 密钥备份**） |
| 改 `board.toml` 的 ADT/内核参数没生效 | payload/bootimg 没重建 | `build payload` + `bootimg` 是强制链路 |
| 构建报 `package` 步骤失败 | 找不到官方 `UniXNUPkg` | 不搬 UniXNUPkg，或显式只构建 kernel/firmware/payload |
| 换块板出现 dagu 文件 | 同名覆盖/脚本归属错 | 跑一次 `unixnu tree` 用别的板验证 tree 不含 dagu 文件 |

## 首次建树须知（4 条永久要点）

1. **`out/` 里有不可重建的东西**：`out/.../tree/build/verified-root-host/keys/` 含**不可重建的 owner 密钥**——清 `out/` 之前必须先备份到 `../../gen/key/`，否则整条 owner-trust 链只能重头申请。
2. **干净树首次建内核要跑两遍**：先 Pass1、再 Pass2。第一遍只为给 `scripts/dagu/dagu-gop-display.py` 提供一个 candidate `kernel.macho`（它要从上一版产物取符号/哈希基线），第二遍才是可刷的镜像；只跑一遍会卡在显示归档校验。
3. **`.DS_Store` 会毁掉 feed**：`out/feeds/corecrypto-*` 里出现 `.DS_Store` 会触发 `The crypto reference must stay immutable` 而中止构建。处理：`find out/feeds -name .DS_Store -delete`（Finder 逛过 `out/` 就会产生）。
4. **这些环境变量已内置，不要手设**：`SSL_CERT_FILE` / `CLANG_BIN` / `UNIXNU_PROBE_CAVE_BASE` / `XNU_VERIFIED_ROOT_ARCHIVE` 均已由 `_work/tools/build/build-all.sh` 导出默认值；手动覆盖反而容易指向错误版本（`NO_HOOKS=1` 与 `CLANG_BIN` 是少数有意义的显式开关）。

## 验证最小集（改代码后按类型挑）

1. 产物 sha256 与改前比（bit-identical 是最强证据；payload 含随机种子，不强求）。
2. `tree/scripts` 与两仓库 `scripts/` 对照，确认只有预期文件被遮蔽。
3. 补丁按顺序 `git apply --check` 全过，或构建日志无 "patch appears twice"。
4. `unixnu status` 的 revision 与实际 checkout 一致；`fetch` 后 `unixnu.lock` diff 可解释。
5. 动了同名覆盖/脚本归属 → 换块板跑 `unixnu tree` 做外溢回归。
