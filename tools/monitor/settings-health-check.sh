#!/bin/bash
# ==============================================================================
# settings-health-check.sh — 设置面板全量接口「一键只读体检」
#
# 目标平台：iPadOS/iOS 17.7.11 (21H461)，UniXNU-dagu 方案
# 适用场景：阶段 1（设备身份/配置适配）改动前后做基线对比
#
# 特性：
#   * 全程只读：不改设备任何文件，不发 reboot/poweroff 类命令
#   * 进程表优先走 pymobiledevice3 全量表（processes ps / pgrep，走 usbmux、不占串口）
#       - 修复 v1.0 只扫 CDC usb.procs 前 ~200 个进程槽、导致高 PID 进程
#         （SpringBoard=2158 / Preferences=2171 / PosterBoard / CollectionsPoster）
#         被误判 MISSING 的假阴性问题
#       - usbmux 不可用时自动降级回 CDC usb.procs，并在报告中显式标注
#         source=cdc-truncated（此时高 PID 进程可能不可见，结论仅供参考）
#   * lockdown info 严格区分 stdout/stderr（v1.0 把 Rich 错误面板当数据，
#     导致 5 个身份字段全变 `?`），并做 JSON 校验 + 一次重试 + python3/正则双解析
#   * 所有外部调用都用 `perl -e 'alarm N; exec @ARGV'` 硬超时：
#     exec 直接替换进程，超时即 SIGALRM 终止，不留孤儿/不残留半包
#   * 串口严格串行：跨进程 mkdir 互斥锁，绝不并发打开 /dev/cu.usbmodem*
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

VERSION="1.1"
GAP=3
OUT=""
DO_CRASH=1
SELFTEST=0

# 硬超时预算（秒）：perl alarm 兜底一切外部调用
T_IDENT=30
T_PS=30
T_PGREP=15
T_CDC=30
T_CAT=20
T_CRASH=60

while [ $# -gt 0 ]; do
  case "$1" in
    --out)      OUT="${2:-}"; shift 2 ;;
    --out=*)    OUT="${1#*=}"; shift ;;
    --gap)      GAP="${2:-3}"; shift 2 ;;
    --gap=*)    GAP="${1#*=}"; shift ;;
    --no-crash) DO_CRASH=0; shift ;;
    --selftest) SELFTEST=1; shift ;;
    -h|--help)
      sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) echo "未知参数: $1（--help 查看用法）" >&2; exit 2 ;;
  esac
done

case "$GAP" in ''|*[!0-9]*) GAP=3 ;; esac
[ "$GAP" -lt 1 ] && GAP=1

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

have_py3() { command -v python3 >/dev/null 2>&1; }

# --------------------------------------------------------- 串口互斥锁（串行） --
# 目的：本工具可能被并发调用（人工 + 脚本），CDC 串口绝不能被两路同时打开。
LOCKDIR="${TMPDIR:-/tmp}/shc-usb.lock.d"
LOCK_HELD=0
_lock_mtime() { stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null || echo 0; }
usb_lock() {
  local waited=0 age now
  while ! mkdir "$LOCKDIR" 2>/dev/null; do
    if [ -d "$LOCKDIR" ]; then
      now="$(date +%s)"
      age=$(( now - $(_lock_mtime "$LOCKDIR") ))
      if [ "$age" -gt 180 ]; then rmdir "$LOCKDIR" 2>/dev/null; continue; fi
    fi
    [ "$waited" -ge 300 ] && return 1     # 最长排队 30s（0.1s × 300）
    sleep 0.1
    waited=$((waited + 1))
  done
  LOCK_HELD=1
  return 0
}
usb_unlock() {
  if [ "$LOCK_HELD" = "1" ]; then
    rmdir "$LOCKDIR" 2>/dev/null
    LOCK_HELD=0
  fi
}

cleanup() { usb_unlock; rm -rf "$TD" 2>/dev/null; }
trap cleanup EXIT INT TERM

# ------------------------------------------------------------------- 工具函数 --
# 硬超时执行：run_hard <秒> <stdout文件> <stderr文件> <命令...>
# 返回 0=正常，124=被 alarm 杀掉（超时），其他=命令自身退出码。
# 注意：perl exec 后 alarm 计时器随进程映像保留，超时即 SIGALRM 终止目标进程本身。
run_hard() {
  local secs="$1"; shift
  local out="$1"; shift
  local errf="$1"; shift
  perl -e 'alarm shift; exec @ARGV' "$secs" "$@" >"$out" 2>"$errf"
  local rc=$?
  # 128+N（如 142=128+14 SIGALRM）一律归一成 124
  [ "$rc" -ge 128 ] && return 124
  return "$rc"
}

usb_ok() { [ -x "$USB_SH" ]; }

# 串口命令包装：usb_run <秒> <输出文件> <usb.sh 参数...>
# stdout 落 <输出文件>，stderr 落 <输出文件>.err；全程持锁 → 与其它 usb_run 串行。
usb_run() {
  local secs="$1"; shift
  local out="$1"; shift
  if ! usb_lock; then : > "$out"; return 124; fi
  run_hard "$secs" "$out" "$out.err" "$USB_SH" "$@"
  local rc=$?
  usb_unlock
  return "$rc"
}

# pmd3 命令包装：走 usbmux，不占串口，但仍用 perl alarm 硬超时
pmd3_run() {
  local secs="$1"; shift
  local out="$1"; shift
  run_hard "$secs" "$out" "$out.err" "$PMD3" "$@"
}

# ------------------------------------------------------------- JSON 取值工具 --
# json_get <文件> <键> → 字符串（空=取不到）
# 只接受 stdout 里的 JSON：先 python3 严格解析（容忍前后夹杂提示行），
# 解析失败再退回「去 ANSI/去换行 + 正则」宽松解析。
json_get() {
  local f="$1" k="$2" v=""
  [ -s "$f" ] || { printf ''; return 1; }
  if have_py3; then
    v="$(python3 - "$f" "$k" <<'PY' 2>/dev/null
import json, sys
try:
    txt = open(sys.argv[1], 'r', encoding='utf-8', errors='replace').read()
except Exception:
    print('')
    raise SystemExit
i, j = txt.find('{'), txt.rfind('}')
if i < 0 or j <= i:
    print('')
    raise SystemExit
try:
    d = json.loads(txt[i:j+1])
except Exception:
    print('')
    raise SystemExit
v = d.get(sys.argv[2], '') if isinstance(d, dict) else ''
if isinstance(v, bool):
    print('true' if v else 'false')
elif isinstance(v, (dict, list)):
    print(json.dumps(v, ensure_ascii=False))
elif v is None:
    print('')
else:
    print(v)
PY
)"
  fi
  if [ -z "$v" ]; then
    v="$(perl -pe 's/\e\[[0-9;]*[A-Za-z]//g' "$f" 2>/dev/null | tr -d '\r' | tr '\n' ' ' \
         | sed -n "s/.*\"$k\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -1)"
  fi
  printf '%s' "$v"
  [ -n "$v" ]
}

# ps_map_from_json <文件> → 每行 "pid|ProcessName"（全量，不去重）
ps_map_from_json() {
  local f="$1" out=""
  [ -s "$f" ] || return 1
  if have_py3; then
    out="$(python3 - "$f" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1], 'r', encoding='utf-8', errors='replace'))
except Exception:
    raise SystemExit
if not isinstance(d, dict):
    raise SystemExit
for pid, info in d.items():
    nm = ''
    if isinstance(info, dict):
        nm = str(info.get('ProcessName', ''))
    print('%s|%s' % (pid, nm))
PY
)"
  fi
  if [ -n "$out" ]; then
    printf '%s\n' "$out"
    return 0
  fi
  # 回退：正则配对（"PID": { 之后的 "ProcessName": "name"）
  awk '
    /^[[:space:]]*"[0-9]+"[[:space:]]*:[[:space:]]*\{/ {
      line=$0; sub(/^[[:space:]]*"/,"",line); sub(/".*/,"",line); pid=line; next
    }
    /"ProcessName"[[:space:]]*:/ && pid != "" {
      n=$0; sub(/.*"ProcessName"[[:space:]]*:[[:space:]]*"/,"",n); sub(/".*/,"",n);
      print pid "|" n; pid=""; next
    }
  ' "$f"
}

# pids_in_map <map文件> <进程名> → 逗号分隔 PID 列表（无=空）
pids_in_map() {
  local map="$1" tgt="$2"
  awk -F'|' -v n="$tgt" '$2 == n { print $1 }' "$map" 2>/dev/null \
    | sort -n | paste -sd, -
}

# pgrep_exact <进程名> → 逗号分隔 PID（精确全名匹配；pmd3 pgrep 是子串匹配）
pgrep_exact() {
  local name="$1" out="$TD/pgrep.json" res=""
  pmd3_run "$T_PGREP" "$out" processes pgrep "$name" 2>/dev/null
  [ -s "$out" ] || { printf ''; return 1; }
  if have_py3; then
    res="$(python3 - "$out" "$name" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1], 'r', encoding='utf-8', errors='replace'))
except Exception:
    raise SystemExit
if not isinstance(d, list):
    raise SystemExit
pids = []
for x in d:
    if isinstance(x, dict) and str(x.get('name')) == sys.argv[2]:
        pids.append(str(x.get('pid')))
try:
    pids.sort(key=int)
except Exception:
    pass
print(','.join(pids))
PY
)"
  fi
  if [ -z "$res" ]; then
    res="$(awk -v n="$name" '
      /"name"[[:space:]]*:[[:space:]]*"/ {
        v=$0; sub(/.*"name"[[:space:]]*:[[:space:]]*"/,"",v); sub(/".*/,"",v);
        if (v == n) want=1; next
      }
      /"pid"[[:space:]]*:[[:space:]]*"/ {
        if (want) { p=$0; sub(/.*"pid"[[:space:]]*:[[:space:]]*"/,"",p); sub(/".*/,"",p); print p; want=0 }
      }' "$out" | paste -sd, -)"
  fi
  printf '%s' "$res"
  [ -n "$res" ]
}

# ------------------------------------------------------------------ 目标清单 --
# 每行：服务名|主二进制候选1|主二进制候选2|launchd plist 名
# 说明：二进制路径仅用于 MISSING 服务的「文件缺失 vs 未拉起」判定
# 28 个核心守护/系统进程 + PosterBoard / CollectionsPoster（设置壁纸相关，按需常驻）
TARGETS='
launchd|/sbin/launchd||-
backboardd|/usr/libexec/backboardd||com.apple.backboardd.plist
SpringBoard|/System/Library/CoreServices/SpringBoard.app/SpringBoard||-
Preferences|/Applications/Preferences.app/Preferences||-
PosterBoard|/System/Library/PrivateFrameworks/PosterBoard.framework/PosterBoard||-
CollectionsPoster|/System/Library/ExtensionKit/Extensions/CollectionsPoster.appex/CollectionsPoster||-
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

# 按需启动的 App：全量进程表里不存在 ≠ 缺失（打开「设置」即拉起）
APP_TARGETS=" Preferences "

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
  printf '| 硬超时 | %s |\n' "$(perl -e 'print "perl alarm 可用"' 2>/dev/null || echo 'perl 缺失')"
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

# ---- 1) 设备身份（lockdown）：stdout 单独采集 + JSON 校验 + 一次重试 ----
IDENT_OK=0
IDENT_ERR=""
PT=""; DC=""; PV=""; BV=""; UDID=""; HM=""
if [ -n "$PMD3" ] && [ -x "$PMD3" ]; then
  pmd3_run "$T_IDENT" "$TD/lockdown.json" lockdown info
  PT="$(json_get "$TD/lockdown.json" ProductType || true)"
  if [ -z "$PT" ]; then
    sleep 1
    pmd3_run "$T_IDENT" "$TD/lockdown.json" lockdown info
    PT="$(json_get "$TD/lockdown.json" ProductType || true)"
  fi
  if [ -n "$PT" ]; then
    IDENT_OK=1
    DC="$(json_get "$TD/lockdown.json" DeviceClass || true)"
    PV="$(json_get "$TD/lockdown.json" ProductVersion || true)"
    BV="$(json_get "$TD/lockdown.json" BuildVersion || true)"
    HM="$(json_get "$TD/lockdown.json" HardwareModel || true)"
    UDID="$(json_get "$TD/lockdown.json" UniqueDeviceID || true)"
  else
    IDENT_ERR="$(head -3 "$TD/lockdown.json.err" 2>/dev/null | tr '\n' ' ' | tr -s ' ')"
    [ -z "$IDENT_ERR" ] && IDENT_ERR="lockdown info 未返回可解析的 JSON（stdout $(wc -c < "$TD/lockdown.json" 2>/dev/null | tr -d ' ') 字节）"
  fi
else
  IDENT_ERR="pymobiledevice3 未找到/不可执行"
fi

# ---- 2) 进程表采集：优先 usbmux 全量表，失败降级 CDC ----
USBMUX_OK=0
PROCS_SRC="none"
PS_N=0
SCANNED_A=""; SCANNED_B=""; SHOWN_A=""; SHOWN_B=""

if [ -n "$PMD3" ] && [ -x "$PMD3" ]; then
  pmd3_run "$T_PS" "$TD/psA.json" processes ps
  ps_map_from_json "$TD/psA.json" > "$TD/psA.map" 2>/dev/null
  if [ -s "$TD/psA.map" ]; then
    sleep "$GAP"
    pmd3_run "$T_PS" "$TD/psB.json" processes ps
    ps_map_from_json "$TD/psB.json" > "$TD/psB.map" 2>/dev/null
    if [ -s "$TD/psB.map" ]; then
      USBMUX_OK=1
      PROCS_SRC="usbmux-full"
      PS_N="$(wc -l < "$TD/psA.map" | tr -d ' ')"
    fi
  fi
fi

# CDC 进程表：usbmux 模式下仅作 cpu_ms 增量判活的补充；降级模式则是主数据源
usb_run "$T_CDC" "$TD/procsA.txt" procs
sleep "$GAP"
usb_run "$T_CDC" "$TD/procsB.txt" procs

SCANNED_A="$(sed -n 's/.*scanned=\([0-9]*\).*/\1/p' "$TD/procsA.txt" | head -1)"
SCANNED_B="$(sed -n 's/.*scanned=\([0-9]*\).*/\1/p' "$TD/procsB.txt" | head -1)"
SHOWN_A="$(sed -n 's/.*shown=\([0-9]*\).*/\1/p' "$TD/procsA.txt" | head -1)"
SHOWN_B="$(sed -n 's/.*shown=\([0-9]*\).*/\1/p' "$TD/procsB.txt" | head -1)"

# 解析成 "name|cpu_ms|pid|thr" 表
parse_procs() {
  sed -n 's/.*pid=\([0-9]*\) ppid=[0-9]* status=[0-9]* thr=\([0-9]*\) cpu_ms=\([0-9]*\) name=\(.*\)$/\4|\3|\1|\2/p' "$1"
}
parse_procs "$TD/procsA.txt" > "$TD/cdcA.map"
parse_procs "$TD/procsB.txt" > "$TD/cdcB.map"

if [ "$USBMUX_OK" != "1" ]; then
  PROCS_SRC="cdc-truncated"
fi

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

# cdc_field <map> <目标> <字段号:2=cpu 3=pid 4=thr> → 值或空
cdc_field() {
  local m
  m="$(lookup "$1" "$2")" || { printf ''; return 1; }
  [ -z "$m" ] && { printf ''; return 1; }
  printf '%s' "$m" | cut -d'|' -f"$3"
}

# 目标不在 top-N 列表里 → 定向单查（降级模式下使用；受截断限制，shown=0 仅是弱证据）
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
  usb_run "$T_CAT" "$out" cat "$path" 8 >/dev/null 2>&1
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
echo "- 采样间隔：${GAP}s（双采样判定 ALIVE / PARKED / UNSTABLE）"
echo "- 工具版本：settings-health-check.sh v$VERSION"
echo "- 串口：\`$(ls /dev/cu.usbmodem* 2>/dev/null | head -1)\`"
echo "- 进程表数据源：\`source=${PROCS_SRC}\`"
echo
} > "$TD/report.md"

# ---- 设备身份（lockdown） ----
{
echo "## 1. 设备身份（lockdown）"
echo
if [ "$IDENT_OK" = "1" ]; then
  echo "| 字段 | 值 |"
  echo "| --- | --- |"
  printf '| ProductType | `%s` |\n' "${PT:--}"
  printf '| DeviceClass | `%s` |\n' "${DC:--}"
  printf '| ProductVersion | `%s` |\n' "${PV:--}"
  printf '| BuildVersion | `%s` |\n' "${BV:--}"
  printf '| HardwareModel | `%s` |\n' "${HM:--}"
  printf '| UniqueDeviceID | `%s` |\n' "${UDID:--}"
else
  echo "> ⚠️ lockdown info 采集失败（pymobiledevice3 缺失、设备未配对或 usbmux 不可用）。"
  echo "> 原因：\`${IDENT_ERR}\`"
  echo "> 说明：v1.0 会把 stderr 错误面板当数据、把字段显示成 \`?\`；v1.1 明确区分 stdout/stderr，失败时直接报错而不伪造 \`?\`。"
fi
echo
} >> "$TD/report.md"

# ---- 进程双采样表 ----
{
echo "## 2. 设置相关核心守护进程双采样"
echo
if [ "$USBMUX_OK" = "1" ]; then
  echo "设备进程表：\`source=usbmux-full\`（\`pymobiledevice3 processes ps\` 全量 \`${PS_N}\` 条，**无 top-N 截断**）。"
  echo
  echo "> \`cpu_ms\` 列来自 CDC \`usb.procs\`（仅前 ~${SCANNED_A:-200} 个进程槽，高 PID 进程如 SpringBoard/Preferences/PosterBoard 天然不在其中 → 显示 \`-\`）。"
  echo "> 判活以两次全量采样为准：PID 集合稳定 = 进程在跑；PID 变化 = 重启/崩溃循环。"
else
  echo "设备进程表：\`source=cdc-truncated\`（CDC \`usb.procs\` scanned=${SCANNED_A:-?} shown=${SHOWN_A:-?}，**高 PID 进程可能不可见**，结论仅供参考）。"
  echo
  echo "> ⚠️ usbmux 不可用（pymobiledevice3 缺失或设备未配对），已降级为 CDC 采样；MISSING 结论受 top-N 截断影响。"
fi
echo
echo "| # | 服务 | PID | 线程 | cpu_ms(A) | cpu_ms(B) | Δcpu_ms | 状态 | 备注 |"
echo "| --- | --- | --- | --- | --- | --- | --- | --- | --- |"
} >> "$TD/report.md"

IDX=0
N_ALIVE=0; N_PARKED=0; N_UNSTABLE=0; N_MISSING=0; N_NOTRUN=0
MISSING_LIST=""
: > "$TD/rows.txt"

while IFS='|' read -r name bin1 bin2 plist; do
  [ -z "${name:-}" ] && continue
  IDX=$((IDX + 1))

  pidshow="-"; thrshow="-"; cpuAs="-"; cpuBs="-"; deltashow="-"
  STATUS=""; NOTE=""

  if [ "$USBMUX_OK" = "1" ]; then
    # ---------- usbmux 全量表模式（主路径，无截断）----------
    pA="$(pids_in_map "$TD/psA.map" "$name")"
    pB="$(pids_in_map "$TD/psB.map" "$name")"
    cA="$(cdc_field "$TD/cdcA.map" "$name" 2 || true)"
    cB="$(cdc_field "$TD/cdcB.map" "$name" 2 || true)"
    tA="$(cdc_field "$TD/cdcA.map" "$name" 4 || true)"
    [ -n "$cA" ] && cpuAs="$cA"
    [ -n "$cB" ] && cpuBs="$cB"
    [ -n "$tA" ] && thrshow="$tA"

    if [ -n "$pA" ] && [ -n "$pB" ] && [ "$pA" = "$pB" ]; then
      pidshow="$pA"
      if [ "$cpuAs" != "-" ] && [ "$cpuBs" != "-" ]; then
        DELTA=$((cpuBs - cpuAs))
        deltashow="$(printf '%+d' "$DELTA")"
        if [ "$DELTA" -gt 0 ]; then
          STATUS="ALIVE"; N_ALIVE=$((N_ALIVE + 1)); NOTE="PID 稳定 + cpu_ms 增长"
        else
          STATUS="PARKED"; N_PARKED=$((N_PARKED + 1)); NOTE="PID 稳定但窗口内 cpu_ms 不变（空闲/被节流）"
        fi
      else
        STATUS="ALIVE"; N_ALIVE=$((N_ALIVE + 1)); NOTE="两次全量采样 PID 稳定（usbmux 表不含 cpu_ms）"
      fi
    elif [ -n "$pA" ] || [ -n "$pB" ]; then
      STATUS="UNSTABLE"; N_UNSTABLE=$((N_UNSTABLE + 1))
      pidshow="${pA:--}/${pB:--}"
      NOTE="采样 A/B 间 PID 变化：A=${pA:--} B=${pB:--}（重启/崩溃循环）"
    else
      # 两次全量 + 第三次 pgrep 精确确认
      hp="$(pgrep_exact "$name" || true)"
      if [ -n "$hp" ]; then
        STATUS="ALIVE"; N_ALIVE=$((N_ALIVE + 1)); pidshow="$hp"
        NOTE="ps 两次未列出但 pgrep 精确命中（刚启动/采样竞态）"
      else
        case "$APP_TARGETS" in
          *" $name "*)
            STATUS="NOT-RUNNING"; N_NOTRUN=$((N_NOTRUN + 1))
            NOTE="按需 App 当前未启动（非缺失；打开「设置」即拉起）" ;;
          *)
            STATUS="MISSING"; N_MISSING=$((N_MISSING + 1))
            NOTE="两次全量 + pgrep 精确确认均无此进程"
            MISSING_LIST="$MISSING_LIST$name|$bin1|$bin2|$plist
" ;;
        esac
      fi
    fi
  else
    # ---------- CDC 降级模式（受 top-N 截断，结论仅供参考）----------
    A="$(lookup "$TD/cdcA.map" "$name")"
    B="$(lookup "$TD/cdcB.map" "$name")"

    if [ -z "$A" ] && [ -z "$B" ]; then
      R="$(targeted_check "$name" "$TD/t.txt")"
      body="$(printf '%s' "$R" | cut -d'|' -f2-)"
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
      NOTE="cdc-truncated：定向查询 shown=0（高 PID 进程可能不可见）"
    else
      pidA="$(printf '%s' "$A" | cut -d'|' -f3)"; cpu0="$(printf '%s' "$A" | cut -d'|' -f2)"
      thrA="$(printf '%s' "$A" | cut -d'|' -f4)"
      cpu1="$(printf '%s' "$B" | cut -d'|' -f2)"
      pidB="$(printf '%s' "$B" | cut -d'|' -f3)"
      [ -z "${cpu0:-}" ] && cpu0=0
      [ -z "${cpu1:-}" ] && cpu1="$cpu0"
      pidshow="${pidA:--}"; thrshow="${thrA:--}"; cpuAs="$cpu0"; cpuBs="$cpu1"
      DELTA=$((cpu1 - cpu0))
      deltashow="$(printf '%+d' "$DELTA")"
      if [ "$DELTA" -gt 0 ]; then
        STATUS="ALIVE"; N_ALIVE=$((N_ALIVE + 1)); NOTE="cpu 增长中"
        if [ "$pidA" != "$pidB" ] && [ -n "$pidB" ]; then NOTE="cpu 增长中（PID 变更 → 重启过）"; fi
      else
        STATUS="PARKED"; N_PARKED=$((N_PARKED + 1)); NOTE="cpu_ms 不变（未排到/真空闲）"
      fi
    fi
  fi

  printf '| %d | `%s` | %s | %s | %s | %s | %s | %s | %s |\n' \
    "$IDX" "$name" "$pidshow" "$thrshow" "$cpuAs" "$cpuBs" "$deltashow" "$STATUS" "$NOTE" >> "$TD/report.md"
  printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$STATUS" "$cpuAs" "$cpuBs" "$deltashow" >> "$TD/rows.txt"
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
  echo "✅ 无 MISSING 服务（usbmux 模式为两次全量 + 一次 pgrep 精确确认）。" >> "$TD/report.md"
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
    pmd3_run "$T_CRASH" "$TD/crash.txt" crash ls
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

    for svc in Preferences locationd timed fairplayd tzlinkd SpringBoard backboardd PosterBoard CollectionsPoster; do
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
printf '| ALIVE | %d | 进程在跑且 PID 稳定（有 cpu_ms 时要求增长） |\n' "$N_ALIVE"
printf '| PARKED | %d | 进程在跑但 cpu_ms 不变（可能空闲/被节流） |\n' "$N_PARKED"
printf '| UNSTABLE | %d | 两次采样之间 PID 变化（重启/崩溃循环） |\n' "$N_UNSTABLE"
if [ "$N_NOTRUN" -eq 0 ]; then
  printf '| NOT-RUNNING | %d | 按需 App 当前未启动（非缺失） |\n' "$N_NOTRUN"
else
  printf '| NOT-RUNNING | %d | 按需 App 当前未启动（非缺失；如 Preferences 需打开「设置」） |\n' "$N_NOTRUN"
fi
printf '| MISSING | %d | 两次全量 + pgrep 精确确认均无此进程 |\n' "$N_MISSING"
printf '| **合计** | **%d** | 检测目标总数 |\n' "$IDX"
echo
echo "### 图例"
echo
echo "- \`ALIVE\`：两次采样 PID 稳定；若 CDC 能取到 cpu_ms 且增长，则为「确认在工作」"
echo "- \`PARKED\`：进程存在但窗口内无 cpu_ms 增长；需结合业务判断是「真空闲」还是「被节流/卡死」"
echo "- \`UNSTABLE\`：PID 集合变化 → 重启过或崩溃循环，重点排查"
echo "- \`MISSING\`：仅在 \`source=usbmux-full\` 下才是硬结论（两次全量 + 一次 pgrep 精确确认）；\`source=cdc-truncated\` 下受 top-N 截断影响，仅供参考"
echo "- \`NOT-RUNNING\`：按需 App（如 \`Preferences\`）当前未启动，不是缺失"
echo "- \`source=usbmux-full\`：\`pymobiledevice3 processes ps\` 全量进程表，无截断（v1.1 默认路径）"
echo "- \`source=cdc-truncated\`：usbmux 不可用时的降级路径，\`usb.procs\` 只扫前 ~200 槽，高 PID 进程可能看不到"
} >> "$TD/report.md"

# ---- 输出 ----
cat "$TD/report.md"
if [ -n "$OUT" ]; then
  cp "$TD/report.md" "$OUT" && echo "" && echo "✅ 报告已写入：$OUT" >&2
fi
