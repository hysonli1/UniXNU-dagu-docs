#!/bin/sh
# 在主机上跑 package/BootLog.cpp 的**真实代码**（只把 2 行 ARM 计数器 asm 换成主机计数器、
# 去掉 weak_import 属性），用来验证三件最容易写错的事：流式环的绕回、块内零填充、跨重启续写。
#
# 用法：sh run.sh                     （默认取仓库里的 package/BootLog.cpp）
#       BOOTLOG=/path/to/BootLog.cpp sh run.sh
#
# 要求：clang++（C++17）。不联网、不碰 out/、不改仓库内任何文件（全部在 mktemp 目录里）。
set -e
here=$(cd "$(dirname "$0")" && pwd)
bootlog=${BOOTLOG:-$here/../../../../../package/BootLog.cpp}
[ -f "$bootlog" ] || { echo "找不到 $bootlog" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/stub/kern" "$tmp/stub/pexpert"
: > "$tmp/stub/kern/startup.h"
: > "$tmp/stub/kern/thread.h"
: > "$tmp/stub/kern/clock.h"
printf '#pragma once\nunsigned PE_parse_boot_argn(const char *s, void *p, unsigned n);\n' > "$tmp/stub/pexpert/pexpert.h"
cat > "$tmp/stub/prelude.h" <<'EOF'
#pragma once
#include <stdint.h>
#include <stddef.h>
#ifndef __printflike
#define __printflike(a, b) __attribute__((format(printf, a, b)))
#endif
typedef unsigned long vm_size_t;
typedef int wait_result_t;
#define KERN_SUCCESS 0
struct thread;
extern "C" {
struct thread *current_thread(void);
unsigned PE_parse_boot_argn(const char *s, void *p, unsigned n);
}
EOF

# 1) 去掉 weak_import（主机上这些符号是强定义，留着只会让 &func 恒真的告警变成噪声）
# 2) 两处 mrs 计数器换掉，其余一行不改
sed -e 's/ __attribute__((weak_import))//g' \
    -e 's|  __asm__ volatile("mrs %0, cntpct_el0" : "=r"(t));|  t = (uint64_t)host_counter();|' \
    -e 's|  __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(f));|  f = 1000000;|' \
    -e 's|static uint64_t log_ticks(void) {|static uint64_t host_counter(void);\nstatic uint64_t log_ticks(void) {|' \
    "$bootlog" > "$tmp/BootLog_under_test.cpp"

cp "$here/test.cpp" "$tmp/test.cpp"
cd "$tmp"
clang++ -std=c++17 -O1 -I. -Istub -include stub/prelude.h -o t test.cpp 2>&1 | grep -v "pointer-bool-conversion\|prefix with the address-of\|^ *[0-9]* |\|^ *|\|^ *\^\|warning: address of function\|warnings\? generated" || true
./t
