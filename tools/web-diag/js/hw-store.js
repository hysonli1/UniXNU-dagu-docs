/* dagu Hardware Lab — HwStore：最底层硬件信息分割层
 *
 * 一次 /api/nodes（HWMonitor）拉取 → 一次性分割成标准硬件域，所有模块直接复用：
 *   sys / cpu(+cpuInfo) / mem / gpu / vpu / disp / power / sensor
 *   sensor = { hall{lid,tablet,wcover3,wcover4} / motion{orient,reports,accelVec,gyroVec} /
 *              hub{alsLux,rearAlsLux,magVec,tempSocMc,proxNear,baroPa} /
 *              tsens{cpuMc,gpuMc,ddrMc,wlanMc} / adc{skinMc,quietMc,pmicDieMc,chgTempMc} }
 *   groups：按 nd.group 自动归组，内核新增任何新组零改动即可 getDomain('新组名') / on('新组名')
 *
 * 设计准则：
 *   - 零第三方依赖、ES5 风格，与 app.js / mod-hardware.js 一致；
 *   - 标准节点特征驱动：字段读不到就是 null，绝不硬编码板名/驱动名；
 *   - 零后台空转：只有 ingest()/setOffline() 才派发，且做序列化脏检查，域没变不回调；
 *   - 离线态与在线态同形（offline()），消费方无需分支判断。
 *
 * 用法：
 *   HwStore.ingest(raw, { agent: 'http://127.0.0.1:8766' });   // raw = /api/nodes JSON
 *   var hw = HwStore.get();
 *   var off = HwStore.on('power', function (p) { ... });        // 返回取消订阅函数
 *   off();
 */
(function (global) {
  'use strict';

  /* 标准硬件域（顺序即派发检查顺序）；其余名字一律当 group 处理 */
  var DOMAINS = ['sys', 'cpu', 'mem', 'gpu', 'vpu', 'disp', 'power', 'sensor'];

  /* ------------------------------------------------------------- 小工具 */

  function numOf(v) {
    if (v === undefined || v === null || v === '') return null;
    var x = Number(v);
    return isFinite(x) ? x : null;
  }

  function strOf(v) {
    if (v === undefined || v === null) return null;
    var s = String(v).trim();
    return s === '' ? null : s;
  }

  function round1(x) { return Math.round(x * 10) / 10; }

  function anyVal() {
    for (var i = 0; i < arguments.length; i++) {
      if (arguments[i] !== null && arguments[i] !== undefined) return true;
    }
    return false;
  }

  /* nd.num 优先（数值型），否则 nd.value（字符串型） */
  function nodeVal(nd) {
    if (!nd) return null;
    if (nd.num !== undefined && nd.num !== null) return nd.num;
    return nd.value === undefined ? null : nd.value;
  }

  function kbToMb(kb) { return kb == null ? null : Math.round(kb / 1024); }

  /* --------------------------------------------------------------- 分割 */

  /* raw: /api/nodes 返回（{ ok, platform, ts, nodes:[{path,group,unit,value?,num?}] }）
     meta: { agent } —— 采集端地址（app.js 传 getAgentUrl()） */
  function split(raw, meta) {
    meta = meta || {};
    var src = raw || {};
    var list = Array.isArray(src.nodes) ? src.nodes : [];
    var nodes = [];
    var map = Object.create(null);
    var groups = Object.create(null);

    var i, nd, path, grp;
    for (i = 0; i < list.length; i++) {
      nd = list[i];
      if (!nd || !nd.path) continue;
      path = String(nd.path);
      nodes.push(nd);
      map[path] = nodeVal(nd);
      grp = nd.group ? String(nd.group) : 'misc';
      if (!groups[grp]) groups[grp] = [];
      groups[grp].push({
        path: path,
        group: grp,
        unit: nd.unit == null ? '' : String(nd.unit),
        value: nd.value === undefined ? null : nd.value,
        num: (nd.num !== undefined && nd.num !== null) ? nd.num : numOf(nd.value)
      });
    }

    /* ---- cpu：逐核（兼容 tele.cpu 老消费者）+ 型号/核数 ---- */
    var cpu = [];
    var p, m, mhz;
    var coreRe = /^cpu\.(\d+)\.freq_mhz$/;
    for (p in map) {
      m = coreRe.exec(p);
      if (!m) continue;
      mhz = numOf(map[p]);
      if (mhz == null) continue;
      cpu.push({ core: Number(m[1]), mhz: mhz, domain: null });
    }
    cpu.sort(function (a, b) { return a.core - b.core; });

    /* domain：优先 cpu.N.domain；否则按 cpu.N.max_mhz 相同的核聚成同一簇（无则 null） */
    var cluster = Object.create(null);
    var clusterN = 0;
    for (i = 0; i < cpu.length; i++) {
      var c = cpu[i];
      var d = numOf(map['cpu.' + c.core + '.domain']);
      if (d != null) { c.domain = d; continue; }
      var mx = numOf(map['cpu.' + c.core + '.max_mhz']);
      if (mx != null) {
        if (!(mx in cluster)) cluster[mx] = clusterN++;
        c.domain = cluster[mx];
      }
    }

    var cpuCount = numOf(map['cpu.count']);
    var cpuInfo = {
      model: strOf(map['cpu.model']),
      count: cpuCount != null ? cpuCount : (cpu.length ? cpu.length : null)
    };

    /* ---- sys ---- */
    var upMs = numOf(map['sys.uptime_ms']);
    var sys = {
      board: strOf(map['sys.board']),
      soc: strOf(map['sys.soc']),
      os: strOf(map['sys.os']),
      uptime_s: upMs == null ? null : Math.round(upMs / 1000)
    };

    /* ---- mem（KB → MB，缺项 null；三项全缺 → null） ---- */
    var freeKb = numOf(map['mem.free_kb']);
    var wiredKb = numOf(map['mem.wired_kb']);
    var activeKb = numOf(map['mem.active_kb']);
    var mem = anyVal(freeKb, wiredKb, activeKb) ? {
      free_mb: kbToMb(freeKb),
      wired_mb: kbToMb(wiredKb),
      active_mb: kbToMb(activeKb)
    } : null;

    /* ---- gpu ---- */
    var gpu = {
      model: strOf(map['gpu.model']),
      active: numOf(map['gpu.active']),
      mhz: numOf(map['gpu.freq_mhz']),
      fences: numOf(map['gpu.fences']),
      errs: numOf(map['gpu.errors']),
      irq_count: numOf(map['gpu.irq_count']),
      busy_ticks: numOf(map['gpu.busy_ticks'])
    };
    if (!anyVal(gpu.model, gpu.active, gpu.mhz, gpu.fences, gpu.errs, gpu.irq_count, gpu.busy_ticks)) gpu = null;

    /* ---- vpu ---- */
    var vpu = {
      model: strOf(map['vpu.model']),
      active: numOf(map['vpu.active']),
      mhz: numOf(map['vpu.freq_mhz']),
      opp: numOf(map['vpu.opp']),
      opp_name: strOf(map['vpu.opp_name']),
      dec_frames: numOf(map['vpu.dec_frames']),
      enc_frames: numOf(map['vpu.enc_frames']),
      enc_err: numOf(map['vpu.errors'])
    };
    if (!anyVal(vpu.model, vpu.active, vpu.mhz, vpu.opp, vpu.opp_name,
      vpu.dec_frames, vpu.enc_frames, vpu.enc_err)) vpu = null;

    /* ---- disp ---- */
    var blMax = numOf(map['disp.bl.max']);
    var blLevel = numOf(map['disp.bl.level']);
    var disp = {
      model: strOf(map['disp.model']),
      hz: numOf(map['disp.panel.hz']),
      bl_level: blLevel,
      bl_max: blMax,
      bl_pct: (blMax != null && blMax > 0 && blLevel != null)
        ? Math.max(0, Math.min(100, Math.round((blLevel / blMax) * 100))) : null
    };
    if (!anyVal(disp.model, disp.hz, disp.bl_level, disp.bl_max)) disp = null;

    /* ---- power：电池 / PMIC / 充电（温度由 0.1℃ 换算，保留 1 位小数） ---- */
    var tempDeci = numOf(map['power.battery.temp_deci_c']);
    var power = {
      battery: {
        soc: numOf(map['power.battery.soc']),
        voltage_mv: numOf(map['power.battery.voltage_mv']),
        current_ma: numOf(map['power.battery.current_ma']),
        temp_c: tempDeci == null ? null : round1(tempDeci / 10),
        temp_deci_c: tempDeci,
        fcc_mah: numOf(map['power.battery.fcc_mah']),
        rm_mah: numOf(map['power.battery.rm_mah'])
      },
      pmic: {
        usbin: numOf(map['power.pmic.usbin']),
        charging: numOf(map['power.pmic.charging'])
      },
      charging: {
        icl_ma: numOf(map['power.charging.icl_ma']),
        fcc_ma: numOf(map['power.charging.fcc_ma']),
        active: numOf(map['power.charging.active'])
      },
      cp: {
        active: numOf(map['power.cp.active']),
        vbus_mv: numOf(map['power.cp.vbus_mv']),
        ibus_ma: numOf(map['power.cp.ibus_ma']),
        input_mw: numOf(map['power.cp.input_mw'])
      }
    };
    if (!anyVal(power.battery.soc, power.battery.voltage_mv, power.battery.current_ma,
      power.battery.temp_c, power.battery.fcc_mah, power.battery.rm_mah,
      power.pmic.usbin, power.pmic.charging,
      power.charging.icl_ma, power.charging.fcc_ma, power.charging.active,
      power.cp.active, power.cp.input_mw)) power = null;

    /* ---- sensor：霍尔 / 运动 / Hub 有效值 / TSENS 片上温感 / PMIC ADC5 热敏 ----
     * 全部 22 个节点同属 group "sensor"：BASIC 2 个（hall.lid / hall.tablet），
     * DETAIL 20 个（motion 4 + hub 6 + tsens 4 + adc 4 + west 霍尔 2）。
     * 子域结构固定、字段缺数据即 null：消费方不需要判断"节点在不在"，只要看 null。 */
    var sensor = {
      hall: {
        lid: numOf(map['sensor.hall.lid']),
        tablet: numOf(map['sensor.hall.tablet']),
        wcover3: numOf(map['sensor.hall.wcover3']),
        wcover4: numOf(map['sensor.hall.wcover4'])
      },
      motion: {
        orient: strOf(map['sensor.motion.orient']),
        reports: numOf(map['sensor.motion.reports']),
        accelVec: strOf(map['sensor.accel.vec']),
        gyroVec: strOf(map['sensor.gyro.vec'])
      },
      hub: {
        alsLux: numOf(map['sensor.als.lux']),
        rearAlsLux: numOf(map['sensor.als.rear_lux']),
        magVec: strOf(map['sensor.mag.vec']),
        tempSocMc: numOf(map['sensor.temp.soc']),
        proxNear: numOf(map['sensor.prox.near']),
        baroPa: numOf(map['sensor.baro.pa'])
      },
      tsens: {
        cpuMc: numOf(map['sensor.tsens.cpu']),
        gpuMc: numOf(map['sensor.tsens.gpu']),
        ddrMc: numOf(map['sensor.tsens.ddr']),
        wlanMc: numOf(map['sensor.tsens.wlan'])
      },
      adc: {
        skinMc: numOf(map['sensor.adc.skin']),
        quietMc: numOf(map['sensor.adc.quiet']),
        pmicDieMc: numOf(map['sensor.adc.pmic_die']),
        chgTempMc: numOf(map['sensor.adc.chg_temp'])
      }
    };
    if (!anyVal(
      sensor.hall.lid, sensor.hall.tablet, sensor.hall.wcover3, sensor.hall.wcover4,
      sensor.motion.orient, sensor.motion.reports,
      sensor.motion.accelVec, sensor.motion.gyroVec,
      sensor.hub.alsLux, sensor.hub.rearAlsLux, sensor.hub.magVec, sensor.hub.tempSocMc,
      sensor.hub.proxNear, sensor.hub.baroPa,
      sensor.tsens.cpuMc, sensor.tsens.gpuMc, sensor.tsens.ddrMc, sensor.tsens.wlanMc,
      sensor.adc.skinMc, sensor.adc.quietMc, sensor.adc.pmicDieMc, sensor.adc.chgTempMc)) sensor = null;

    return {
      connected: true,
      ok: !!(src.ok !== false),
      platform: src.platform ? String(src.platform) : '',
      agent: meta.agent == null ? (src.agent ? String(src.agent) : '') : String(meta.agent),
      ts: src.ts || 0,
      uptime_s: sys.uptime_s,
      nodes: nodes,
      map: map,
      sys: sys,
      cpu: cpu,
      cpuInfo: cpuInfo,
      mem: mem,
      gpu: gpu,
      vpu: vpu,
      disp: disp,
      power: power,
      sensor: sensor,
      groups: groups
    };
  }

  /* 离线态：与在线态完全同形，消费方无需分支 */
  function offline(agent) {
    return {
      connected: false,
      ok: false,
      platform: '',
      agent: agent == null ? '' : String(agent),
      ts: 0,
      uptime_s: null,
      nodes: [],
      map: Object.create(null),
      sys: { board: null, soc: null, os: null, uptime_s: null },
      cpu: [],
      cpuInfo: { model: null, count: null },
      mem: null,
      gpu: null,
      vpu: null,
      disp: null,
      power: null,
      sensor: null,
      groups: Object.create(null)
    };
  }

  /* --------------------------------------------------------- 状态与派发 */

  var state = offline('');
  var subs = [];

  function domainValue(hw, domain) {
    hw = hw || state;
    if (domain === 'all') return hw;
    for (var i = 0; i < DOMAINS.length; i++) {
      if (DOMAINS[i] === domain) return hw[domain];
    }
    if (hw.groups && hw.groups[domain] !== undefined) return hw.groups[domain];
    return null;
  }

  /* 简单序列化脏检查：同一域序列化不变 → 不回调。
     'all' 不参与 ts/nodes（每轮都变），只跟真正的硬件内容变化。 */
  function sigOf(hw, domain) {
    if (!hw) return '';
    try {
      if (domain === 'all') {
        return JSON.stringify([hw.connected, hw.ok, hw.platform, hw.sys, hw.cpu, hw.cpuInfo,
          hw.mem, hw.gpu, hw.vpu, hw.disp, hw.power, hw.sensor, hw.groups]);
      }
      return JSON.stringify(domainValue(hw, domain));
    } catch (e) {
      return '';
    }
  }

  function emit() {
    if (!subs.length) return;
    var list = subs.slice();
    for (var i = 0; i < list.length; i++) {
      var sub = list[i];
      var sig = sigOf(state, sub.domain);
      if (sub.sig === sig) continue;
      sub.sig = sig;
      try {
        sub.fn(domainValue(state, sub.domain), state);
      } catch (e) {
        if (global.console && console.warn) console.warn('[HwStore] 订阅回调异常 · ' + sub.domain, e);
      }
    }
  }

  /* 一次拉取 → 分割 → 设置当前态 → 脏检查派发 */
  function ingest(raw, meta) {
    state = split(raw, meta);
    emit();
    return state;
  }

  function setOffline(agent) {
    state = offline(agent);
    emit();
    return state;
  }

  function get() { return state; }

  function getDomain(name) { return domainValue(state, name == null ? 'all' : String(name)); }

  /* 订阅：domain = 'all' | 域 | group 名；首次订阅立刻回调一次；返回取消函数 */
  function on(domain, fn) {
    if (typeof fn !== 'function') return function () {};
    var name = domain == null ? 'all' : String(domain);
    var sub = { domain: name, fn: fn, sig: undefined };
    subs.push(sub);
    try {
      fn(domainValue(state, name), state);
    } catch (e) {
      if (global.console && console.warn) console.warn('[HwStore] 首次回调异常 · ' + name, e);
    }
    sub.sig = sigOf(state, name);
    return function off() {
      var i = subs.indexOf(sub);
      if (i >= 0) subs.splice(i, 1);
    };
  }

  global.HwStore = {
    version: '1.1.0',
    domains: DOMAINS.slice(),
    split: split,
    offline: offline,
    ingest: ingest,
    setOffline: setOffline,
    get: get,
    getDomain: getDomain,
    on: on
  };
})(window);
