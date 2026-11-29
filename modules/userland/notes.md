# userland 笔记（只追加；每条：结论 — 级别 — 来源）

## AMFI / 信任链（旧 blocker 怎么过的）

- `AMFI: '/sbin/launchd': unsuitable CT policy 0` 的解法 = 构建 payload 时带 **owner trust cache**：`--owner-trust-cache ../UniXNU/build/ipsw-21H461-trust.bundle`；不带时 AMFI 直接杀 launchd/dyld（pid 1 退出），启动 panic — 已读取 — `_work/archive/BUILD-GUIDE-20261121.md:151`「owner trust cache | **必须**：dagu 的系统二进制是 adhoc 签名」
- trust cache bundle 的 sha256 会写进 `payload.json` 的 `trust_cache_sha256`（旧值 `aaf8776b…`）；为 `null` 即证明 payload 里没有 trust cache — 已读取 — `_work/archive/BUILD-GUIDE-20261121.md:151-152`
- `scripts/verify-boot-artifacts.py` 在 `build-boot.sh` / `build-all.sh` 末尾强制检查：`trust_cache_sha256` 非 null、FAT 里有 `kernel.macho.trustcache`、`[ui] scale == 4`；缺一项构建直接失败，**不要绕过它直接 `unixnu build payload`** — 已实测 — `scripts/verify-boot-artifacts.py:1-20`（2026-11-30 读取）
- `[ui]` 段不是 `unixnu build payload` 自动写的：payload.py 只写 version/[boot]/[kits]，缺 `[ui]` 菜单回退 scale 5（竖屏只画 3 张卡，第 4 项 Tools 不显示），由 `scripts/inject-menu-ui.py` 补回 — 已读取 — `scripts/verify-boot-artifacts.py:7-13`

## 跳过 Setup / 桌面

- `unixnu build payload --skip-setup` 往 Data seed 写 `SetupDone=true` 等，跳过 Setup 直进 SpringBoard — 已读取 — `_work/archive/DISPLAY-STATUS.md:82`
- `skip_setup_args = ["--no-auto-dim"]` **必须**：设 `SBDisableAutoDim`/`SBDontDimOrLockOnAC`/`SBDisableIdleSleep`；没有实体键的板子否则 SpringBoard 起来约 30 秒后自动熄屏并睡眠 — 已读取 — `_work/archive/DISPLAY-STATUS.md:83`
- `lite=2`：无 GPU 时禁用 icon services（`IconRendering uses Metal` 必然失败）；图标无图案，但 Home Screen/Dock/Settings 可用 — 已读取 — `_work/archive/DISPLAY-STATUS.md:84`
- `/chosen` 身份属性：`certificate-production-status=0`、`effective-production-status-ap=0`、`certificate-security-mode=1`、`effective-security-mode-sep=1` ⇒ `mobileactivationd` 走原生激活路径 — 已读取 — `_work/archive/DISPLAY-STATUS.md:85`

## MobileGestalt 与屏幕 scale

- `FBSDisplayMode.preferredScale` 来自 MobileGestalt 的 `main-screen-scale`，而 MobileGestalt 读 `/chosen/display-scale`；不声明 ⇒ scale=0 ⇒ 点尺寸 = 像素/0 = `inf` ⇒ `FBSDisplayMode cannot be configured as requested` ⇒ `brk`，SpringBoard **和** mediaserverd 一起死 — 已实测（历史环境） — `_work/archive/DISPLAY-STATUS.md:29-36`
- 修法只有一行：`[adt.chosen.u32] "display-scale" = 2`（1600×2560 px → 800×1280 pt）；nx769j / dby-w09 / e5 三块板同结论 ⇒ 板级通用坑 — 已实测（历史环境） — `_work/archive/DISPLAY-STATUS.md:40-44`

## Payload / userdata 构建

- payload 构建命令：`python3 ./unixnu build payload -D ../UniXNU-dagu --out ../UniXNU-dagu/out --unique-chip-id <id> --owner-trust-cache ...`；`--unique-chip-id` 必填，`--out` 必须与既有产物目录一致（否则落 `UniXNU/out`）；产物 160 MB，**含随机种子，两次构建不 bit-identical** — 已读取 — `_work/archive/BUILD-GUIDE-20261121.md:140-156`
- userdata 构建：`scripts/build-userdata.sh [--dry-run]`，默认 IPSW `../inputs/iPad_Pro_HFR_17.7.11_21H461_Restore.ipsw`（可用 `IPSW=` 覆盖）；产物 `userdata-root.img`(9.4 GB) + sparse；构建日志里 `OS ... sha256` 必须等于 OS 策略 `image_sha256`，`SystemOS ... sha256` 必须等于 `b4908cde…` — 已读取 — `_work/archive/BUILD-GUIDE-20261121.md:158-166`
- **DMG 只能只读挂载**：`044-76040-038.dmg` / `044-76034-038.dmg` 用 `hdiutil attach -readonly`；可写挂载改镜像会让 VerifiedRoot 签名表失配，启动以 `UFS ROOT FAILURE: root window read failed`（`verify=VR_BLOCK`）panic，只能从 IPSW 重新提取 — 已实测（历史环境） — `_work/archive/BUILD-GUIDE-20261121.md:169`

## 悬空引用（本模块相关）

- `_work/archive/DISPLAY-STATUS.md:116` 指向的 `docs/SPRINGBOARD-TRAP-STATUS.md` **不存在**（SpringBoard 崩溃 20+ 轮调查的结案文档缺失）；同表 `:118` 指向的 `plans/PROJECT-STATUS.md` 也不存在（仓库无 `plans/`）；`docs/` 目前只有 25 个条目 — 已实测 — `ls docs/SPRINGBOARD-TRAP-STATUS.md` / `ls plans` → 均 No such（2026-11-30）
