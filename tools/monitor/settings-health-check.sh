#!/bin/bash
# ==============================================================================
# settings-health-check.sh — 设置面板全量接口「一键只读体检」
#
# 目标平台：iPadOS/iOS 17.7.11 (21H461)，UniXNU-dagu 方案
# 适用场景：阶段 1（设备身份/配置适配）改动前后做基线对比
#
# 特性：
#   * 全程只读：不改设备任何文件，不发 reboot/poweroff 类命令
#   * 只走串口 usb.sh（usb.procs / usb.cat）+ pymobiledevice3（lockdown / crash）
#   * 所有外部调用都有硬超时，串口命令严格串行、不并发、不阻塞
#   * 输出 Markdown 表格，可用 --out 落盘
#
# 用法：
#   ./settings-health-check.sh                    # 打印到 stdout
#   ./settings-health-check.sh --out report.md    # 同时落盘
#   ./settings-health-check.sh --gap 3 --no-crash # 采样间隔 3s，跳过 crash 统计
#   ./settings-health-check.sh --selftest         # 只做环境自检，不碰设备
#
# 环境变量：
#   USB_SH      usb.sh 路径（默认 ~/tools/lhs-tools/usb/usb.sh）
#   USB_PMD3    pymobiledevice3 路径（默认 tools/pmd3-venv/bin/pymobiledevice3）
# ==============================================================================
set -u

VERSION="1.0"
GAP=3
OUT=""
DO_CRASH=1
SELFTEST=0

while [ $# -gt 0 ]; do
  case "$1" in
    --out)      OUT="${2:-}"; shift 2 ;;
    --out=*)    OUT="${1#*=}"; shift ;;
    --gap)      GAP="${2:-3}"; shift 2 ;;
    --gap=*)    GAP="${1#*=}"; shift ;;
    --no-crash) DO_CRASH=0; shift ;;
    --selftest) SELFTEST=1; shift ;;
    -h|--help)
      sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) echo "未知参数: $1（--help 查看用法）" >&2; exit 2 ;;
  esac
done

# ----------------------------------------------------------------- 路径解析 --
USB_SH="${USB_SH:-$HOME/tools/lhs-tools/usb/usb.sh}"
PMD3="${USB_PMD3:-}"
if [ -z "$PMD3" ]; then
  for c in \
    "/Users/lihaisong/Desktop/work/unixnu/tools/pmd3-venv/bin/pymobiledevice3" \
    "$HOME/tools/pmd3-venv/bin/pymobiledevice3"; do
    [ -x "$c" ] && { PMD3="$c"; break; }
  done
fi
[ -z "$PMD3" ] && PMD3="$(command -v pymobiledevice3 2>/dev/null || true)"

TD="$(mktemp -d /tmp/shc.XXXXXX)" || { echo "无法创建临时目录" >&2; exit 1; }
cleanup() { rm -rf "$TD" 2>/dev/null; }
trap cleanup EXIT INT TERM

# ------------------------------------------------------------------- 工具函数 --
# 带硬超时执行：run_capped <秒> <输出文件> <命令...>
# 返回 0=正常，124=超时被杀，其他=命令自身退出码
run_capped() {
  local secs="$1"; shift
  local out="$1"; shift
  ( "$@" >"$out" 2>&1 ) &
  local pid=$!
  local ticks=0
  local limit=$((secs * 5))
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$ticks" -ge "$limit" ]; then
      kill -9 "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      return 124
    fi
    sleep 0.2
    ticks=$((ticks + 1))
  done
  wait "$pid" 2>/dev/null
  return $?
}

usb_ok() { [ -x "$USB_SH" ]; }

# 串口命令包装：usb_run <秒> <输出文件> <usb.sh 参数...>
usb_run() {
  local secs="$1"; shift
  local out="$1"; shift
  run_capped "$secs" "$out" "$USB_SH" "$@"
}

# ------------------------------------------------------------------ 目标清单 --
# 每行：服务名|主二进制候选1|主二进制候选2|launchd plist 名
# 说明：二进制路径仅用于 MISSING 服务的「文件缺失 vs 未拉起」判定
TARGETS='
launchd|/sbin/launchd||-
backboardd|/usr/libexec/backboardd||com.apple.backboardd.plist
SpringBoard|/System/Library/CoreServices/SpringBoard.app/SpringBoard||-
Preferences|/Applications/Preferences.app/Preferences||-
locationd|/usr/libexec/locationd||com.apple.locationd.plist
timed|/usr/libexec/timed||com.apple.timed.plist
tzlinkd|/usr/libexec/tzlinkd||com.apple.tzlinkd.plist
fairplayd|/usr/libexec/fairplayd|/usr/sbin/fairplayd|com.apple.fairplayd.A2.plist
passd|/usr/libexec/passd||com.apple.passd.plist
diskmanagementd|/usr/libexec/diskmanagementd||com.apple.diskmanagementd.plist
wifid|/usr/libexec/wifid||com.apple.wifid.plist
bluetoothd|/usr/libexec/bluetoothd||com.apple.bluetoothd.plist
tccd|/usr/libexec/tccd||com.apple.tccd.plist
powerd|/usr/libexec/powerd||com.apple.powerd.plist
thermalmonitord|/usr/libexec/thermalmonitord||com.apple.thermalmonitord.plist
configd|/usr/libexec/configd||com.apple.configd.plist
mediaremoted|/usr/libexec/mediaremoted||com.apple.mediaremoted.plist
mobiletimerd|/usr/libexec/mobiletimerd||com.apple.mobiletimerd.plist
nfcd|/usr/libexec/nfcd||com.apple.nfcd.plist
CommCenter|/System/Library/Frameworks/CoreTelephony.framework/Support/CommCenter||com.apple.CommCenter.plist
biomed|/usr/libexec/biomed||com.apple.biomed.plist
lockdownd|/usr/libexec/lockdownd||com.apple.lockdownd.plist
amfid|/usr/libexec/amfid||com.apple.amfid.plist
containermanagerd|/usr/libexec/containermanagerd||com.apple.containermanagerd.plist
usermanagerd|/usr/libexec/usermanagerd||com.apple.usermanagerd.plist
cfprefsd|/usr/sbin/cfprefsd||com.apple.cfprefsd.plist
mediaserverd|/usr/sbin/mediaserverd||com.apple.mediaserverd.plist
audiomxd|/usr/libexec/audiomxd||com.apple.audiomxd.plist
'

# ------------------------------------------------------------------ 环境自检 --
if [ "$SELFTEST" = "1" ]; then
  echo "# settings-health-check.sh 环境自检"
  echo
  echo "| 项目 | 状态 |"
  echo "| --- | --- |"
  printf '| usb.sh | %s |\n' "$( [ -x "$USB_SH" ] && echo "OK: $USB_SH" || echo "缺失: $USB_SH" )"
  printf '| pymobiledevice3 | %s |\n' "$( [ -n "$PMD3" ] && [ -x "$PMD3" ] && echo "OK: $PMD3" || echo "缺失" )"
  _lp="$(ls /dev/cu.usbmodem* 2>/dev/null | head -1)"
  printf '| 串口 | %s |\n' "$( [ -n "$_lp" ] && echo "OK: $_lp" || echo "无 /dev/cu.usbmodem*" )"
  printf '| 目标服务数 | %s |\n' "$(printf '%s\n' "$TARGETS" | grep -c '|')"
  printf '| bash | %s |\n' "$BASH_VERSION"
  exit 0
fi

if ! usb_ok; then
  echo "错误：找不到可执行的 usb.sh（$USB_SH）" >&2
  echo "提示：设置 USB_SH=/path/to/usb.sh 后重试" >&2
  exit 1
fi

if ! ls /dev/cu.usbmodem* >/dev/null 2>&1; then
  echo "错误：未发现 /dev/cu.usbmodem* 串口设备，无法体检" >&2
  exit 1
fi

START_TS="$(date '+%Y-%m-%d %H:%M:%S %Z')"

# ------------------------------------------------------------- 采样 A / B ----
usb_run 60 "$TD/procsA.txt" procs
[ "$GAP" -lt 1 ] && GAP=1
sleep "$GAP"
usb_run 60 "$TD/procsB.txt" procs

SCANNED_A="$(sed -n 's/.*scanned=\([0-9]*\).*/\1/p' "$TD/procsA.txt" | head -1)"
SCANNED_B="$(sed -n 's/.*scanned=\([0-9]*\).*/\1/p' "$TD/procsB.txt" | head -1)"
SHOWN_A="$(sed -n 's/.*shown=\([0-9]*\).*/\1/p' "$TD/procsA.txt" | head -1)"
SHOWN_B="$(sed -n 's/.*shown=\([0-9]*\).*/\1/p' "$TD/procsB.txt" | head -1)"

# 解析成 "name|cpu_ms|pid|thr" 表
parse_procs() {
  sed -n 's/.*pid=\([0-9]*\) ppid=[0-9]* status=[0-9]* thr=\([0-9]*\) cpu_ms=\([0-9]*\) name=\(.*\)$/\4|\3|\1|\2/p' "$1"
}
parse_procs "$TD/procsA.txt" > "$TD/mapA.txt"
parse_procs "$TD/procsB.txt" > "$TD/mapB.txt"

# 名称查找：设备显示名最长约 16~17 字符会被截断，
# 采用「精确优先 → 目标名以显示名开头（被截断）→ 显示名以目标名前 12 字符开头」
lookup() {          # lookup <mapfile> <target>  → "name|cpu|pid|thr" 或空
  local map="$1" tgt="$2" exact prefix12
  exact="$(grep -m1 "^${tgt}|" "$map" 2>/dev/null)"
  [ -n "$exact" ] && { printf '%s' "$exact"; return 0; }
  prefix12="${tgt:0:12}"
  while IFS='|' read -r nm cpu pid thr; do
    [ -z "$nm" ] && continue
    case "$tgt" in
      "$nm"*) printf '%s|%s|%s|%s' "$nm" "$cpu" "$pid" "$thr"; return 0 ;;
    esac
    case "$nm" in
      "$prefix12"*) printf '%s|%s|%s|%s' "$nm" "$cpu" "$pid" "$thr"; return 0 ;;
    esac
  done < "$map"
  return 1
}

# 目标不在 top-N 列表里 → 定向单查（shown=0 才能确证未运行）
targeted_check() {  # targeted_check <target> <outfile> → 回显 "shown|name|cpu|pid|thr"
  local tgt="$1" out="$2"
  usb_run 45 "$out" procs "$tgt" >/dev/null 2>&1
  local shown nm cpu pid thr
  shown="$(sed -n 's/.*shown=\([0-9]*\).*/\1/p' "$out" | head -1)"
  local line
  line="$(sed -n 's/.*pid=\([0-9]*\) ppid=[0-9]* status=[0-9]* thr=\([0-9]*\) cpu_ms=\([0-9]*\) name=\(.*\)$/\4|\3|\1|\2/p' "$out" | head -1)"
  if [ -n "$line" ]; then
    printf '%s|%s' "${shown:-1}" "$line"
  else
    printf '%s||' "${shown:-0}"
  fi
}

# --------------------------------------------------------------- usb.cat 探测 --
# cat_probe <path> → "EXIST|SIZE" / "MISSING" / "ERR"
cat_probe() {
  local path="$1" out="$TD/cat.txt" line
  usb_run 25 "$out" cat "$path" 8 >/dev/null 2>&1
  line="$(grep -m1 'CAT: path=' "$out" 2>/dev/null)"
  [ -z "$line" ] && { echo "ERR|0"; return; }
  case "$line" in
    *"errno=ENOENT"*) echo "MISSING|0" ;;
    *"rc=0"*)
      local sz
      sz="$(printf '%s' "$line" | sed -n 's/.*size=\([0-9]*\).*/\1/p')"
      echo "EXIST|${sz:-0}" ;;
    *) echo "ERR|0" ;;
  esac
}

# ------------------------------------------------------------------ 报告开始 --
{
echo "# 设置面板健康体检 —— 阶段 1 前基线"
echo
echo "- 采集时间：\`$START_TS\`"
echo "- 采样间隔：${GAP}s（双采样判定 ALIVE / PARKED）"
echo "- 工具版本：settings-health-check.sh v$VERSION"
echo "- 串口：\`$(ls /dev/cu.usbmodem* 2>/dev/null | head -1)\`"
echo
} > "$TD/report.md"

# ---- 设备身份（lockdown） ----
IDENT_OK=0
if [ -n "$PMD3" ] && [ -x "$PMD3" ]; then
  ( cd "$TD" && run_capped 45 "$TD/lockdown.txt" "$PMD3" lockdown info )
  [ -s "$TD/lockdown.txt" ] && IDENT_OK=1
fi

get_kv() {  # get_kv <file> <key>
  sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$1" 2>/dev/null | head -1
}

if [ "$IDENT_OK" = "1" ]; then
  PT="$(get_kv "$TD/lockdown.txt" ProductType)"
  DC="$(get_kv "$TD/lockdown.txt" DeviceClass)"
  PV="$(get_kv "$TD/lockdown.txt" ProductVersion)"
  BV="$(get_kv "$TD/lockdown.txt" BuildVersion)"
  UDID="$(get_kv "$TD/lockdown.txt" UniqueDeviceID)"
else
  PT="?"; DC="?"; PV="?"; BV="?"; UDID="?"
fi

{
echo "## 1. 设备身份（lockdown）"
echo
if [ "$IDENT_OK" = "1" ]; then
  echo "| 字段 | 值 |"
  echo "| --- | --- |"
  printf '| ProductType | `%s` |\n' "${PT:-?}"
  printf '| DeviceClass | `%s` |\n' "${DC:-?}"
  printf '| ProductVersion | `%s` |\n' "${PV:-?}"
  printf '| BuildVersion | `%s` |\n' "${BV:-?}"
  printf '| UniqueDeviceID | `%s` |\n' "${UDID:-?}"
else
  echo "> ⚠️ lockdown info 采集失败（pymobiledevice3 缺失或设备未配对），身份字段不可用。"
fi
echo
} >> "$TD/report.md"

# ---- 进程双采样表 ----
{
echo "## 2. 设置相关核心守护进程双采样"
echo
echo "设备进程表：扫描 \`scanned=${SCANNED_A:-?}\`，本次显示 \`shown=${SHOWN_A:-?}\`（top-N 截断，故缺失需定向复查）。"
echo
echo "| # | 服务 | PID | 线程 | cpu_ms(A) | cpu_ms(B) | Δcpu_ms | 状态 | 备注 |"
echo "| --- | --- | --- | --- | --- | --- | --- | --- | --- |"
} >> "$TD/report.md"

IDX=0
N_ALIVE=0; N_PARKED=0; N_MISSING=0
MISSING_LIST=""
: > "$TD/rows.txt"

while IFS='|' read -r name bin1 bin2 plist; do
  [ -z "${name:-}" ] && continue
  IDX=$((IDX + 1))

  A="$(lookup "$TD/mapA.txt" "$name")"
  B="$(lookup "$TD/mapB.txt" "$name")"

  # 两次全量都没有 → 定向单查确证（排除 top-N 截断）
  if [ -z "$A" ] && [ -z "$B" ]; then
    R="$(targeted_check "$name" "$TD/t.txt")"
    tshown="$(printf '%s' "$R" | cut -d'|' -f1)"
    body="$(printf '%s' "$R" | cut -d'|' -f2-)"
    # body 形如 name|cpu|pid|thr；必须 pid 段非空才算真实命中，否则一律归 MISSING
    tpid="$(printf '%s' "$body" | cut -d'|' -f3)"
    if [ -n "$body" ] && [ -n "$tpid" ]; then
      A="$body"; B="$body"
    else
      A=""; B=""
    fi
  fi

  if [ -z "$A" ] && [ -z "$B" ]; then
    STATUS="MISSING"; N_MISSING=$((N_MISSING + 1))
    MISSING_LIST="$MISSING_LIST$name|$bin1|$bin2|$plist
"
    printf '| %d | `%s` | - | - | - | - | - | **MISSING** | 定向查询 shown=0 |\n' "$IDX" "$name" >> "$TD/report.md"
    printf '%s\tMISSING\t-\t-\t-\n' "$name" >> "$TD/rows.txt"
    continue
  fi

  # 取两侧数据
  pidA="$(printf '%s' "$A" | cut -d'|' -f3)"; cpuA="$(printf '%s' "$A" | cut -d'|' -f2)"
  thrA="$(printf '%s' "$A" | cut -d'|' -f4)"
  cpuB="$(printf '%s' "$B" | cut -d'|' -f2)"
  pidB="$(printf '%s' "$B" | cut -d'|' -f3)"
  [ -z "${cpuA:-}" ] && cpuA=0
  [ -z "${cpuB:-}" ] && cpuB="$cpuA"

  DELTA=$((cpuB - cpuA))
  if [ "$DELTA" -gt 0 ]; then
    STATUS="ALIVE"; N_ALIVE=$((N_ALIVE + 1)); NOTE="cpu 增长中"
    if [ "$pidA" != "$pidB" ] && [ -n "$pidB" ]; then NOTE="cpu 增长中（PID 变更 → 重启过）"; fi
  else
    STATUS="PARKED"; N_PARKED=$((N_PARKED + 1)); NOTE="cpu_ms 不变（未排到/真空闲）"
  fi

  printf '| %d | `%s` | %s | %s | %s | %s | %+d | %s | %s |\n' \
    "$IDX" "$name" "${pidA:--}" "${thrA:--}" "$cpuA" "$cpuB" "$DELTA" "$STATUS" "$NOTE" >> "$TD/report.md"
  printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$STATUS" "$cpuA" "$cpuB" "$DELTA" >> "$TD/rows.txt"
done <<EOF
$TARGETS
EOF

# ---- MISSING 服务文件存在性抽查 ----
{
echo
echo "## 3. MISSING 服务「文件缺失 vs 未拉起」判定"
echo
echo "> 经 \`usb.cat\` 直接读设备文件：\`rc=0 errno=ok\` = 文件存在；\`errno=ENOENT\` = 文件不存在。"
echo
} >> "$TD/report.md"

if [ "$N_MISSING" -eq 0 ]; then
  echo "✅ 无 MISSING 服务。" >> "$TD/report.md"
else
  {
  echo "| 服务 | 二进制探测 | 二进制大小 | LaunchDaemon plist | 判定 |"
  echo "| --- | --- | --- | --- | --- |"
  } >> "$TD/report.md"

  printf '%s' "$MISSING_LIST" | while IFS='|' read -r name bin1 bin2 plist; do
    [ -z "$name" ] && continue
    bpath="-"; bres="未测"; bsize="-"
    for cand in "$bin1" "$bin2"; do
      [ -z "$cand" ] && continue
      r="$(cat_probe "$cand")"
      if [ "${r%%|*}" = "EXIST" ]; then
        bpath="$cand"; bres="EXIST"; bsize="${r##*|}"; break
      elif [ "${r%%|*}" = "MISSING" ]; then
        bpath="$cand"; bres="ENOENT"
      fi
    done

    pres="-"
    if [ "$plist" != "-" ] && [ -n "$plist" ]; then
      pr="$(cat_probe "/System/Library/LaunchDaemons/$plist")"
      case "${pr%%|*}" in
        EXIST)   pres="EXIST(${pr##*|})" ;;
        MISSING) pres="ENOENT" ;;
        *)       pres="未测" ;;
      esac
    fi

    if [ "$bres" = "EXIST" ] && [ "$pres" != "ENOENT" ]; then
      VERDICT="**未拉起/被节流**（文件齐全）"
    elif [ "$bres" = "ENOENT" ] && [ "$pres" = "ENOENT" ]; then
      VERDICT="磁盘均无此文件（可能本平台不提供该服务 / 仅在 dyld 共享缓存内）"
    elif [ "$bres" = "ENOENT" ]; then
      VERDICT="二进制不在磁盘（plist 在；iOS 17 许多二进制仅在 dyld 共享缓存内 → 需核实归属）"
    elif [ "$bres" = "EXIST" ] && [ "$pres" = "ENOENT" ]; then
      VERDICT="plist 缺失（二进制在 → launchd 不会拉起）"
    else
      VERDICT="待人工确认"
    fi

    printf '| `%s` | `%s` | %s | %s | %s |\n' "$name" "$bpath" "$bsize" "$pres" "$VERDICT" >> "$TD/report.md"
  done
fi

# ---- 崩溃统计 ----
if [ "$DO_CRASH" = "1" ]; then
  CRASH_OK=0
  if [ -n "$PMD3" ] && [ -x "$PMD3" ]; then
    ( cd "$TD" && run_capped 120 "$TD/crash.txt" "$PMD3" crash ls )
    [ -s "$TD/crash.txt" ] && CRASH_OK=1
  fi

  {
  echo
  echo "## 4. 关键服务崩溃 / hang 统计"
  echo
  } >> "$TD/report.md"

  if [ "$CRASH_OK" = "1" ]; then
    TOTAL_C="$(grep -c '^/' "$TD/crash.txt" 2>/dev/null)"
    [ -z "$TOTAL_C" ] && TOTAL_C=0
    {
    echo "设备 crash 仓库共 \`$TOTAL_C\` 条记录。"
    echo
    echo "| 服务 | crash(.ips) | stacks/hang | 最新时间戳 |"
    echo "| --- | --- | --- | --- |"
    } >> "$TD/report.md"

    for svc in Preferences locationd timed fairplayd tzlinkd SpringBoard backboardd; do
      c1="$(grep -c -i "^/$svc-" "$TD/crash.txt" 2>/dev/null)"
      c2="$(grep -c -i "^/stacks+$svc-" "$TD/crash.txt" 2>/dev/null)"
      [ -z "$c1" ] && c1=0
      [ -z "$c2" ] && c2=0
      latest="$(grep -i -E "^/(stacks\+)?$svc-" "$TD/crash.txt" 2>/dev/null \
                | sed -n 's#.*/\([^/]*\)$#\1#p' | tail -1)"
      ts="$(printf '%s' "$latest" | grep -o -E '[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}' | head -1)"
      [ -z "$ts" ] && ts="-"
      printf '| `%s` | %s | %s | %s |\n' "$svc" "$c1" "$c2" "$ts" >> "$TD/report.md"
    done

    # 设备时钟异常提示（crash 文件名带 1969 即为 RTC 未设置）
    BADCLOCK="$(grep -c -E '/[^/]*-1969-' "$TD/crash.txt" 2>/dev/null)"
    if [ -n "$BADCLOCK" ] && [ "$BADCLOCK" -gt 0 ]; then
      {
      echo
      echo "> ⚠️ **设备时钟异常**：$BADCLOCK 条 crash 文件名带 \`1969-\` 前缀，说明 RTC/系统时间停留在 epoch 附近，"
      echo "> 即 \`timed\` 未能同步时间、\`tzlinkd\` 未建立时区。这会连带影响证书校验、TLS、FairPlay、日志时间线。"
      } >> "$TD/report.md"
    fi
  else
    echo "> ⚠️ crash 采集失败（pymobiledevice3 缺失或超时）。" >> "$TD/report.md"
  fi
fi

# ---- 汇总 ----
{
echo
echo "## 5. 汇总"
echo
echo "| 状态 | 数量 | 含义 |"
echo "| --- | --- | --- |"
printf '| ALIVE | %d | 进程在跑且 %ss 内 cpu_ms 增长 |\n' "$N_ALIVE" "$GAP"
printf '| PARKED | %d | 进程在跑但 cpu_ms 不变（可能空闲/被节流） |\n' "$N_PARKED"
printf '| MISSING | %d | 定向查询 shown=0，进程不存在 |\n' "$N_MISSING"
printf '| **合计** | **%d** | 检测目标总数 |\n' "$IDX"
echo
echo "### 图例"
echo
echo "- \`ALIVE(active)\`：两次采样 cpu_ms 增长 → 调度器正常派活"
echo "- \`PARKED(cpu_ms不变)\`：进程存在但窗口内无 CPU 增长；需结合业务判断是「真空闲」还是「被节流/卡死」"
echo "- \`MISSING(shown=0)\`：定向 \`usb.procs <name>\` 返回 shown=0 → 进程未创建"
echo "- **注意**：全量 \`procs\` 有 top-N 截断（shown≪scanned），故凡全量未命中者均已做定向单查，避免把「截断」误判为「缺失」"
} >> "$TD/report.md"

# ---- 输出 ----
cat "$TD/report.md"
if [ -n "$OUT" ]; then
  cp "$TD/report.md" "$OUT" && echo "" && echo "✅ 报告已写入：$OUT" >&2
fi
