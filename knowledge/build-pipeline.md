# 构建流程（本机重建手册）
> 来源：`_work/archive/BUILD-GUIDE-20261121.md`（2026-11-20 旧机器实测；本机未验证）。状态见 `_work/modules/env/status.md`。
> 历史环境一句：旧流程跑在「Mac VM(`/Users/mymac`) + Windows 双机」，2026-11-30 起作废，改本机单机。

### 脚本速查

每个 `scripts/*` 的用途、被谁引用、该不该跑，见 `_work/knowledge/scripts-catalog.md`（**其中 8 个被 `board.toml` 直接引用，不能删/改名**）。

## 0. 先决条件（本机缺什么）
`R=/Users/lihaisong/Desktop/work/unixnu/unixnu-dagu`

| 项 | 本机 | 处理 |
|---|---|---|
| `out/`、`uefi-dagu/Build/` | ❌ 都不存在 | 走 §2 |
| IPSW | ✅ `/Users/lihaisong/Desktop/data/ipsw/iPad_Pro_HFR_17.7.11_21H461_Restore.ipsw`（6.8 GB）| 内含 `044-76040-038.dmg`=OS(5.15 GB)、`044-76034-038.dmg`=SystemOS(3.30 GB) |
| DMG 缓存 | ❌ `UniXNU/.cache`、`UniXNU-dagu/.cache` 均无 | §2 ① 用 `UniXNU/scripts/extract-target-volume.py` 从 IPSW 解 |
| Data 种子 `data-21H461.dbr` | ❌ 全机无备份 | **不可从仓库重建**（打包 DBRDISK1）：从旧机备份取回，或 `build payload --init-data --ipsw $IPSW` 首装新建（待验证）|
| owner trust cache `UniXNU/build/ipsw-21H461-trust.bundle` | ❌ 缺（`unixnu.local.toml`、`build-boot.sh` 都引用）| `UniXNU/scripts/bundle-ipsw-trust.py OUT STATIC [MORE...]`，源＝IPSW 的 StaticTrustCache + Cryptex1,SystemTrustCache（参数待确认）|
| LLVM 15（`$HOME/env-llvm15`）+ `$HOME/llvm-env`（`llvm-objcopy`）| ❌ 两个目录都不存在 | **硬要求**：kernel/固件都要求 clang/ld.lld 同版本 15（`CLANGPDB requires matching…`）。本机只有 Apple clang 17 / MacPorts llvm-20，不能替代（待验证）|
| OpenSSL 3 | ✅ `/opt/local/libexec/openssl3`（**不是** `/usr/local/opt/openssl@3`）| 编 `verified-root.dylib` 用 |
| owner 密钥 + `verified-root.dylib` | ❌ 随旧 `out/` 丢失 | **无法从源重建**：§2 ⑤ 会生成**全新**密钥 ⇒ 旧 `boot.img`/`userdata` 全不兼容，必须成对重建重刷；生成后立刻备份 `keys/` |

三条红线：① `UniXNU/` 零修改；② 不要 `rm -rf out/dagu`（内含不可重建的 owner 密钥与 policy），只删具体陈旧文件；③ boot.img 与 userdata 必须同批。

## 1. 每个 shell 必须 export（含本机待确认项）
```bash
cd /Users/lihaisong/Desktop/work/unixnu/unixnu-dagu/UniXNU
export PATH="$HOME/llvm-env/bin:$HOME/.local/bin:$HOME/bin:$HOME/Library/Python/3.12/bin:$PATH"
export CLANG_BIN=$HOME/env-llvm15/bin
export UNIXNU_PROBE_CAVE_BASE=0xFFFFFFF0073F92D8
export XNU_VERIFIED_ROOT_ARCHIVE=$PWD/../UniXNU-dagu/out/dagu/ipados-17.7.11-21H461/dagu/tree/build/verified-root-os-xnu-bundle/libVerifiedRootProbe.a
```
- 前两行的两个目录本机都没有 ⇒ 待安装；`UNIXNU_PROBE_CAVE_BASE` 不设则 kernel 构建失败。
- `unixnu` 命令必须显式带 `--out ../UniXNU-dagu/out`（不带会落到 `UniXNU/out`）。本仓另有 `unixnu.local.toml`（`scripts/build-all.sh` 自动 `--config` + `UNIXNU_OUT`），与显式 `--out` 指向同一目录。

## 2. 一次性 bootstrap（顺序 + 每步产物）
```bash
R=/Users/lihaisong/Desktop/work/unixnu/unixnu-dagu; TV=$R/UniXNU-dagu/.cache/firmware/target-volumes
IPSW=/Users/lihaisong/Desktop/data/ipsw/iPad_Pro_HFR_17.7.11_21H461_Restore.ipsw
mkdir -p $TV && cd $R/UniXNU
# ① 解 DMG（本机 .cache 为空才需要）→ UniXNU/.cache/firmware/target-volumes/
python3 scripts/extract-target-volume.py OS --ipsw $IPSW
python3 scripts/extract-target-volume.py Cryptex1,SystemOS --ipsw $IPSW
cp -n $R/UniXNU/.cache/firmware/target-volumes/044-76040-038.dmg $TV/
# ② 只读挂到两个固定 mountpoint（脚本用 hdiutil info 校验 -readonly + 固定路径，两盘都要挂）
hdiutil attach -readonly -noverify $TV/044-76040-038.dmg -mountpoint $TV/os-mount
hdiutil attach -readonly -noverify $TV/044-76034-038.dmg -mountpoint $TV/systemos-mount
# ③ 拉源码/submodule（必须先于 tree，否则报 has no source yet）+ 选配置
python3 ./unixnu fetch     -D ../UniXNU-dagu --out ../UniXNU-dagu/out
python3 ./unixnu ipsw fetch -D ../UniXNU-dagu --out ../UniXNU-dagu/out   # 需要 044-76034 等时
python3 ./unixnu defconfig dagu_defconfig -D ../UniXNU-dagu --out ../UniXNU-dagu/out
# ④ 拼 tree（tree/.cache/firmware 软链到设备仓 .cache）
python3 ./unixnu tree -D ../UniXNU-dagu --out ../UniXNU-dagu/out
T=../UniXNU-dagu/out/dagu/ipados-17.7.11-21H461/dagu/tree
# ⑤ owner 密钥 + verified-root.dylib（一次性、幂等：已有私钥不重生成）
python3 $T/kits/VerifiedRoot/tests/check.py --output $T/build/verified-root-host --openssl-prefix /opt/local/libexec/openssl3
# ⑥ 两份 root policy
python3 $T/scripts/build-owner-os-policy.py        # -> $T/build/verified-root-os/verification.json
python3 $T/scripts/build-owner-systemos-policy.py  # -> $T/build/verified-root-systemos/verification.json
```
产物：`$T/build/verified-root-host/keys/{owner.pem,owner-public.pem}`、`$T/build/verified-root-host/verified-root.dylib`、上面两个 `verification.json`。**`keys/` 立刻单独备份**（丢了旧镜像全不兼容）。

## 3. 构建链（命令 → 产物 → 大小/sha）
推荐入口：`cd $R/UniXNU-dagu && bash scripts/build-all.sh`（同上顺序，且自动补 owner trust cache、`[ui]` 注入、config 新鲜度检查、`verify-boot-artifacts.py`；单步 `build-all.sh kernel|package|firmware|payload|bootimg|userdata|verify`）。
等价逐步命令（archive 原文；先做 §1 export；`OUT=../UniXNU-dagu/out`、`CHIP=ac6ddcb54ddd360b`）：
```bash
cd /Users/lihaisong/Desktop/work/unixnu/unixnu-dagu/UniXNU; OUT=../UniXNU-dagu/out
python3 ./unixnu build kernel   -D ../UniXNU-dagu --out $OUT          # → kernel/kernel.macho 127,651,840 B
python3 ./unixnu build package  -D ../UniXNU-dagu --out $OUT
python3 ./unixnu build firmware -D ../UniXNU-dagu --out $OUT --uefi ../uefi-dagu --target RELEASE
python3 ./unixnu build payload  -D ../UniXNU-dagu --out $OUT --unique-chip-id $CHIP --data-ramdisk ../UniXNU/.cache/firmware/data-21H461.dbr   # → payload/payload.img 167,772,160 B
python3 ./unixnu bootimg -D ../UniXNU-dagu --out $OUT --uefi ../uefi-dagu --dtb ../uefi-dagu/Resources/DTBs/dagu.dtb --target RELEASE   # → boot/boot.img 169,930,752 B
```
手工做 payload/bootimg 会漏两样（`build-boot.sh` 已内置）：`--owner-trust-cache ../UniXNU/build/ipsw-21H461-trust.bundle`（缺则 AMFI 杀 launchd/dyld→panic）；`scripts/inject-menu-ui.py --payload … --scale 4`（缺则菜单少第 4 项）。

kernel 链两个隐藏依赖：`archive-18-build-verified-root-probe` 需 `tree/build/verified-root-os/verification.json`（§2 ⑥）；`build-xnu-4k-baseline.sh:770-772` 需 `$XNU_VERIFIED_ROOT_ARCHIVE` 指向 `…/verified-root-os-xnu-bundle/libVerifiedRootProbe.a`（§1）。

## 4. userdata / 分区镜像
```bash
cd $R/UniXNU-dagu
IPSW=/Users/lihaisong/Desktop/data/ipsw/iPad_Pro_HFR_17.7.11_21H461_Restore.ipsw bash scripts/build-userdata.sh
```
必须显式传 `IPSW`（脚本默认 `../inputs/…`，本机不存在）。产物在 `out/dagu/ipados-17.7.11-21H461/dagu/userdata/`：`userdata-root.img` 8,743,148,032 B、`userdata-root.sparse.img` 8,811,400,488 B（**刷机用**）、`userdata-root.json` 829 B。
## 5. 刷写（双系统；UniXNU 分区名 `unixnu`）
```bash
fastboot boot out/dagu/ipados-17.7.11-21H461/dagu/boot/boot.img            # 只试机，不写分区
fastboot flash unixnu out/dagu/ipados-17.7.11-21H461/dagu/userdata/userdata-root.sparse.img
fastboot flash boot out/dagu/ipados-17.7.11-21H461/dagu/boot/boot.img      # 仅在确认后使用
```
`boot.img` 与 `userdata-root.sparse.img` 必须来自同一次构建（owner 密钥一致）。
## 6. 产物清单与校验
| 文件 | 大小 | sha256 |
|---|---|---|
| `boot/boot.img` | 169,930,752 | `f492f5fed545d56a4d704e0894dc4158fc538188a3a7defcbc38ff57a47fc8a9` |
| `payload/payload.img` | 167,772,160 | —（含随机种子，不强求可比）|
| `kernel/kernel.macho` | 127,651,840 | —（旧记录未存）|
| `userdata/userdata-root.img` | 8,743,148,032 | `fd43ee7035ce185ce4215ac93fdc006fd784a54b3b7442e21457c226cbe03093` |
| `userdata/userdata-root.sparse.img` | 8,811,400,488 | `80e4010399bce698db9c8c8a95d1e50dc2fd4a23e751638001f485400bf30bce` |
```bash
cd $R/UniXNU-dagu; D=out/dagu/ipados-17.7.11-21H461/dagu
shasum -a 256 $D/kernel/kernel.macho $D/payload/payload.img $D/boot/boot.img $D/userdata/userdata-root.img $D/userdata/userdata-root.sparse.img
python3 scripts/verify-boot-artifacts.py --device-dir $D   # 缺 [ui] 或缺 trust cache 直接失败
```
## 7. 排错速查（症状 → 原因 → 处理）
| 症状 | 原因 | 处理 |
|---|---|---|
| `no configuration: run "unixnu defconfig"` | `defconfig` 未带 `--out`，或清了 `out/` | 带 `--out` 重跑 defconfig |
| `FileNotFoundError: …/verified-root-os/verification.json` | 未做 §2 ⑥ | 执行 bootstrap |
| `test -f "$VERIFIED_ROOT_ARCHIVE" failed` | 未 export `XNU_VERIFIED_ROOT_ARCHIVE` | 见 §1 |
| `verified-root.dylib` 缺失 / `openssl/evp.h not found` | `--openssl-prefix` 指错 | 用 `/opt/local/libexec/openssl3` |
| `Require the existing exact original OS input` | DMG 不在 `.cache/firmware/target-volumes/` | §2 ①② |
| `Require one existing exact read-only image attachment` | DMG 未 `-readonly` 挂到固定 mountpoint | §2 ② |
| `CLANGPDB requires matching LLVM and LLD releases` | 没设 `CLANG_BIN` 或 clang/lld 版本不一致 | §1，装 LLVM 15 |
| `hdiutil: attach failed - 资源忙` | 同一 DMG 已挂在别处 | `hdiutil detach /dev/diskN` 后按固定 mountpoint 重挂 |
