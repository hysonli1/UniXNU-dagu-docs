#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause-Patent
#
# build.sh — 编译 gpu-user-test（A650 用户态验收程序）
#
# 三种构建方式，按你手上有什么选：
#
#   ./build.sh                # 【默认】在 Mac 上用 iPhoneOS SDK 交叉编译（推荐）
#   ./build.sh --on-device    # 在设备上直接编译（设备上要有 clang + IOKit/CoreFoundation 头）
#   ./build.sh --host         # 编译成 macOS 程序，只用来验证语法/失败路径（不需要设备）
#   ./build.sh --abi-check    # 用内核真头文件 A650Abi.h 交叉校验记录布局（只读，不改仓库）
#
# 关于设备工具链（重要）：
#   本仓的设备用户态是 iPadOS 17.7.11 的 rootfs，正常**没有**编译器与 SDK 头文件，
#   所以 --on-device 只在你自己塞了工具链的情况下可用；默认走 Mac 交叉编译再传过去。
#   交叉编译用的是 Xcode 的 iPhoneOS SDK（-isysroot），链接 IOKit.framework /
#   CoreFoundation.framework —— 预期设备 rootfs 里有（iPadOS 系统框架；
#   本机树内 .cache/fakeroot 只解出头文件，二进制未确认，见 README §8）。
#   如果你换了别的工具链（例如自建 libSystem + IOKit 头），把 CC/SDK/IOS_MIN 覆盖掉即可：
#       CC=/path/to/clang SDK=/path/to/sdk IOS_MIN=17.0 ./build.sh
#
# 产物默认放在本目录（$OUT 可覆盖；_work 是独立 git 仓，别把二进制 git add 进去）：
#       OUT_DIR=/tmp ./build.sh
#
# 编译出来只是第一步：设备上能不能**执行**还取决于 AMFI/trust cache（见 README.md §6）。

set -eu

HERE=$(cd "$(dirname "$0")" && pwd -P)
SRC="$HERE/gpu-user-test.c"
ABI_CHECK_SRC="$HERE/abi-crosscheck.cpp"
OUT_DIR=${OUT_DIR:-$HERE}
OUT=${OUT:-$OUT_DIR/gpu-user-test}
MODE=device
ARCH=${ARCH:-arm64}          # arm64 足够；要 arm64e 就 ARCH=arm64e
IOS_MIN=${IOS_MIN:-15.0}     # kIOMainPortDefault 是 iOS 15+；本项目设备是 17.7.11

usage() {
    sed -n '3,30p' "$0" | sed 's/^# \{0,1\}//'
    printf '\n可选环境变量: CC CXX ARCH IOS_MIN OUT_DIR OUT SDK\n'
}

for arg in "$@"; do
    case "$arg" in
        --host)       MODE=host ;;
        --device)     MODE=device ;;
        --on-device)  MODE=on-device ;;
        --abi-check)  MODE=abi-check ;;
        -h|--help)    usage; exit 0 ;;
        *) printf 'build.sh: 未知参数 %s\n\n' "$arg" >&2; usage >&2; exit 2 ;;
    esac
done

die() { printf 'build.sh: %s\n' "$*" >&2; exit 1; }

pick_clang() {
    if [ -n "${CC:-}" ]; then
        printf '%s' "$CC"
    elif command -v xcrun >/dev/null 2>&1; then
        xcrun --find clang
    else
        command -v clang || die "找不到 clang，请用 CC=... 指定"
    fi
}

mkdir -p "$OUT_DIR"

case "$MODE" in
device)
    CC_BIN=$(pick_clang)
    command -v xcrun >/dev/null 2>&1 || die "device 模式需要 Xcode 命令行工具（xcrun）"
    SDK=${SDK:-$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)}
    [ -n "$SDK" ] && [ -d "$SDK" ] || die "找不到 iPhoneOS SDK；装 Xcode 或传 SDK=/path/to/iPhoneOS.sdk"
    [ -f "$SDK/System/Library/Frameworks/IOKit.framework/Headers/IOKitLib.h" ] ||
        die "SDK 里没有 IOKit 头（$SDK）：确认装的是完整 iPhoneOS SDK"

    printf 'build.sh: 交叉编译 device (arch=%s, min=%s)\n' "$ARCH" "$IOS_MIN"
    printf 'build.sh:   sdk  = %s\n' "$SDK"
    printf 'build.sh:   out  = %s\n' "$OUT"
    "$CC_BIN" -std=gnu11 -O2 -g -Wall -Wextra \
        -arch "$ARCH" -miphoneos-version-min="$IOS_MIN" -isysroot "$SDK" \
        -framework IOKit -framework CoreFoundation \
        -o "$OUT" "$SRC"

    # 设备侧 AMFI 至少要有签名；ad-hoc 签名不等于能跑（还要 trust cache/entitlement，
    # 见 README §6）。这里只做 ad-hoc，失败不算构建失败。
    if command -v codesign >/dev/null 2>&1; then
        codesign --force --sign - "$OUT" >/dev/null 2>&1 ||
            printf 'build.sh: 提醒：ad-hoc codesign 失败（不影响产物，但设备上更可能被 AMFI 拒）\n' >&2
    fi
    printf 'build.sh: 完成 —— %s\n' "$OUT"
    printf 'build.sh: 下一步：传到设备并运行（README.md §5）；执行权限/trust cache 自己确认。\n'
    ;;
on-device)
    # 设备上直接编。没有 -isysroot：头文件必须已经在系统里（/usr/include 或 SDK 路径），
    # 没有的话这条走不通，请回到默认的交叉编译模式。
    CC_BIN=$(pick_clang)
    printf 'build.sh: 在设备上编译（CC=%s）\n' "$CC_BIN"
    "$CC_BIN" -std=gnu11 -O2 -g -Wall -Wextra \
        -framework IOKit -framework CoreFoundation \
        -o "$OUT" "$SRC"
    printf 'build.sh: 完成 —— %s\n' "$OUT"
    ;;
host)
    # 只在 Mac 上验证「编得过 + 服务不存在时失败得干净」。
    # 真正验收必须在设备上跑：Mac 没有 NativeAdrenoGpu 服务。
    CC_BIN=$(pick_clang)
    # 直接调 Xcode 里的 clang 时它自己找不到 macOS SDK（只有 /usr/bin/clang 的垫片会），
    # 所以显式带 -isysroot；没有 xcrun 的环境退化成系统默认（/usr/bin/clang 可用）。
    MAC_SDK=""
    if command -v xcrun >/dev/null 2>&1; then
        MAC_SDK=$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)
    fi
    printf 'build.sh: 编译 macOS 版（仅冒烟，不是验收）\n'
    if [ -n "$MAC_SDK" ] && [ -d "$MAC_SDK" ]; then
        "$CC_BIN" -std=gnu11 -O2 -g -Wall -Wextra -isysroot "$MAC_SDK" \
            -framework IOKit -framework CoreFoundation \
            -o "$OUT" "$SRC"
    else
        "$CC_BIN" -std=gnu11 -O2 -g -Wall -Wextra \
            -framework IOKit -framework CoreFoundation \
            -o "$OUT" "$SRC"
    fi
    printf 'build.sh: 完成 —— %s\n' "$OUT"
    printf 'build.sh: 运行看看失败路径：%s\n' "$OUT"
    ;;
abi-check)
    # 用内核真头文件核对记录布局。只读 UniXNU-dagu/package/Gpu，不写任何仓库文件。
    REPO=${REPO:-$(cd "$HERE/../../.." && pwd -P)}
    GPU="$REPO/package/Gpu"
    [ -f "$GPU/service/A650Abi.h" ] ||
        die "找不到 $GPU/service/A650Abi.h（REPO=$REPO）；用 REPO=/path/to/UniXNU-dagu 指定"
    CXX_BIN=${CXX:-$(command -v clang++ || true)}
    [ -n "$CXX_BIN" ] || die "找不到 clang++，用 CXX=... 指定"

    printf 'build.sh: ABI 交叉校验（真头文件 %s）\n' "$GPU/service/A650Abi.h"
    "$CXX_BIN" -std=c++17 -Wall -Wextra \
        -I"$GPU/include" -I"$GPU/service" -I"$REPO/package/common" \
        -o "$OUT_DIR/abi-crosscheck" "$ABI_CHECK_SRC"
    "$OUT_DIR/abi-crosscheck"
    ;;
esac
