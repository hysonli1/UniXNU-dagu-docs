#!/bin/bash
# build-all.sh — dagu 一键编译脚本
#
# 所有配置从 UniXNU-dagu/ 私有仓库读取，不修改 UniXNU/ 官方仓库。
# 用法:
#   _work/tools/build/build-all.sh              # 全量编译（kernel + package + firmware + payload + bootimg + verify）
#   _work/tools/build/build-all.sh kernel       # 只编译内核
#   _work/tools/build/build-all.sh hooks        # 只跑 compose-hooks.py，写 build/hooks/*
#   _work/tools/build/build-all.sh payload      # 只重建 payload（自动带已有的 build/hooks/hooks-build.env）
#   _work/tools/build/build-all.sh bootimg      # 只编译 boot 镜像
#   _work/tools/build/build-all.sh plan         # 打印「改了什么 → 该跑什么」
#
# 已下线: userdata（旧三容器镜像的 raw + sparse）。Wave 2 只有一张单 47 GiB APFS 整盘镜像，
# 由 scripts/dagu/build-single-apfs-image.py 产出；`build-all.sh userdata` 只打印完整命令并非 0 退出。
set -euo pipefail

# === 路径配置（全部相对于本脚本位置）===
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DEV_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"  # UniXNU-dagu/ (script lives in _work/tools/build)
PROJECT_ROOT="$(dirname "$DEV_ROOT")"         # uinxnu-dagu-3/
UX_ROOT="$PROJECT_ROOT/UniXNU"               # UniXNU/（官方，不动）
UEFI_ROOT="$PROJECT_ROOT/uefi-dagu"          # uefi-dagu/

# === 环境变量（不写 unixnu.local.toml，不碰 UniXNU/）===
export UNIXNU_OUT="${UNIXNU_OUT:-$DEV_ROOT/out}"
export UNIXNU_PROBE_CAVE_BASE=0xFFFFFFF0073F92D8
export PATH="$HOME/llvm-env/bin:$HOME/.local/bin:$HOME/bin:$HOME/Library/Python/3.12/bin:$PATH"

# === 板级标识（board.toml 唯一真源；BOARD_NAME / OS_PROFILE 可覆盖）===
BOARD_TOML="${BOARD_TOML:-$DEV_ROOT/board.toml}"
board_field() {
    python3 - "$BOARD_TOML" "$1" <<'PY'
import sys
import tomllib

path, key = sys.argv[1], sys.argv[2]
try:
    with open(path, 'rb') as handle:
        board = tomllib.load(handle).get('board', {})
except FileNotFoundError:
    raise SystemExit(f'board.toml not found: {path}')
value = board.get(key)
if not value:
    raise SystemExit(f'{path}: [board].{key} is missing')
print(value)
PY
}
BOARD_NAME="${BOARD_NAME:-$(board_field name)}"
OS_PROFILE="${OS_PROFILE:-$(board_field os_profile)}"

# === 构建参数 ===
CHIP_ID="${CHIP_ID:-ac6ddcb54ddd360b}"
TARGET="${TARGET:-RELEASE}"
DTB="$UEFI_ROOT/Resources/DTBs/dagu.dtb"
OUT="${DEVICE_DIR:-$UNIXNU_OUT/$BOARD_NAME/$OS_PROFILE/$BOARD_NAME}"
# Inputs the kernel link and the XNU source prep otherwise expect from the shell.
export XNU_VERIFIED_ROOT_ARCHIVE="${XNU_VERIFIED_ROOT_ARCHIVE:-$OUT/tree/build/verified-root-os-xnu-bundle/libVerifiedRootProbe.a}"
export SSL_CERT_FILE="${SSL_CERT_FILE:-/etc/ssl/cert.pem}"

# === 依赖检查 ===
check_deps() {
    local missing=0
    for cmd in python3 xcrun git make; do
        command -v "$cmd" >/dev/null || { echo "ERROR: $cmd not found"; missing=1; }
    done
    [ "$missing" = 0 ] || exit 1
    [ -d "$UX_ROOT" ] || { echo "ERROR: UniXNU/ not found at $UX_ROOT"; exit 1; }
    [ -d "$UEFI_ROOT" ] || { echo "ERROR: uefi-dagu/ not found at $UEFI_ROOT"; exit 1; }
}

# === 单步构建 ===
build_kernel() {
    echo "== ① kernel =="
    # Finder leaves .DS_Store inside the corecrypto reference worktree; the archive
    # rejects any untracked file there ("The crypto reference must stay immutable").
    find "$OUT/../feeds" "$OUT/tree/refer" -name .DS_Store -delete 2>/dev/null || true
    # .config is only read by the build, never regenerated. If its inputs changed since
    # it was produced, compiling here would silently use the old CONFIG_* set.
    python3 "$SCRIPT_DIR/config-freshness.py" --device "$DEV_ROOT" --out "$OUT" || {
        echo "  .config is stale: run _work/tools/build/defconfig-dagu.sh, then rebuild" >&2
        exit 1
    }
    cd "$UX_ROOT"
    python3 ./unixnu build kernel -D ../UniXNU-dagu --config "$DEV_ROOT/unixnu.local.toml"
    echo "== kernel provenance =="
    local ufs="$OUT/tree/build/dagu/libUfsDisk.a"
    local gpu="$OUT/tree/build/dagu/libAdreno650.a"
    for f in "$OUT/kernel/kernel.macho" "$ufs" "$gpu"; do
        if [ -f "$f" ]; then
            printf '  %-24s %s  %s\n' "$(basename "$f")" \
                "$(stat -f '%Sm' -t '%H:%M:%S' "$f")" "$(shasum -a 256 "$f" | cut -c1-16)"
        fi
    done
    if [ -f "$gpu" ]; then
        # No pipe here: `grep -q` exits early, llvm-nm dies of SIGPIPE, and `set -o pipefail`
        # then reports the pipeline as failed even though the symbol was found.
        nm_out=$(llvm-nm -g "$gpu" 2>/dev/null || true)
        case "$nm_out" in
            *_A650GmuColdStart*)
                echo "  a650 kit: _A650GmuColdStart present in libAdreno650.a" ;;
            *)
                echo "  WARNING: _A650GmuColdStart is NOT in $gpu - the kernel will not contain the a650 kit" >&2 ;;
        esac
    fi
    echo "== kernel: $OUT/kernel/kernel.macho =="
}

build_package() {
    echo "== ② package =="
    cd "$UX_ROOT"
    python3 ./unixnu build package -D ../UniXNU-dagu --config "$DEV_ROOT/unixnu.local.toml"
}

build_firmware() {
    echo "== ③ firmware =="
    cd "$UX_ROOT"
    python3 ./unixnu build firmware -D ../UniXNU-dagu --config "$DEV_ROOT/unixnu.local.toml" --uefi ../uefi-dagu --target "$TARGET"
    echo "== firmware: $UEFI_ROOT/Build/daguPkg/${TARGET}_CLANGPDB/FV/SILICIUM_UEFI.fd =="
}

# ④ SysHook 编排：把 package/core/OsProfile/hooks/<os-profile>/*.toml 一次性编成三个交付件
#   build/hooks/<profile>-addon.bin   NGPUADD2 addon（所有单元 + hooks.manifest）
#   build/hooks/hooks-trust.json      owner trust 清单（cdhash + constraintCategory）
#   build/hooks/hooks-build.env       GPU_ADDON / HOOKS_TRUST_MANIFEST / OWNER_TRUST_BUNDLE
# 默认全量链不含本步：build-boot.sh 会自动读上一次留下的 hooks-build.env，所以只改内核/固件时
# 不必重编 hooks。改了 package/core/OsProfile/hooks/ 或 launchd delta 才显式跑
#   build-all.sh hooks payload bootimg     （= 预设 hooks-boot）
build_hooks() {
    echo "== ④ hooks（SysHook compose-hooks.py）=="
    local script="$DEV_ROOT/scripts/dagu/compose-hooks.py"
    [ -f "$script" ] || { echo "ERROR: 缺少 $script" >&2; exit 1; }
    python3 "$script"
    local hooks_dir="$DEV_ROOT/build/hooks"
    [ -f "$hooks_dir/hooks-build.env" ] || {
        echo "ERROR: compose-hooks.py 没有写出 $hooks_dir/hooks-build.env" >&2
        exit 1
    }
    echo "== hooks: $hooks_dir/{<profile>-addon.bin, hooks-trust.json, hooks-build.env} =="
    echo "   build-boot.sh 会自动读取 hooks-build.env（NO_HOOKS=1 可关）"
}

# 旧三容器 userdata 已下线（Wave 2）。绝不静默退回旧路径：打印完整替代命令并非 0 退出。
userdata_retired() {
    cat >&2 <<TXT
== 目标 userdata 已下线（Wave 2：单 47 GiB APFS 容器）==
旧的三容器镜像（\`unixnu build userdata\` + Android sparse）不再生成。现役镜像只有一张
单 47 GiB APFS 整盘镜像（OS + Data 同容器），raw / sparse 编码与全自动自检都由
scripts/dagu/build-single-apfs-image.py 自带（旧 tools/build/make-sparse.py 已删除）。

请改用（需要 root：非 root 进程写不出 uid 0 的 APFS inode，脚本会 fail closed 并打印同样的命令）:

  cd $DEV_ROOT
  sudo python3 scripts/dagu/build-single-apfs-image.py --skip-setup

默认产物（--out-raw / --out-sparse / --out-manifest 可覆盖）:
  $PROJECT_ROOT/gen/img/unixnu-single-apfs-47g-<timestamp>.raw
  $PROJECT_ROOT/gen/img/unixnu-single-apfs-47g-<timestamp>.sparse.img
  $PROJECT_ROOT/gen/img/unixnu-single-apfs-47g-<timestamp>.json   （层表 / GPT CRC / Data UUID 自检）

刷写（物理目标只有 \`unixnu\` 一个分区，boot 走 boot_b）:
  fastboot flash unixnu $PROJECT_ROOT/gen/img/unixnu-single-apfs-47g-*.sparse.img

设计与验收见 _work/modules/storage/single-apfs-design.md §5.2 / §8。
TXT
    exit 2
}

# payload 与 bootimg 不能分开做。`unixnu build payload` 只写 version/[boot]/[kits]，
# 不写 [ui]（菜单退回 scale 5，第四张卡画不出来），也只有在给了
# --owner-trust-cache 时才把 kernel.macho.trustcache 打进去（缺了 AMFI 会杀掉 pid 1）。
# 所以这两步一律交给 build-boot.sh：它补 [ui]、带上 owner trust cache 与 hooks addon
# （自动读 build/hooks/hooks-build.env，NO_HOOKS=1 可关）、并在最后跑
# verify-boot-artifacts.py（缺任何一项就让构建失败）。
# 2026-11-20 就是因为跨过了它，payload 里没有信任缓存（trust_cache_sha256=null），
# 真机每次都卡在 "unsuitable CT policy 0"。
build_payload() {
    echo "== ⑤ payload (+ [ui]) =="
    UNIQUE_CHIP_ID="$CHIP_ID" bash "$SCRIPT_DIR/build-boot.sh" --skip-bootimg
    echo "== payload: $OUT/payload/payload.img =="
}

build_bootimg() {
    echo "== ⑥ bootimg =="
    UNIQUE_CHIP_ID="$CHIP_ID" bash "$SCRIPT_DIR/build-boot.sh" --skip-payload
    echo "== bootimg: $OUT/boot/boot.img =="
}

# all/full 用这个：payload + [ui] + bootimg 一次做完，不会漏步。
build_boot_once() {
    echo "== ⑤⑥ payload + [ui] + bootimg =="
    UNIQUE_CHIP_ID="$CHIP_ID" bash "$SCRIPT_DIR/build-boot.sh"
}

# === 哈希校验 ===
verify() {
    echo ""
    echo "== 校验 =="
    shasum -a 256 \
        "$OUT/kernel/kernel.macho" \
        "$OUT/payload/payload.img" \
        "$OUT/boot/boot.img" \
        "$UEFI_ROOT/Build/daguPkg/${TARGET}_CLANGPDB/FV/SILICIUM_UEFI.fd" 2>/dev/null || true
    echo ""
    echo "== 产物清单 =="
    ls -lh "$OUT/kernel/kernel.macho" "$OUT/payload/payload.img" "$OUT/boot/boot.img" 2>/dev/null
    echo ""
    echo "== 产物校验（缺 [ui] / 缺信任缓存就失败）=="
    python3 "$SCRIPT_DIR/verify-boot-artifacts.py" --device-dir "$OUT"
}

# === 目标、预设与依赖顺序 ===
# 单个目标只在 .config 新鲜时构建；预设 = 常用组合的别名。
# hooks 排在 payload 之前：payload 消费 hooks-build.env；userdata 已下线，不在链上。
CANONICAL_ORDER="kernel package firmware hooks payload bootimg verify"

expand_target() {
    case "$1" in
        all)         echo "kernel package firmware payload bootimg verify" ;;
        image)       echo "kernel package firmware payload bootimg verify" ;;
        full)        echo "kernel package firmware payload bootimg verify" ;;
        boot)        echo "payload bootimg verify" ;;
        hooks-boot)  echo "hooks payload bootimg verify" ;;
        kernel-boot) echo "kernel payload bootimg verify" ;;
        uefi-boot)   echo "package firmware bootimg verify" ;;
        *)           echo "$1" ;;
    esac
}

usage() {
    cat <<'TXT'
用法: build-all.sh <target...>        （可组合多个，按依赖顺序执行）
目标:
  kernel     只编译内核（archives 全量重跑）
  package    只编译 UniXNU.efi
  firmware   只编译固件 FD（需要 uefi-dagu 子模块）
  hooks      只跑 SysHook 编排（compose-hooks.py → build/hooks/{addon.bin,hooks-trust.json,hooks-build.env}）
             不跑也可以：build-boot.sh 会自动读上一次留下的 build/hooks/hooks-build.env
  payload    只重建 payload（重打 ADT/kernel_args；注入 [ui]；自动带 hooks addon + 信任缓存）
  bootimg    只重打 boot.img（复用已有 payload）
  verify     只校验已有产物（trust cache / [ui] / 哈希）
预设:
  boot        payload + bootimg + verify          （改 board.toml ADT/kernel_args/资产）
  hooks-boot  hooks + payload + bootimg + verify   （改 package/core/OsProfile/hooks/、launchd delta）
  kernel-boot kernel + payload + bootimg + verify  （改内核/驱动/补丁）
  uefi-boot   package + firmware + bootimg + verify（改 uefi-dagu 固件）
  image/all   kernel + package + firmware + payload + bootimg + verify
  full        同 image/all（userdata 已下线，见下）
  plan        打印「改动 → 该跑什么」对照表
已下线:
  userdata   旧三容器 userdata（raw + sparse）。Wave 2 的单 47 GiB APFS 整盘镜像改由
             scripts/dagu/build-single-apfs-image.py 产出；本脚本只打印完整命令并以非 0 退出。
选项:
  -n, --dry-run  只打印将要执行的步骤与命令，不编译、不写任何产物
  -h, --help     打印本说明
环境: CLANG_BIN（固件）、NO_HOOKS=1（payload 不带 hooks）、IPSW 已不再需要、UNIXNU_*（一般不用手动设）。
TXT
}

plan() {
    cat <<'TXT'
改动位置                                       →  建议
-----------------------------------------------+--------------------------------
package/、patches/xnu/、configs/、scripts/     →  kernel-boot
  （内核/驱动/补丁/defconfig/archive 脚本）
package/core/OsProfile/hooks/、launchd delta     →  hooks-boot
  （SysHook 单元 → compose-hooks.py 重编 addon + 信任清单）
board.toml 的 ADT / kernel_args / [payload]     →  boot
Data seed / trust bundle / [ui]/skip-setup      →  boot
uefi-dagu/ 固件代码或 FD                        →  uefi-boot
只在 out/ 里已有产物，想核对                     →  verify
单 47 GiB APFS 整盘镜像（OS.dmg/SystemOS.dmg）  →  不在本脚本：
                                                  sudo python3 scripts/dagu/build-single-apfs-image.py --skip-setup
不确定 / 全新树                                  →  hooks all（首次先编 hooks，再全量）
TXT
}

# === 主流程 ===
# 先处理选项/帮助/速查：--help 不应因为 UniXNU/ 还没克隆好就失败。
DRY_RUN=0
kept=()
for arg in "$@"; do
    case "$arg" in
        -n|--dry-run) DRY_RUN=1 ;;
        *) kept+=("$arg") ;;
    esac
done
set -- ${kept[@]+"${kept[@]}"}

if [ "$#" -eq 0 ]; then set -- all; fi
case "${1:-}" in
    plan|--plan) plan; exit 0 ;;
    -h|--help|help) usage; exit 0 ;;
esac

[ "$DRY_RUN" -eq 1 ] || check_deps

requested=""
for arg in "$@"; do
    # 已下线目标：立刻给指引并非 0 退出（绝不静默退回旧三容器路径）。
    case "$arg" in
        userdata) userdata_retired ;;
        full) echo "== 注：full 已等同 image/all；userdata 已下线（单 47 GiB APFS 镜像见 build-all.sh plan）==" ;;
    esac
    for target in $(expand_target "$arg"); do
        case " $CANONICAL_ORDER " in
            *" $target "*) requested="$requested $target" ;;
            *) echo "unknown target: $target" >&2; echo "" >&2; usage >&2; exit 2 ;;
        esac
    done
done

# dry-run 打印每个 step 实际会执行的命令；与下面的分派一一对应。
dry_hint() {
    case "$1" in
        kernel)   echo "python3 $SCRIPT_DIR/config-freshness.py --device $DEV_ROOT --out $OUT  &&  cd $UX_ROOT && python3 ./unixnu build kernel" ;;
        package)  echo "cd $UX_ROOT && python3 ./unixnu build package" ;;
        firmware) echo "cd $UX_ROOT && python3 ./unixnu build firmware --uefi ../uefi-dagu --target $TARGET" ;;
        hooks)    echo "python3 $DEV_ROOT/scripts/dagu/compose-hooks.py   # -> $DEV_ROOT/build/hooks/" ;;
        payload)  echo "bash $SCRIPT_DIR/build-boot.sh --skip-bootimg" ;;
        bootimg)  echo "bash $SCRIPT_DIR/build-boot.sh --skip-payload" ;;
        verify)   echo "python3 $SCRIPT_DIR/verify-boot-artifacts.py --device-dir $OUT" ;;
    esac
}

for target in $CANONICAL_ORDER; do
    case " $requested " in
        *" $target "*) ;;
        *) continue ;;
    esac
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "== dry-run: $target"
        echo "   $(dry_hint "$target")"
        continue
    fi
    case "$target" in
        kernel)   build_kernel ;;
        package)  build_package ;;
        firmware) build_firmware ;;
        hooks)    build_hooks ;;
        payload)  build_payload ;;
        bootimg)  build_bootimg ;;
        verify)   verify ;;
    esac
done

if [ "$DRY_RUN" -eq 1 ]; then
    echo ""
    echo "== dry-run：以上步骤未执行，未写任何产物 =="
    exit 0
fi

echo ""
echo "== 完成 =="
