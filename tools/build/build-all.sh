#!/bin/bash
# build-all.sh — dagu 一键编译脚本
#
# 所有配置从 UniXNU-dagu/ 私有仓库读取，不修改 UniXNU/ 官方仓库。
# 用法:
#   _work/tools/build/build-all.sh              # 全量编译（kernel + package + firmware + payload + bootimg）
#   _work/tools/build/build-all.sh kernel       # 只编译内核
#   _work/tools/build/build-all.sh payload      # 只编译 payload
#   _work/tools/build/build-all.sh bootimg      # 只编译 boot 镜像
#   _work/tools/build/build-all.sh userdata     # 编译 userdata（体积大，显式执行）
#   _work/tools/build/build-all.sh all          # 全量 + userdata
set -euo pipefail

# === 路径配置（全部相对于本脚本位置）===
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DEV_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"  # UniXNU-dagu/ (script lives in _work/tools/build)
PROJECT_ROOT="$(dirname "$DEV_ROOT")"         # uinxnu-dagu-3/
UX_ROOT="$PROJECT_ROOT/UniXNU"               # UniXNU/（官方，不动）
UEFI_ROOT="$PROJECT_ROOT/uefi-dagu"          # uefi-dagu/

# === 环境变量（不写 unixnu.local.toml，不碰 UniXNU/）===
export UNIXNU_OUT="$DEV_ROOT/out"
export UNIXNU_PROBE_CAVE_BASE=0xFFFFFFF0073F92D8
export PATH="$HOME/llvm-env/bin:$HOME/.local/bin:$HOME/bin:$HOME/Library/Python/3.12/bin:$PATH"

# === 构建参数 ===
CHIP_ID="${CHIP_ID:-ac6ddcb54ddd360b}"
TARGET="${TARGET:-RELEASE}"
DTB="$UEFI_ROOT/Resources/DTBs/dagu.dtb"
OUT="$UNIXNU_OUT/dagu/ipados-17.7.11-21H461/dagu"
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
    local carrier="$OUT/tree/build/sheng-ufs/libShengUfs.a"
    local kit="$OUT/tree/build/dagu-a650-gmu/libDaguA650Gmu.a"
    for f in "$OUT/kernel/kernel.macho" "$carrier" "$kit"; do
        if [ -f "$f" ]; then
            printf '  %-24s %s  %s\n' "$(basename "$f")" \
                "$(stat -f '%Sm' -t '%H:%M:%S' "$f")" "$(shasum -a 256 "$f" | cut -c1-16)"
        fi
    done
    if [ -f "$carrier" ]; then
        # No pipe here: `grep -q` exits early, llvm-nm dies of SIGPIPE, and `set -o pipefail`
        # then reports the pipeline as failed even though the symbol was found.
        nm_out=$(llvm-nm -g "$carrier" 2>/dev/null || true)
        case "$nm_out" in
            *_A650GmuColdStart*)
                echo "  a650 kit: _A650GmuColdStart present in libShengUfs.a" ;;
            *)
                echo "  WARNING: _A650GmuColdStart is NOT in $carrier - the kernel will not contain the a650 kit" >&2 ;;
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

build_userdata() {
    echo "== ④ userdata =="
    # The sparse image is what fastboot can stream; build-userdata.sh is the only step
    # that packs it, so delegate whenever an IPSW is available.
    if [ -n "${IPSW:-}" ]; then
        IPSW="$IPSW" DEVICE_DIR="$OUT" OUT="$UNIXNU_OUT" bash "$SCRIPT_DIR/build-userdata.sh"
    else
        echo "== WARNING: IPSW is unset, so no sparse image will be packed =="
        cd "$UX_ROOT"
        python3 ./unixnu build userdata -D ../UniXNU-dagu --config "$DEV_ROOT/unixnu.local.toml"
    fi
    echo "== userdata: $OUT/userdata/userdata-root.img (+ .sparse.img when IPSW is set) =="
}

# payload 与 bootimg 不能分开做。`unixnu build payload` 只写 version/[boot]/[kits]，
# 不写 [ui]（菜单退回 scale 5，第四张卡画不出来），也只有在给了
# --owner-trust-cache 时才把 kernel.macho.trustcache 打进去（缺了 AMFI 会杀掉 pid 1）。
# 所以这两步一律交给 build-boot.sh：它补 [ui]、带上 owner trust cache 与 Data seed，
# 并在最后跑 verify-boot-artifacts.py（缺任何一项就让构建失败。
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
CANONICAL_ORDER="kernel package firmware userdata payload bootimg verify"

expand_target() {
    case "$1" in
        all)         echo "kernel package firmware payload bootimg verify" ;;
        image)       echo "kernel package firmware payload bootimg verify" ;;
        full)        echo "kernel package firmware userdata payload bootimg verify" ;;
        boot)        echo "payload bootimg verify" ;;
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
  payload    只重建 payload（会重打 ADT/kernel_args；注入 [ui]）
  bootimg    只重打 boot.img（复用已有 payload）
  userdata   只产 userdata raw + sparse（需要 IPSW=）
  verify     只校验已有产物（trust cache / [ui] / 哈希）
预设:
  boot        payload + bootimg + verify        （改 board.toml ADT/kernel_args/资产）
  kernel-boot kernel + payload + bootimg + verify（改内核/驱动/补丁）
  uefi-boot   package + firmware + bootimg + verify（改 uefi-dagu 固件）
  image/all   kernel + package + firmware + payload + bootimg + verify
  full        同 image + userdata
  plan        打印「改动 → 该跑什么」对照表
环境: CLANG_BIN（固件）、IPSW（userdata）、UNIXNU_*（一般不用手动设）。
TXT
}

plan() {
    cat <<'TXT'
改动位置                                  →  建议
------------------------------------------+--------------------------------
package/、patches/xnu/、configs/、scripts/  →  kernel-boot
  （内核/驱动/补丁/defconfig/archive 脚本）
board.toml 的 ADT / kernel_args / [payload] →  boot
Data seed / trust bundle / [ui]/skip-setup  →  boot
uefi-dagu/ 固件代码或 FD                     →  uefi-boot
只在 out/ 里已有产物，想核对                  →  verify
userdata 窗口 / OS profile / IPSW           →  userdata（IPSW=…）
不确定 / 全新树                              →  all（或 full）
TXT
}

# === 主流程 ===
check_deps
if [ "$#" -eq 0 ]; then set -- all; fi
case "${1:-}" in
    plan|--plan) plan; exit 0 ;;
    -h|--help|help) usage; exit 0 ;;
esac

requested=""
for arg in "$@"; do
    for target in $(expand_target "$arg"); do
        case " $CANONICAL_ORDER " in
            *" $target "*) requested="$requested $target" ;;
            *) echo "unknown target: $target" >&2; echo "" >&2; usage >&2; exit 2 ;;
        esac
    done
done

for target in $CANONICAL_ORDER; do
    case " $requested " in
        *" $target "*) ;;
        *) continue ;;
    esac
    case "$target" in
        kernel)   build_kernel ;;
        package)  build_package ;;
        firmware) build_firmware ;;
        userdata) build_userdata ;;
        payload)  build_payload ;;
        bootimg)  build_bootimg ;;
        verify)   verify ;;
    esac
done

echo ""
echo "== 完成 =="
