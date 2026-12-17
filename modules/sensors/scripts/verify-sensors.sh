#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
#
# dagu 传感器真机引导验收脚本（S1-A + S2：Hub / TSENS / PMIC ADC5 / Hall / Motion / Compass / Temp）
#
# 依赖：仅 macOS 自带 python3 + 仓内 _work/tools/forensics/dagu-cdc.py（零第三方包）。
# 通道：USB CDC 调试串口（自动发现 /dev/cu.usbmodem*，也可用 --port 指定）。
#
# 用法：
#   bash _work/modules/sensors/scripts/verify-sensors.sh               # 全流程（自动验收 + 交互实测引导）
#   bash _work/modules/sensors/scripts/verify-sensors.sh --auto        # 仅跑全自动验收（跳过手动交互）
#   bash _work/modules/sensors/scripts/verify-sensors.sh --port /dev/cu.usbmodemXXXX
#   bash _work/modules/sensors/scripts/verify-sensors.sh --self-test   # 离线自测解析与判据逻辑

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
WORK_DIR="$(cd "$SCRIPT_DIR/../../.." && pwd -P)"
CDC_PY="$WORK_DIR/tools/forensics/dagu-cdc.py"

if [ ! -f "$CDC_PY" ]; then
    echo "[ERROR] 未找到 $CDC_PY" >&2
    exit 1
fi

PY_SCRIPT="$(cat <<'PYEOF'
import argparse
import importlib.util
import re
import sys
import time
from pathlib import Path

CDC_PATH = sys.argv[1]
CLI_ARGV = sys.argv[2:]

# ---- ANSI 颜色 ----
USE_COLOR = sys.stdout.isatty()


def _c(code, text):
    return f"\033[{code}m{text}\033[0m" if USE_COLOR else str(text)


def c_ok(t): return _c("32;1", t)
def c_warn(t): return _c("33;1", t)
def c_fail(t): return _c("31;1", t)
def c_info(t): return _c("36;1", t)
def c_dim(t): return _c("2", t)
def c_bold(t): return _c("1", t)


# ---- 加载 dagu-cdc.py（复用 SerialPort / find_port）----
def load_cdc():
    spec = importlib.util.spec_from_file_location("dagu_cdc", CDC_PATH)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


# ---- 输出解析器（精确匹配 DaguSensorHub.cpp 与 HwMonConsole.cpp）----
RE_HUB = re.compile(r"\[sensor\]\s+hub\s+mask=(0x[0-9a-fA-F]+)\s+polls=(\d+)")
RE_HALL = re.compile(
    r"\[sensor\]\s+hall\s+v=(\d+)\s+lid=(\d+)\s+tab=(\d+)\s+raw=(\d+)/(\d+)\s+ovr=(\d+)"
)
RE_MOTION = re.compile(
    r"\[sensor\]\s+motion\s+on=(\d+)\s+st=(\d+)\s+ori=(\S+)\s+ts=(\d+)\s+"
    r"gv=\((-?\d+),(-?\d+),(-?\d+)\)\s+rep=(\d+)\s+err=(\d+)\s+tsi=(\d+)"
)
RE_ALS = re.compile(
    r"\[sensor\]\s+als\s+v=(\d+)\s+src=(\S+)\s+act=(\S+)\s+lux=(\d+)\s+cct=(\d+)\s+seq=(\d+)"
)
RE_MAG = re.compile(
    r"\[sensor\]\s+mag\s+v=(\d+)\s+src=(\S+)\s+act=(\S+)\s+"
    r"x=(-?\d+)\s+y=(-?\d+)\s+z=(-?\d+)\s+seq=(\d+)"
)
RE_TEMP = re.compile(
    r"\[sensor\]\s+temp\s+v=(\d+)\s+src=(\S+)\s+act=(\S+)\s+mC=(-?\d+)\s+seq=(\d+)"
)
RE_PROX = re.compile(
    r"\[sensor\]\s+prox\s+v=(\d+)\s+src=(\S+)\s+act=(\S+)\s+near=(\d+)\s+dist=(\d+)mm\s+seq=(\d+)"
)
RE_BARO = re.compile(
    r"\[sensor\]\s+baro\s+v=(\d+)\s+src=(\S+)\s+act=(\S+)\s+pa=(\d+)\s+t=(-?\d+)mC\s+seq=(\d+)"
)


def parse_sensor_status(lines):
    res = {}
    for line in lines:
        s = line.strip()
        if not s:
            continue
        m = RE_HUB.search(s)
        if m:
            res["hub"] = {"mask": int(m.group(1), 16), "polls": int(m.group(2))}
            continue
        m = RE_HALL.search(s)
        if m:
            res["hall"] = {
                "v": int(m.group(1)), "lid": int(m.group(2)), "tab": int(m.group(3)),
                "rawLid": int(m.group(4)), "rawTab": int(m.group(5)), "ovr": int(m.group(6)),
            }
            continue
        m = RE_MOTION.search(s)
        if m:
            res["motion"] = {
                "on": int(m.group(1)), "st": int(m.group(2)), "ori": m.group(3),
                "ts": int(m.group(4)),
                "gv": (int(m.group(5)), int(m.group(6)), int(m.group(7))),
                "rep": int(m.group(8)), "err": int(m.group(9)), "tsi": int(m.group(10)),
            }
            continue
        m = RE_ALS.search(s)
        if m:
            res["als"] = {
                "v": int(m.group(1)), "src": m.group(2), "act": m.group(3),
                "lux": int(m.group(4)), "cct": int(m.group(5)), "seq": int(m.group(6)),
            }
            continue
        m = RE_MAG.search(s)
        if m:
            res["mag"] = {
                "v": int(m.group(1)), "src": m.group(2), "act": m.group(3),
                "x": int(m.group(4)), "y": int(m.group(5)), "z": int(m.group(6)),
                "seq": int(m.group(7)),
            }
            continue
        m = RE_TEMP.search(s)
        if m:
            res["temp"] = {
                "v": int(m.group(1)), "src": m.group(2), "act": m.group(3),
                "mC": int(m.group(4)), "seq": int(m.group(5)),
            }
            continue
        m = RE_PROX.search(s)
        if m:
            res["prox"] = {
                "v": int(m.group(1)), "src": m.group(2), "act": m.group(3),
                "near": int(m.group(4)), "dist": int(m.group(5)), "seq": int(m.group(6)),
            }
            continue
        m = RE_BARO.search(s)
        if m:
            res["baro"] = {
                "v": int(m.group(1)), "src": m.group(2), "act": m.group(3),
                "pa": int(m.group(4)), "t_mC": int(m.group(5)), "seq": int(m.group(6)),
            }
            continue
    return res


def parse_hwmon_read(lines):
    """解析 hwmon.read 输出（TSV: path \\t group \\t unit \\t value，容忍空白分隔）。"""
    nodes = {}
    for line in lines:
        s = line.strip()
        if not s or s.startswith("[") or s.startswith("#") or s.startswith("path"):
            continue
        parts = s.split("\t")
        if len(parts) < 4:
            parts = s.split(None, 3)
        if len(parts) < 4:
            continue
        path, group, unit, val = parts[0], parts[1], parts[2], parts[3].strip()
        if not path.startswith("sensor."):
            continue
        nodes[path] = {"group": group, "unit": unit, "raw": val}
    return nodes


def to_int(nodes, key):
    item = nodes.get(key)
    if not item:
        return None
    try:
        return int(item["raw"])
    except ValueError:
        return None


def fmt_c(mc):
    return f"{mc / 1000.0:.1f} °C ({mc} mC)"


# ---- 统计器 ----
class Checker:
    def __init__(self):
        self.passed = 0
        self.warned = 0
        self.failed = 0

    def ok(self, title, detail=""):
        self.passed += 1
        print(f"  [{c_ok('PASS')}] {title}" + (f" — {detail}" if detail else ""))

    def warn(self, title, detail=""):
        self.warned += 1
        print(f"  [{c_warn('WARN')}] {title}" + (f" — {detail}" if detail else ""))

    def fail(self, title, detail=""):
        self.failed += 1
        print(f"  [{c_fail('FAIL')}] {title}" + (f" — {detail}" if detail else ""))

    def check_temp_node(self, nodes, key, label, lo_mc, hi_mc, typical_hint, optional=False):
        val = to_int(nodes, key)
        if val is None:
            msg = f"节点 {key} 暂无值（{typical_hint}）"
            if optional:
                self.warn(label, msg)
            else:
                self.fail(label, msg)
            return None
        if val <= -39500 or val >= 124500:
            self.fail(label, f"{fmt_c(val)} 触底/触顶（疑传感器电压/解码异常，正常: {typical_hint}）")
            return val
        if lo_mc <= val <= hi_mc:
            self.ok(label, f"{fmt_c(val)}  {c_dim('[正常: ' + typical_hint + ']')}")
        else:
            self.warn(label, f"{fmt_c(val)} 超出常规待机区间  {c_dim('[典型: ' + typical_hint + ']')}")
        return val


def banner(title):
    print()
    print(c_info("=" * 72))
    print(c_info(f"  {title}"))
    print(c_info("=" * 72))


def prompt_enter(msg):
    try:
        ans = input(f"\n{c_bold('>>>')} {msg} [回车继续 / 输入 s 跳过]: ").strip().lower()
    except EOFError:
        return "s"
    return ans


# ---- 验收流程核心 ----
def run_verification(send_cmd, interactive=True, restore_mask=False, fast_sleep=False):
    chk = Checker()
    slp = (lambda s: time.sleep(0.01 if fast_sleep else s))

    banner("第 1 步：开启 DETAIL 监控并采集基础快照（全自动）")
    print("  发送: hwmon.mask sensor 3")
    send_cmd("hwmon.mask sensor 3")
    slp(1.2)  # 等 1 Hz 物理温感至少刷新一次 DETAIL 槽

    st1_lines = send_cmd("sensor.status all")
    st1 = parse_sensor_status(st1_lines)
    hw_lines = send_cmd("hwmon.read sensor.")
    nodes = parse_hwmon_read(hw_lines)

    if not st1:
        chk.fail("控制台通信", "未解析到 [sensor] 输出；请确认已刷入新 boot.img 且 USB CDC 连通")
        print("\n原始回显:")
        for l in st1_lines[:20]:
            print("   ", l)
        return chk

    # 1.1 Hub & Mask
    hub = st1.get("hub")
    if hub:
        mask = hub["mask"]
        if (mask & 0x200) != 0 and (mask & 0x09) == 0x09:
            chk.ok("Hub 掩码与心跳", f"mask=0x{mask:x} polls={hub['polls']}（已含 Hall+Motion+AP_Thermal）")
        else:
            chk.warn("Hub 掩码", f"mask=0x{mask:x} polls={hub['polls']}（期望含 0x26f=623）")
    else:
        chk.fail("Hub 概览行", "缺失 [sensor] hub 行")

    # 1.2 TSENS0/1 片上温度
    print(c_bold("\n  [1A] SM8250 片上温度 TSENS0/1（物理直读）"))
    cpu_mc = chk.check_temp_node(nodes, "sensor.tsens.cpu", "TSENS CPU 最大温", 15000, 90000, "待机 30–48 °C")
    gpu_mc = chk.check_temp_node(nodes, "sensor.tsens.gpu", "TSENS GPU 最大温", 15000, 90000, "待机 28–45 °C")
    chk.check_temp_node(nodes, "sensor.tsens.ddr", "TSENS DDR 温度", 15000, 85000, "待机 28–45 °C")
    chk.check_temp_node(nodes, "sensor.tsens.wlan", "TSENS WLAN 温度", 15000, 85000, "待机 28–45 °C")

    # 1.3 PMIC ADC5 热敏
    print(c_bold("\n  [1B] PM8150/8150B/8150L SPMI ADC5 热敏（物理直读）"))
    skin_mc = chk.check_temp_node(nodes, "sensor.adc.skin", "ADC5 机身壳温 (skin)", 12000, 65000, "待机 24–38 °C，通常低于 CPU", optional=True)
    chk.check_temp_node(nodes, "sensor.adc.quiet", "ADC5 主板静温 (quiet)", 12000, 65000, "待机 24–38 °C", optional=True)
    chk.check_temp_node(nodes, "sensor.adc.pmic_die", "ADC5 PMIC Die 温度", 15000, 95000, "待机 30–50 °C", optional=True)
    chg_mc = chk.check_temp_node(nodes, "sensor.adc.chg_temp", "ADC5 充电 IC 温度", 15000, 90000, "待机 25–45 °C，充电时升 3–10 °C", optional=True)
    if cpu_mc is not None and skin_mc is not None:
        if skin_mc <= cpu_mc + 5000:
            chk.ok("壳温/芯片温差合理性", f"skin {skin_mc/1000:.1f}°C vs cpu {cpu_mc/1000:.1f}°C")
        else:
            chk.warn("壳温/芯片温差异常", f"skin ({skin_mc/1000:.1f}°C) 显著高于 cpu ({cpu_mc/1000:.1f}°C)，建议核对 NTC 通道")

    # 1.4 检查 Hub 温度是否已由 TSENS 物理源接管且 1Hz 递增
    print(c_bold("\n  [1C] Hub 有效温度与 1Hz 鲜活度检查"))
    temp1 = st1.get("temp")
    if temp1 and temp1["v"] == 1:
        if temp1["act"] == "hw":
            slp(1.2)
            st2 = parse_sensor_status(send_cmd("sensor.status all"))
            temp2 = st2.get("temp")
            if temp2 and temp2["seq"] > temp1["seq"]:
                chk.ok("Hub 物理温度接管 + 心跳", f"act=hw {fmt_c(temp2['mC'])} seq {temp1['seq']}->{temp2['seq']} (正常 1Hz 递增)")
            else:
                chk.warn("Hub 物理温度 seq 未递增", f"1.2s 内 seq 停留在 {temp1['seq']}")
        else:
            chk.warn("Hub 温度未切到 hw", f"当前 src={temp1['src']} act={temp1['act']} {fmt_c(temp1['mC'])}（请核查 dagu-sensors 是否含 0x200 以及 TSENS 初始化日志）")
    else:
        chk.fail("Hub 温度状态行", "缺失或 v=0")

    # 1.5 Hall（NORTH 110/121 + WEST 136/138）
    print(c_bold("\n  [1D] 霍尔开关初态（NORTH 保护盖 + WEST 无线充电盖）"))
    hall = st1.get("hall")
    if hall and hall["v"] == 1:
        chk.ok("NORTH 霍尔 (GPIO 110/121)", f"lid={hall['lid']} tab={hall['tab']} raw={hall['rawLid']}/{hall['rawTab']} ovr={hall['ovr']}（未合盖时 lid 应为 0）")
    else:
        chk.fail("NORTH 霍尔 (GPIO 110/121)", "v=0 或缺失")

    wc3 = to_int(nodes, "sensor.hall.wcover3")
    wc4 = to_int(nodes, "sensor.hall.wcover4")
    if wc3 is not None and wc4 is not None:
        chk.ok("WEST 霍尔 (GPIO 136/138)", f"wcover3={wc3} wcover4={wc4}（仅配件态，绝不触发熄屏）")
    else:
        chk.warn("WEST 霍尔 (GPIO 136/138)", f"wcover3={wc3} wcover4={wc4}（DETAIL 开启后若仍为空，检查开机日志中 GPIO 136/138 初始化）")

    # 1.6 Motion 状态
    print(c_bold("\n  [1E] Motion HID 状态（Accel / Gyro / Orientation）"))
    mot = st1.get("motion")
    if mot:
        if mot["on"] == 1 and mot["st"] == 1 and mot["rep"] > 0 and mot["err"] == 0:
            chk.ok("Motion HID 在线", f"ori={mot['ori']} gv={mot['gv']} rep={mot['rep']} err=0 st=1（重力约 ±1000 mg）")
        elif mot["st"] == 0:
            chk.warn("Motion HID 尚未 stamp", f"on={mot['on']} st=0 rep={mot['rep']} err={mot['err']}（可能刚开机还在附着 IOHIDEventDriver）")
        else:
            chk.fail("Motion HID 状态异常", str(mot))
    else:
        chk.fail("Motion HID 行", "未返回 [sensor] motion 行")

    # ---- 第 2 步：物理/模拟源热切换与注入闭环（全自动，测完自动还原）----
    banner("第 2 步：物理/模拟源热切换 & 注入闭环验收（全自动，测完自动还原）")

    # 2.1 Temperature: sim override -> verify -> restore auto (hw)
    send_cmd("sensor.temp 41000")
    st_t_sim = parse_sensor_status(send_cmd("sensor.status all")).get("temp")
    if st_t_sim and st_t_sim["src"] == "sim" and st_t_sim["act"] == "sim" and st_t_sim["mC"] == 41000:
        chk.ok("温度模拟注入 (sensor.temp 41000)", "已切 src=sim act=sim 41.0 °C（请顺眼确认屏幕背光未变暗/未黑屏！）")
    else:
        chk.fail("温度模拟注入 (sensor.temp 41000)", f"实际={st_t_sim}")

    send_cmd("sensor.src temp auto")
    slp(1.2)
    st_t_auto = parse_sensor_status(send_cmd("sensor.status all")).get("temp")
    if st_t_auto and st_t_auto["src"] == "auto":
        if st_t_auto["act"] == "hw":
            chk.ok("温度切回自动硬件 (sensor.src temp auto)", f"已恢复 act=hw {fmt_c(st_t_auto['mC'])}")
        else:
            chk.warn("温度切回自动", f"src=auto 但 act={st_t_auto['act']}（未接管 TSENS 物理值）")
    else:
        chk.fail("温度切回自动 (sensor.src temp auto)", f"实际={st_t_auto}")

    # 2.2 Compass injection -> verify -> restore auto
    send_cmd("sensor.mag 10 25 -40")
    st_m_sim = parse_sensor_status(send_cmd("sensor.status all")).get("mag")
    if (st_m_sim and st_m_sim["src"] == "sim" and st_m_sim["act"] == "sim"
            and (st_m_sim["x"], st_m_sim["y"], st_m_sim["z"]) == (10000, 25000, -40000)):
        chk.ok("磁力计注入 (sensor.mag 10 25 -40)", "src=sim act=sim x=10000 y=25000 z=-40000 nT (10, 25, -40 uT)")
    else:
        chk.fail("磁力计注入 (sensor.mag 10 25 -40)", f"实际={st_m_sim}")
    send_cmd("sensor.src mag auto")

    # 2.3 ALS / Prox / Baro Hub 注入验活 -> 还原 auto
    send_cmd("sensor.als 500 6500")
    st_als = parse_sensor_status(send_cmd("sensor.status all")).get("als")
    if st_als and st_als["src"] == "sim" and st_als["lux"] == 500 and st_als["cct"] == 6500:
        chk.ok("ALS Hub 注入 (sensor.als 500 6500)", "lux=500 cct=6500K（注：CoreBrightness 联动需真机开自动亮度确认）")
    else:
        chk.fail("ALS Hub 注入", f"实际={st_als}")
    send_cmd("sensor.src als auto")

    send_cmd("sensor.prox 1 15")
    st_prox = parse_sensor_status(send_cmd("sensor.status all")).get("prox")
    if st_prox and st_prox["src"] == "sim" and st_prox["near"] == 1 and st_prox["dist"] == 15:
        chk.ok("Proximity Hub 注入 (sensor.prox 1 15)", "near=1 dist=15mm")
    else:
        chk.fail("Proximity Hub 注入", f"实际={st_prox}")
    send_cmd("sensor.src prox auto")

    send_cmd("sensor.baro 101325")
    st_baro = parse_sensor_status(send_cmd("sensor.status all")).get("baro")
    if st_baro and st_baro["src"] == "sim" and st_baro["pa"] == 101325:
        chk.ok("Barometer Hub 注入 (sensor.baro 101325)", "pa=101325 (1013.25 hPa)")
    else:
        chk.fail("Barometer Hub 注入", f"实际={st_baro}")
    send_cmd("sensor.src baro auto")

    # ---- 第 3 步：交互式真机动作引导 ----
    if interactive:
        banner("第 3 步：交互式真机动作验收（按提示操作，可随时输入 s 跳过）")

        # 3.1 屏幕 180° 倒立与复原
        print("  [动作 1] 自动旋转实测（验证 Motion HID -> iPadOS SpringBoard）")
        if prompt_enter("确保平板已解锁在桌面/App 内，按回车把屏幕旋转到 180° 倒立 (ud)") != "s":
            send_cmd("sensor.orient ud")
            print("    -> 已发 sensor.orient ud。")
            print("    -> 【正常现象】：屏幕应立刻平滑旋转 180° 倒立，且触控依然正常。")
            prompt_enter("确认画面已倒立后，按回车旋回正向竖屏 (p)")
            send_cmd("sensor.orient p")
            print("    -> 已发 sensor.orient p，屏幕应旋回正向竖屏。")

        # 3.2 霍尔磁吸实测（NORTH 110/121 + WEST 136/138）
        print("\n  [动作 2] 霍尔开关实测（合盖熄屏 vs WEST 无线充电盖不熄屏）")
        if prompt_enter("准备一块磁铁或磁吸保护套，按回车开始采样 WEST 无线充电盖 (GPIO 136/138)") != "s":
            base_n = parse_hwmon_read(send_cmd("hwmon.read sensor.hall."))
            b3, b4 = to_int(base_n, "sensor.hall.wcover3"), to_int(base_n, "sensor.hall.wcover4")
            print(f"    -> 当前基线: wcover3={b3}, wcover4={b4}")
            prompt_enter("现在把磁铁贴近【无线充电/手写笔吸附区】保持不动，按回车读取")
            now_n = parse_hwmon_read(send_cmd("hwmon.read sensor.hall."))
            n3, n4 = to_int(now_n, "sensor.hall.wcover3"), to_int(now_n, "sensor.hall.wcover4")
            nlid = to_int(now_n, "sensor.hall.lid")
            print(f"    -> 当前读数: wcover3={n3} (原 {b3}), wcover4={n4} (原 {b4}), lid={nlid}")
            print("    -> 【正常现象】：wcover3 或 wcover4 发生 0<->1 翻转，且屏幕【绝对不能熄屏】！")
            if (n3 != b3 or n4 != b4) and nlid == 0:
                chk.ok("WEST 霍尔磁铁实测", f"wcover 翻转 ({b3},{b4})->({n3},{n4}) 且 lid=0 未误熄屏")
            elif nlid == 1:
                chk.fail("WEST 霍尔隔离异常", "磁铁贴近无线盖时 lid 变为 1（请确认磁铁未靠近左侧合盖点）")
            else:
                chk.warn("WEST 霍尔未见翻转", "可能磁铁位置未对准 GPIO 136/138 感应点，可换位置再试")

        # 3.3 动态温升实测
        print("\n  [动作 3] 动态温升实测（确认 TSENS 与 ADC5 是活硬件读数，不是死数）")
        if prompt_enter("可先在平板放一段视频/跑 GPU 15秒，或插上充电线充 1 分钟，完成后按回车对比温差") != "s":
            n2 = parse_hwmon_read(send_cmd("hwmon.read sensor."))
            cpu2 = to_int(n2, "sensor.tsens.cpu")
            gpu2 = to_int(n2, "sensor.tsens.gpu")
            chg2 = to_int(n2, "sensor.adc.chg_temp")
            if cpu_mc is not None and cpu2 is not None:
                print(f"    -> TSENS CPU: {cpu_mc/1000:.1f} -> {cpu2/1000:.1f} °C (Δ {(cpu2-cpu_mc)/1000:+.1f} °C)")
            if gpu_mc is not None and gpu2 is not None:
                print(f"    -> TSENS GPU: {gpu_mc/1000:.1f} -> {gpu2/1000:.1f} °C (Δ {(gpu2-gpu_mc)/1000:+.1f} °C)")
            if chg_mc is not None and chg2 is not None:
                print(f"    -> ADC5  CHG: {chg_mc/1000:.1f} -> {chg2/1000:.1f} °C (Δ {(chg2-chg_mc)/1000:+.1f} °C)")
            print("    -> 【正常现象】：跑负载时 CPU/GPU 升 5–15 °C；插充电线时 CHG 升 3–10 °C。")

    # ---- 收尾 ----
    if restore_mask:
        send_cmd("hwmon.mask sensor 1")
        print(c_dim("\n  已还原 hwmon.mask sensor 1 (BASIC)。"))
    else:
        print(c_dim("\n  已保留 hwmon.mask sensor 3 (DETAIL)，打开 web-diag 即可直接看到全部 19 个传感器卡片。"))

    banner("验收总结")
    print(f"  {c_ok('PASS')}: {chk.passed}   {c_warn('WARN')}: {chk.warned}   {c_fail('FAIL')}: {chk.failed}")
    if chk.failed == 0 and chk.warned == 0:
        print(f"  结论：{c_ok('全部传感器链路正常！')}（S1-A Hub/HID + S2 TSENS/ADC5/WEST Hall 均达标）")
    elif chk.failed == 0:
        print(f"  结论：{c_warn('核心通过，有少量 WARN 项')}（请按上方提示复核，或把输出贴给 AI 分析）")
    else:
        print(f"  结论：{c_fail('存在 FAIL 项')}（请直接把本脚本完整输出贴给 AI 定位）")

    print(c_dim("\n  [可选补充] 如连上设备 SSH，可跑下面一条确认 IOHIDEventDriver 已认领新 HID 设备："))
    print(c_dim('    ioreg -r -c IOHIDEventDriver -l | grep -E "Product|PrimaryUsage|HIDDefaultBehavior"'))
    print(c_dim('  期望看到 Product = "Dagu Compass" 与 Product = "Dagu SoC Temp"。'))
    return chk


# ---- 离线自测（验证脚本自身零 bug）----
def run_self_test():
    state = {
        "temp_mode": "auto", "temp_sim": 32000, "temp_hw": 41200, "temp_seq": 10,
        "mag_mode": "auto", "mag_xyz": (0, 25000, -40000), "mag_seq": 1,
        "als_mode": "auto", "als_lux": 300, "als_cct": 6500, "als_seq": 1,
        "prox_mode": "auto", "prox_near": 0, "prox_dist": 50, "prox_seq": 1,
        "baro_mode": "auto", "baro_pa": 101325, "baro_seq": 1,
    }

    def fake_send(cmd):
        if cmd == "sensor.status all":
            state["temp_seq"] += 1
            t_act = "sim" if state["temp_mode"] == "sim" else "hw"
            t_val = state["temp_sim"] if t_act == "sim" else state["temp_hw"]
            m_act = "sim"
            return [
                "[sensor] hub mask=0x26f polls=1234",
                "[sensor] hall v=1 lid=0 tab=0 raw=1/1 ovr=0",
                "[sensor] battery: not here (fuel gauge/charger moved to Power/battery), use battery.status",
                "[sensor] motion on=1 st=1 ori=p ts=2 gv=(0,-1000,0) rep=520 err=0 tsi=1",
                f"[sensor] als v=1 src={state['als_mode']} act=sim lux={state['als_lux']} cct={state['als_cct']} seq={state['als_seq']}",
                f"[sensor] mag v=1 src={state['mag_mode']} act={m_act} x={state['mag_xyz'][0]} y={state['mag_xyz'][1]} z={state['mag_xyz'][2]} seq={state['mag_seq']}",
                f"[sensor] temp v=1 src={state['temp_mode']} act={t_act} mC={t_val} seq={state['temp_seq']}",
                f"[sensor] prox v=1 src={state['prox_mode']} act=sim near={state['prox_near']} dist={state['prox_dist']}mm seq={state['prox_seq']}",
                f"[sensor] baro v=1 src={state['baro_mode']} act=sim pa={state['baro_pa']} t=32000mC seq={state['baro_seq']}",
            ]
        if cmd.startswith("hwmon.read"):
            return [
                "sensor.hall.lid\tsensor\tbool\t0",
                "sensor.hall.tablet\tsensor\tbool\t0",
                "sensor.hall.wcover3\tsensor\tbool\t1",
                "sensor.hall.wcover4\tsensor\tbool\t1",
                "sensor.tsens.cpu\tsensor\tmC\t41200",
                "sensor.tsens.gpu\tsensor\tmC\t38500",
                "sensor.tsens.ddr\tsensor\tmC\t36100",
                "sensor.tsens.wlan\tsensor\tmC\t35400",
                "sensor.adc.skin\tsensor\tmC\t31200",
                "sensor.adc.quiet\tsensor\tmC\t30800",
                "sensor.adc.pmic_die\tsensor\tmC\t39400",
                "sensor.adc.chg_temp\tsensor\tmC\t33500",
            ]
        if cmd.startswith("sensor.temp "):
            state["temp_mode"] = "sim"
            state["temp_sim"] = int(cmd.split()[1])
            return ["ok"]
        if cmd.startswith("sensor.src "):
            _, ch, mode = cmd.split()
            state[f"{ch}_mode"] = mode
            return ["ok"]
        if cmd.startswith("sensor.mag "):
            _, x, y, z = cmd.split()
            state["mag_mode"] = "sim"
            state["mag_xyz"] = (int(x) * 1000, int(y) * 1000, int(z) * 1000)
            state["mag_seq"] += 1
            return ["ok"]
        if cmd.startswith("sensor.als "):
            parts = cmd.split()
            state["als_mode"] = "sim"
            state["als_lux"] = int(parts[1])
            if len(parts) > 2:
                state["als_cct"] = int(parts[2])
            state["als_seq"] += 1
            return ["ok"]
        if cmd.startswith("sensor.prox "):
            parts = cmd.split()
            state["prox_mode"] = "sim"
            state["prox_near"] = int(parts[1])
            if len(parts) > 2:
                state["prox_dist"] = int(parts[2])
            state["prox_seq"] += 1
            return ["ok"]
        if cmd.startswith("sensor.baro "):
            state["baro_mode"] = "sim"
            state["baro_pa"] = int(cmd.split()[1])
            state["baro_seq"] += 1
            return ["ok"]
        return ["ok"]

    chk = run_verification(fake_send, interactive=False, restore_mask=True, fast_sleep=True)
    if chk.failed != 0 or chk.warned != 0 or chk.passed < 15:
        print(f"[SELF-TEST FAIL] passed={chk.passed} warned={chk.warned} failed={chk.failed}", file=sys.stderr)
        sys.exit(1)
    print(f"\n[SELF-TEST PASS] {chk.passed} checks verified offline, 0 warnings, 0 failures.")


def main():
    ap = argparse.ArgumentParser(description="dagu S1-A+S2 传感器真机引导验收脚本")
    ap.add_argument("--port", default=None, help="指定 USB CDC 串口（默认自动搜 /dev/cu.usbmodem*）")
    ap.add_argument("--baud", type=int, default=115200, help="波特率（默认 115200）")
    ap.add_argument("--auto", action="store_true", help="仅跑全自动验收，跳过第 3 步手动交互")
    ap.add_argument("--restore-mask", action="store_true", help="结束时还原 hwmon.mask sensor 1（默认保留 3 供 web-diag 使用）")
    ap.add_argument("--self-test", action="store_true", help="离线自测脚本解析与判据逻辑")
    args = ap.parse_args(CLI_ARGV)

    if args.self_test:
        run_self_test()
        return

    cdc = load_cdc()
    port = args.port or cdc.find_port()
    if not port:
        print(c_fail("[ERROR] 未发现 /dev/cu.usbmodem* 设备。"))
        print("请确认：")
        print("  1. 已用新镜像 boot-sensors-s1a-s2-*.img 开机进入桌面；")
        print("  2. USB 数据线已连接 Mac 且 dagu-usb=1 生效；")
        print("  3. 如串口名不同，可手动传 --port /dev/cu.xxx。")
        sys.exit(1)

    print(c_info(f"[verify-sensors] 已连接 USB CDC 调试串口: {port}"))
    sp = cdc.SerialPort(port, args.baud)
    try:
        chk = run_verification(
            lambda cmd: sp.command(cmd, quiet=0.35, timeout=6.0),
            interactive=not args.auto,
            restore_mask=args.restore_mask,
            fast_sleep=False,
        )
        sys.exit(0 if chk.failed == 0 else 2)
    finally:
        sp.close()


if __name__ == "__main__":
    main()
PYEOF
)"
exec python3 -c "$PY_SCRIPT" "$CDC_PY" "$@"
