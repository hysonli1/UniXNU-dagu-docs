# UniXNU 官方流程一页纸（开工对照用）

> 来源：官方仓库 `UniXNU/` 的**英文** docs（快照 2026-11-30）。`UniXNU/docs/zh/` 有同名中文译本，行号不同，**以英文为准**；本文引用行号一律指英文版。
> 引用简写约定：`device-repository.md:` / `steps.md:` / `records.md:` / `dual-system-partition.md:` / `cli.md:` 分别指 `UniXNU/docs/porting/` 与 `UniXNU/docs/reference/` 下的同名文件；`userdata.md:` 指 `UniXNU/docs/concepts/userdata.md`。
> 用法：开工前扫一遍第 2、4、6 节；细节仍需回原文（每节都给了 `文件:行`）。

## 1. 设备仓库该有什么

官方布局 `device-repository.md:11-27`（`UniXNU-<device>/` 下）：

| 项 | 作用（一句话） | 依据 |
| --- | --- | --- |
| `AGENTS.md` / `README.md` | 板级范围、前置条件、构建命令 | `device-repository.md:12-13` |
| `board.toml` | 板名、kit、SoC 源、OS profile、DTS 入口、固件路径 | `steps.md:68`「set the board name, kit, SoC source, OS profile, DTS entry」 |
| `porting.toml` | 移植记录主体（区域/证据/完成度） | `device-repository.md:16` |
| `.github/workflows/porting-record.yml` / `package.yml` | 记录校验、打包 CI | `device-repository.md:17-18` |
| `feeds.toml` | SoC 仓库 URL 与 commit | `steps.md:70`「set the SoC repository URL and commit」 |
| `configs/<device>_defconfig` | 内核配置入口，被 `kernel.defconfig` 选中 | `device-repository.md:20`、`:52` |
| `dts/<device>.dts` | 板级 DTS，被 `device_tree.source` 选中 | `device-repository.md:21` |
| `patches/xnu/series` | 有序补丁列表（可 arch/soc/os/device 四层） | `device-repository.md:22`、`:273` |
| `scripts/package.sh` | 干净检出即可产出两个产物的打包脚本 | `device-repository.md:23` |
| `proprietary-files.txt` | 所需固件文件、来源、hash | `device-repository.md:24`、`:55` |
| `package/` | 板级代码/组件 recipe，拼装后挂到 `kits/<board.kit>` | `device-repository.md:25`、`steps.md:105-106` |
| `local.toml`（gitignore）/ `local.toml.example` | 机器本地覆盖，示例入库、实体忽略 | `device-repository.md:26`、`:33` |
| `unixnu.lock` | `fetch` 后写入源码 pin，**要提交** | `device-repository.md:34`「Commit `unixnu.lock` after fetching」 |

## 2. 标准命令链（都在**官方 UniXNU 仓库根**跑，`-D` 指设备仓库）

`device-repository.md:68`：「Run from the main UniXNU checkout.」

| # | 命令 | 产物/说明 | 依据 |
| --- | --- | --- | --- |
| 1 | `./unixnu defconfig <device>_defconfig -D ../UniXNU-<device>` | 选定板/OS/arch 配置，写入 `out/<device>/<os_profile>/<config>/` | `steps.md:96` |
| 2 | `./unixnu fetch` | 拉取并 pin 源码 → `unixnu.lock` | `steps.md:97`、`device-repository.md:34` |
| 3 | `./unixnu status --json` / `./unixnu tree` | 看 profile、组件 revision、override、补丁顺序；拼装树 `out/<device>/<os_profile>/<config>/tree/` | `steps.md:98-99`、`:105` |
| 4 | `./unixnu build <target>` | 目标：`kernel` `package` `firmware` `payload` `userdata`（另 `prelink`）；顺序为 userdata → kernel(+prelink) → package → payload → firmware | `cli.md:49`、`:51` |
| 5 | `./unixnu bootimg` | 打包启动镜像；固件卷默认取 `--uefi` 输出，ramdisk 默认取 payload 输出 | `cli.md:65` |
| 6 | `python3 scripts/porting-record.py check --device ../UniXNU-<device>` | 记录校验器，报 identity/coverage/evidence 错误 | `device-repository.md:73-77`、`records.md:12` |
| — | 换 OS：任意命令加 `--os VERSION` | 例如 `--os macos-27` | `steps.md:102` |

产物位置：拼装树 `out/<device>/<os_profile>/<config>/tree/`，设备包在其中为 `kits/<board.kit>`（`steps.md:105-106`）。

## 3. 分层与覆盖语义

| 层 | 内容 | 依据 |
| --- | --- | --- |
| `UniXNU/profiles/arch/arm64` | 通用 ARM64 构建配置与补丁 | `steps.md:34` |
| `UniXNU-<soc>-common` | SoC 资源、DTSI、platform ops、补丁 | `steps.md:35` |
| `UniXNU/profiles/os/<profile>` | XNU/IPSW 版本、ABI、prelink、OS 补丁 | `steps.md:36` |
| `UniXNU-<device>` | 板级接线、组件选择、固件与分区策略 | `steps.md:37` |
| `uefi-<device>` | 固件平台与外设初始化 | `steps.md:39` |

- 覆盖语义：**数组是整体替换，不是合并**——覆盖时必须写全组件/归档/配置片段/补丁序列（`steps.md:85`「Arrays replace inherited arrays.」）。
- 补丁顺序固定为 arch → soc → os → device 四段 series 串接（`device-repository.md:273`）。
- 双 OS 板：第二个 profile 的值写进 `[os_overrides."<profile>"]`，其 defconfig 进 `[package.defconfig]`（`steps.md:88`）。

## 4. 双系统与 userdata（官方要求「实测」，禁止抄板）

**分区（experimental）**：`dual-system-partition.md:1-5`
- `scripts/dual_sys/partition.py` 经 ADB 探测布局 → 在线缩 F2FS → 从 `userdata` 末尾切出 `unixnu`（`:3`）。
- 保留 userdata 的 start/type/GUID/attributes；新设备为 `/dev/block/by-name/unixnu`；格式化/装系统/配启动是后续独立步骤（`:5`）。
- 前提硬条件：F2FS 4096 字节块、512 blocks/segment、内核实现 `F2FS_IOC_RESIZE_FS`（`:13`）、userdata 是最后一个占用分区；不满足直接停（`:20`）。
- 容量用 `--size-gib`（正整数 GiB，可 32.5），边界 1 MiB 对齐（`:97`）。

**userdata 几何**：`userdata.md`
- 原始镜像不改，只加 manifest 把每个镜像映射到分区窗口（`:3`）。
- header 4096 字节、零填充到 1 MiB，首窗口 `0x100000`，每窗口 1 MiB 对齐（`:27`）。
- 两个窗口：`OS` ← IPSW `OS`；`SystemOS` ← `Cryptex1,SystemOS`（`:33-34`）。
- 容量 `(last_lba - first_lba + 1) * lba_bytes`，镜像大于容量则拒绝（`:43`、`:46`）。
- 根卷靠 `/chosen/root-matching` 里的 **OS 窗口卷 UUID** 匹配（`:62`）。
- Data 卷独立于 userdata 镜像，来自 payload 的 Data seed；内核接受 ≤1 TiB，>2 GiB 只保留非零页（`:66`、`:68`）。
- 报告 `userdata-root.json` 含 `hardware_tested` 资格位（`:78`）。

**关键红线**：`steps.md:24`「Hardware addresses and partition geometry must come from the target board.」——地址/分区几何必须来自目标板实测，不许照搬别的板。

## 5. 移植记录（porting.toml / records 工作流）

- Format 2 设备仓库维护 `porting.toml`（`records.md:3`）；`README`/`AGENTS.md` 与记录身份必须对齐 `board.toml`。
- 每个 area 必填：inputs、configuration、procedure、findings、completion、limits、next action、evidence（`records.md:17`）。
- 每个被选组件及其 catalog 依赖都必须归入某个 area；缺的用 `not-applicable` 并在 `limits` 说明（`records.md:37-38`）。
- 证据条目含 `kind`/`reference`/`result`（`records.md:61`），引用须为 HTTPS 或仓库内提交文件；大日志外存（`records.md:80`）。
- 完成度分级：`host-verified`=主机命令+完整 commit+可访问日志（`records.md:74`）；`device-verified`=再加设备命令与固件/镜像标识（`records.md:75`）。
- 流程：建记录 → 填 area → 定级 → 跑 checker 清零错误 → 发布带 `unixnu` topic 的 commit（`records.md:9-13`）。

## 6. 官方明确禁止/注意

- **不改官方仓库**：所有命令从官方 checkout 执行，设备侧只经 `-D` 传入（`device-repository.md:68`、`steps.md:96`）。
- **示例仓库不可交付**：`board.example = true` 必须删除，「The build commands reject repositories marked as examples.」（`steps.md:82-83`）。
- **二进制/固件不入库**：构建树链接 `.cache/firmware`，`without copying them into the repository`（`device-repository.md:431`）。
- **记录必须带可复核证据**，不能让 identity/coverage/evidence 报错遗留（`records.md:12`）。
- **发布**：加 `unixnu` GitHub topic 并验证，porting-record 检查必须通过（`device-repository.md:109`、`:128`）。
- **双系统仍是 experimental**（`dual-system-partition.md:1`），不可当定型方案写进结论。

## 7. 本项目（UniXNU-dagu）与官方默认的差异

以下为**可核实的文件层面观察**（对照本仓库实际 `ls`），不是官方规定：

- 官方要求 `.github/workflows/porting-record.yml|package.yml`（`device-repository.md:17-18`）；本项目**无 `.github/`**，且 `.gitignore:20` 显式写了 `/.github/`（注释称「Not tracked: … the remote CI workflows」）⇒ 是**有意不跟踪**，不是遗漏；是否恢复由用户决定。
- 官方本地覆盖文件名为 `local.toml`（`device-repository.md:33`）；本项目为 `unixnu.local.toml` / `unixnu.local.toml.example`。
- 官方要求 `patches/xnu/series`（`device-repository.md:22`）；本项目**有** `patches/xnu/series`（git 跟踪，9 条生效 + 1 条停用注释），`patches/xnu/` 另有 5 个补丁文件、`patches/` 根另有 2 个显示补丁 —— 口径**符合**官方。
- 官方布局无 `board-bak*.toml`（`device-repository.md:11-27`）；本项目根部有 `board-bak.toml`、`board-bak-2.toml`（均被 git 跟踪），属临时备份，建议移出仓库（见 `_work/archive/AGENTS-review-20261130.md` A-5）。
- 命名一致项：仓库名 `UniXNU-<device>`（`device-repository.md:11`）→ `UniXNU-dagu` ✓；`board.toml`/`feeds.toml`/`configs/dagu_defconfig`/`dts/dagu.dts`/`package/`/`proprietary-files.txt`/`unixnu.lock` 均在位 ✓。
