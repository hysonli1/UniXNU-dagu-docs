/* dagu Hardware Lab — shell: registry / router / telemetry / log drawer / caps matrix
 * Exposes window.DaguLab immediately (before mod-video.js & mod-hardware.js load).
 */
(function () {
  'use strict';

  /* ------------------------------------------------------------- utils */
  var $ = function (s, r) { return (r || document).querySelector(s); };
  var $$ = function (s, r) { return Array.prototype.slice.call((r || document).querySelectorAll(s)); };

  function esc(v) {
    return String(v == null ? '' : v).replace(/[&<>"']/g, function (c) {
      return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
    });
  }
  function pad2(n) { return n < 10 ? '0' + n : '' + n; }
  function clock(t) {
    var d = new Date(t);
    return pad2(d.getHours()) + ':' + pad2(d.getMinutes()) + ':' + pad2(d.getSeconds());
  }
  function stamp() {
    var d = new Date();
    return d.getFullYear() + pad2(d.getMonth() + 1) + pad2(d.getDate()) + '-' + pad2(d.getHours()) + pad2(d.getMinutes());
  }
  function n(v) { return v == null ? '--' : v; }
  function pct(v) { return Math.max(0, Math.min(100, Math.round(Number(v) || 0))); }

  var PILL = { idle: '未测', running: '运行中', pass: 'PASS', fail: 'FAIL' };
  var STATES = { idle: 1, running: 1, pass: 1, fail: 1 };
  var VF_MIN = 240;   /* VPU OPP0 */
  var VF_MAX = 444;   /* VPU OPP3 */

  /* ------------------------------------------------------------- state */
  var S = {
    modules: [],
    byId: Object.create(null),
    status: Object.create(null),
    logs: [],
    tele: null,
    teleOn: true,
    teleTimer: 0,
    teleFails: 0,
    teleBackoff: false,
    teleOpen: false,
    teleEverOk: false,
    agent: '',
    hw: null,
    hwBase: null,
    hwNode: null,
    hwSig: '',
    hwAgent: false,
    booted: false,
    current: null,
    viewsEl: null,
    caps: null,
    sheet: null,
    hashAt: 0,
    codecPromise: null
  };

  /* ------------------------------------------------------- module model */
  function registerModule(def) {
    if (!def || !def.id) {
      console.warn('[dagu] registerModule needs an id', def);
      return DaguLab;
    }
    var mod = {
      id: String(def.id),
      name: String(def.name || def.id),
      icon: String(def.icon || '🧩'),
      driver: String(def.driver || ''),
      order: Number(def.order) || 50,
      card: def.card !== false,
      mount: typeof def.mount === 'function' ? def.mount : null,
      onShow: typeof def.onShow === 'function' ? def.onShow : null,
      onHide: typeof def.onHide === 'function' ? def.onHide : null,
      mounted: false
    };
    var prev = S.byId[mod.id];
    if (prev) {
      var old = document.getElementById('view-' + mod.id);
      if (old && old.parentNode) old.parentNode.removeChild(old);
      mod.mounted = false;
      for (var k in mod) prev[k] = mod[k];
    } else {
      S.modules.push(mod);
      S.byId[mod.id] = mod;
    }
    S.modules.sort(function (a, b) {
      return a.order - b.order || String(a.name).localeCompare(String(b.name));
    });
    if (S.booted) {
      buildViews();
      renderNav();
      renderCards();
    }
    return DaguLab;
  }

  function bodyOf(id) {
    var view = document.getElementById('view-' + id);
    return view ? view.querySelector('.mod-body') : null;
  }

  function hook(id, name) {
    var mod = S.byId[id];
    if (!mod || typeof mod[name] !== 'function') return;
    try {
      mod[name](bodyOf(id), DaguLab);
    } catch (err) {
      log(id, name + ' 失败 ' + (err && err.message || err), 'error');
    }
  }

  /* -------------------------------------------------------- status pill */
  function setStatus(modId, state, summary) {
    var id = String(modId || '');
    var st = STATES[state] ? state : 'idle';
    S.status[id] = { state: st, summary: summary == null ? '' : String(summary), t: Date.now() };
    paintStatus(id);
    return DaguLab;
  }

  function paintStatus(id) {
    var st = S.status[id] || { state: 'idle', summary: '' };
    var label = PILL[st.state] || PILL.idle;
    $$('.card').forEach(function (card) {
      if (card.getAttribute('data-id') !== id) return;
      var pill = card.querySelector('.pill');
      if (pill) { pill.className = 'pill ' + st.state; pill.textContent = label; }
      var sum = card.querySelector('.c-sum');
      if (sum) sum.textContent = st.summary || label;
    });
    $$('[data-pill]').forEach(function (pill) {
      if (pill.getAttribute('data-pill') !== id) return;
      pill.className = 'pill ' + st.state;
      pill.textContent = label;
    });
  }

  /* -------------------------------------------------------------- logging */
  var postBuf = [];
  var postTimer = 0;

  /* accept info | pass | ok | warn | warning | err | error */
  function normLevel(v) {
    switch (String(v || 'info').toLowerCase()) {
      case 'err':
      case 'error': return 'error';
      case 'pass':
      case 'ok': return 'pass';
      case 'warn':
      case 'warning': return 'warn';
      default: return 'info';
    }
  }

  function log(modId, msg, level) {
    var lvl = normLevel(level);
    var item = { t: Date.now(), mod: String(modId || 'app'), msg: String(msg == null ? '' : msg), level: lvl };
    S.logs.push(item);
    if (S.logs.length > 600) S.logs.splice(0, S.logs.length - 600);
    paintLogLine(item);
    if ($('#logDrawer') && $('#logDrawer').classList.contains('open')) paintLogList();
    else updateLogToggle();
    queuePost(item);
    return DaguLab;
  }

  function updateLogToggle() {
    var btn = $('#btnLogToggle');
    var d = $('#logDrawer');
    if (!btn || !d) return;
    btn.textContent = (d.classList.contains('open') ? '收起' : '展开') + '(' + S.logs.length + ')';
  }

  function queuePost(item) {
    postBuf.push('[' + clock(item.t) + '] [' + item.mod + '] ' + item.level.toUpperCase() + ' ' + item.msg);
    if (postBuf.length >= 24) flushPost();
    else if (!postTimer) postTimer = setTimeout(flushPost, 300);
  }

  function flushPost() {
    if (postTimer) { clearTimeout(postTimer); postTimer = 0; }
    if (!postBuf.length) return;
    var body = postBuf.join('\n');
    postBuf = [];
    try {
      if (navigator.sendBeacon) {
        navigator.sendBeacon('/__log', new Blob([body], { type: 'text/plain;charset=UTF-8' }));
      } else {
        fetch('/__log', {
          method: 'POST', body: body, keepalive: true,
          headers: { 'Content-Type': 'text/plain;charset=UTF-8' }
        }).catch(function () {});
      }
    } catch (e) { /* console only */ }
  }

  function paintLogLine(item) {
    var line = $('#logLine');
    if (!line) return;
    line.className = 'logline' + (item.level === 'error' ? ' err' : ' ' + item.level);
    line.textContent = clock(item.t) + '  ' + item.mod + ' · ' + item.msg;
  }

  function paintLogList() {
    var box = $('#logList');
    if (!box) return;
    box.innerHTML = S.logs.map(function (l) {
      return '<div class="logrow ' + esc(l.level) + '"><span class="lt">' + clock(l.t) +
        '</span><span class="lm">' + esc(l.mod) + '</span><span class="lx">' + esc(l.msg) + '</span></div>';
    }).join('');
    box.scrollTop = box.scrollHeight;
    updateLogToggle();
  }

  function toggleLogDrawer(force) {
    var d = $('#logDrawer');
    var open = typeof force === 'boolean' ? force : !d.classList.contains('open');
    d.classList.toggle('open', open);
    paintLogList();
  }

  /* ------------------------------------------------------------ telemetry */
  /* 全本地采集：直接请求板内 dagu-diagd（默认 127.0.0.1:8766）。
     绝不回落到远端网页服务器的 /api/telemetry；读不到就留空（--）。 */

  var AGENT_DEFAULT = 'http://127.0.0.1:8766';
  var AGENT_TMO = 1500;

  function queryParam(k) {
    var m = new RegExp('[?&]' + k + '=([^&]*)').exec(location.search || '');
    if (!m) return '';
    try { return decodeURIComponent(m[1].replace(/\+/g, ' ')); } catch (e) { return m[1]; }
  }

  function trimSlash(u) { return String(u || '').replace(/\/+$/, ''); }

  /* ?agent=http://... 覆写 → 同时写入 localStorage['dagu.agent']（Mac/ADB 调试） */
  function resolveAgent() {
    var q = queryParam('agent');
    if (q) {
      S.agent = trimSlash(q);
      try { localStorage.setItem('dagu.agent', S.agent); } catch (e) { /* 隐私模式 */ }
      return S.agent;
    }
    var ls = '';
    try { ls = localStorage.getItem('dagu.agent') || ''; } catch (e) { /* 忽略 */ }
    S.agent = trimSlash(ls) || AGENT_DEFAULT;
    return S.agent;
  }

  function getAgentUrl() { return S.agent || resolveAgent(); }

  function numOf(v) {
    if (v === undefined || v === null || v === '') return null;
    var x = Number(v);
    return isFinite(x) ? x : null;
  }

  /* 统一本机代理请求：默认 1.5s 超时、不带 credentials；
     调用方可在 onHide() 里 abort 自己的 ctrl（日志模块用）。 */
  async function agentFetch(path, opts) {
    opts = opts || {};
    var ctrl = opts.ctrl || (typeof AbortController !== 'undefined' ? new AbortController() : null);
    var timer = 0;
    if (ctrl && opts.timeout !== 0) {
      timer = setTimeout(function () { try { ctrl.abort(); } catch (e) { /* 忽略 */ } },
        opts.timeout || AGENT_TMO);
    }
    try {
      var r = await fetch(getAgentUrl() + path, {
        method: opts.method || 'GET',
        cache: 'no-store',
        credentials: 'omit',
        mode: 'cors',
        headers: opts.headers,
        body: opts.body,
        signal: ctrl ? ctrl.signal : undefined
      });
      var ct = (r.headers && r.headers.get && r.headers.get('content-type')) || '';
      var data = ct.indexOf('json') >= 0 ? await r.json() : await r.text();
      if (!r.ok) {
        var err = new Error('HTTP ' + r.status);
        err.status = r.status;
        err.data = data;
        throw err;
      }
      return data;
    } finally {
      if (timer) clearTimeout(timer);
    }
  }

  /* 硬件信息分割层：一次 /api/nodes → HwStore 标准硬件域（js/hw-store.js，index.html 先加载）。
     本文件不再手工扫描节点；S.tele 始终指向 HwStore.get()，离线态由 HwStore.offline() 同形提供。 */
  var Hw = window.HwStore;
  if (!Hw) console.error('[dagu] 缺少 js/hw-store.js（必须在 app.js 之前加载）');

  function getTelemetry() { return Hw ? Hw.get() : S.tele; }

  /* telemetry subscribers: mod-video/mod-hardware 读实时 VPU/GPU，无需轮询 */
  var teleSubs = [];

  function onTelemetry(fn) {
    if (typeof fn !== 'function') return function () {};
    teleSubs.push(fn);
    if (S.tele) {
      try { fn(S.tele); } catch (e) { log('app', '遥测回调异常 ' + (e && e.message || e), 'error'); }
    }
    return function () {
      var i = teleSubs.indexOf(fn);
      if (i >= 0) teleSubs.splice(i, 1);
    };
  }

  function emitTelemetry(t) {
    if (!teleSubs.length) return;
    teleSubs.slice().forEach(function (fn) {
      try { fn(t); } catch (e) { log('app', '遥测回调异常 ' + (e && e.message || e), 'error'); }
    });
  }

  async function jsonGet(url) {
    var ctrl = typeof AbortController !== 'undefined' ? new AbortController() : null;
    var timer = setTimeout(function () { if (ctrl) ctrl.abort(); }, 4500);
    try {
      var r = await fetch(url, { cache: 'no-store', signal: ctrl ? ctrl.signal : undefined });
      if (!r.ok) throw new Error('HTTP ' + r.status);
      return await r.json();
    } finally {
      clearTimeout(timer);
    }
  }

  /* Safari HTTPS 拦截 http://127.0.0.1:8766（Mixed Content）时，非 Android 端自动依次探测：
     1) http://localhost:8766  2) 同源 /agent（Mac USB iproxy 透传，避免混用 Android 端） */
  var safariFallbackTried = false;
  async function trySafariHttpsFallback() {
    if (safariFallbackTried) return false;
    if (location.protocol !== 'https:' || isAndroid()) return false;
    if (getAgentUrl() !== AGENT_DEFAULT) return false;
    safariFallbackTried = true;
    var candidates = [
      { url: 'http://localhost:8766', label: 'http://localhost:8766' },
      { url: location.origin + '/agent', label: '同源代理 /agent' }
    ];
    for (var i = 0; i < candidates.length; i++) {
      var c = candidates[i];
      var ctrl = typeof AbortController !== 'undefined' ? new AbortController() : null;
      var t = setTimeout(function () { if (ctrl) ctrl.abort(); }, 1200);
      try {
        var r = await fetch(c.url + '/api/health', {
          cache: 'no-store', credentials: 'omit',
          signal: ctrl ? ctrl.signal : undefined
        });
        clearTimeout(t);
        if (r.ok) {
          var j = await r.json();
          if (j && j.ok) {
            S.agent = c.url;
            log('app', 'Safari HTTPS 拦截 127.0.0.1，已自动切换 → ' + c.label, 'ok');
            return true;
          }
        }
      } catch (e) {
        clearTimeout(t);
      }
    }
    return false;
  }

  async function pollTelemetry() {
    if (!S.teleOn) return null;
    var ok = false;
    try {
      var raw;
      try {
        raw = await agentFetch('/api/nodes');
      } catch (e0) {
        if (e0 && e0.name === 'TypeError' && await trySafariHttpsFallback()) {
          raw = await agentFetch('/api/nodes');
        } else {
          throw e0;
        }
      }
      var t = Hw.ingest(raw, { agent: getAgentUrl() });
      S.tele = t;
      syncNodeProfile(t.map);
      ok = true;
      if (!S.teleFails && !S.teleBackoff && !S.teleEverOk) {
        S.teleEverOk = true;
        log('app', '本机节点已连 · ' + getAgentUrl() + ' · ' + t.nodes.length + ' 节点', 'ok');
      }
      paintTelemetry(t);
      emitTelemetry(t);
      var dot = $('#teleDot');
      if (dot) dot.className = 'dot ok live';
    } catch (err) {
      if (S.teleFails === 0) {
        log('app', '本机节点失败 · ' + (err && err.name ? err.name + ': ' : '') + (err && err.message || err), 'warn');
      }
      var off = Hw.setOffline(getAgentUrl());
      S.tele = off;
      syncNodeProfile(null);
      paintTelemetry(off);
      emitTelemetry(off);
      var d2 = $('#teleDot');
      if (d2) d2.className = 'dot bad';
    }
    noteTele(ok);
    return S.tele;
  }

  /* ------- 遥测退避：连续 3 次未连 → 15s 慢轮询 + 「重连」入口，避免 Android 刷屏 ---- */
  var TELE_PERIOD = 2000, TELE_BACKOFF = 15000, TELE_FAIL_MAX = 3;

  function noteTele(ok) {
    if (ok) {
      var wasOff = S.teleFails >= TELE_FAIL_MAX || S.teleBackoff;
      S.teleFails = 0;
      S.teleOpen = false;
      if (S.teleBackoff) {
        S.teleBackoff = false;
        if (S.teleOn && !document.hidden) startTeleTimer();
      }
      renderTelePanel();
      if (wasOff) log('app', '本机节点已连', 'ok');
      return;
    }
    S.teleFails++;
    if (!S.teleBackoff && S.teleFails >= TELE_FAIL_MAX) {
      S.teleBackoff = true;
      stopTeleTimer();
      if (S.teleOn && !document.hidden) S.teleTimer = setInterval(pollTelemetry, TELE_BACKOFF);
      log('app', '本机节点未开启 · 退避 ' + (TELE_BACKOFF / 1000) + 's', 'warn');
    }
    renderTelePanel();
  }

  function reconnectTele() {
    S.teleFails = 0;
    S.teleBackoff = false;
    S.teleEverOk = false;
    if (!S.teleOn) { setTelemetry(true); renderTelePanel(); return S.tele; }
    var p = pollTelemetry();
    if (!document.hidden) startTeleTimer();
    renderTelePanel();
    log('app', '本机节点重连 · ' + getAgentUrl(), 'info');
    return p;
  }

  /* Android 未连本机代理：一键复制 Termux 自启命令（host 动态取 location.host） */
  function isAndroid() {
    var ua = navigator.userAgent || '';
    if (/Android/i.test(ua)) return true;
    var uad = navigator.userAgentData;
    if (uad && /Android/i.test(uad.platform || '')) return true;
    if (/Linux/i.test(ua) && (navigator.maxTouchPoints || 0) > 0) return true;
    return false;
  }

  function termuxCmd() {
    var host = location.host || '127.0.0.1:8765';
    return 'curl -s http://' + host + '/android-diagd.py -o android-diagd.py && python android-diagd.py';
  }

  /* 未连 → 面板收起为 1 行极简条；连上自动展开 */
  var telePanelKey = '';

  function renderTelePanel() {
    var panel = $('#telePanel');
    if (!panel) return;
    var off = !S.teleOn || !(S.tele && S.tele.connected);
    var expanded = !off || S.teleOpen;
    var needCmd = isAndroid() && S.teleOn && off;
    var key = (off ? 1 : 0) + '|' + (expanded ? 1 : 0) + '|' + (S.teleOn ? 1 : 0) + '|' +
      (S.teleBackoff ? 1 : 0) + '|' + (S.tele ? 1 : 0) + '|' + (S.tele && S.tele.connected ? 1 : 0) +
      '|' + (needCmd ? 1 : 0);
    if (telePanelKey === key) return;
    telePanelKey = key;

    var wrap = $('#teleGrid'), strip = $('#teleStrip'), head = $('#teleHead');
    var re1 = $('#btnTeleRe'), ex = $('#btnTeleExpand');
    var cmdBtn = $('#btnTermux');
    if (cmdBtn) {
      cmdBtn.hidden = !needCmd;
      cmdBtn.title = needCmd ? termuxCmd() : '';
    }
    if (wrap) wrap.hidden = !expanded;
    if (head) head.hidden = !expanded;
    if (strip) strip.hidden = !off;
    panel.classList.toggle('tele-off', off);
    panel.classList.toggle('tele-collapsed', !expanded);
    var k = strip ? strip.querySelector('.ts-k') : null;
    if (k) {
      k.textContent = !S.teleOn ? '本机硬件节点：已关闭'
        : (off ? (S.teleBackoff || S.teleFails >= TELE_FAIL_MAX
          ? '本机硬件节点：未开启 · 浏览器沙箱无法直读 /sys 频点，需本机代理或 APK'
          : '本机硬件节点：连接中') : '本机硬件节点：已连');
      if (k) k.title = k.textContent;
    }
    if (ex) ex.textContent = S.teleOpen ? '收起' : '展开';
    if (re1) re1.hidden = !S.teleBackoff;
  }

  var TELE_CELLS = [
    { id: 'gpu', label: 'GPU', tag: 'OFF', bar: 'g' },
    { id: 'vpu', label: 'VPU', tag: '--', bar: 'o' },
    { id: 'dpu', label: 'DPU', tag: '--', bar: 'g' },
    { id: 'mem', label: '内存', tag: 'MB', bar: '' }
  ];
  /* 电池格：只有本机节点给出 power.battery 才插入（Android/桌面无电池数据 → 整格不渲染） */
  var BAT_CELL = { id: 'bat', label: '电池', tag: '--', bar: 'g' };

  function teleCellHtml(c) {
    return '<div class="tcell" data-tc="' + c.id + '">' +
      '<div class="t-top"><span class="t-label">' + esc(c.label) +
      '</span><span class="t-tag" data-tag="' + c.id + '">' + esc(c.tag) + '</span></div>' +
      '<div class="t-val"><b data-v="' + c.id + '">--</b><i data-u="' + c.id + '"></i></div>' +
      '<div class="t-meta" data-m="' + c.id + '">--</div>' +
      (c.bar ? '<div class="t-bar ' + c.bar + '"><span data-p="' + c.id + '"></span></div>' : '') +
      '</div>';
  }

  /* 惰性增删电池格：数据消失时连 DOM 一起移除，并清掉该格绘制缓存 */
  function ensureBatCell(present) {
    var box = $('#teleCells');
    if (!box) return;
    var has = !!$('[data-tc="bat"]', box);
    if (present === has) return;
    if (present) {
      box.insertAdjacentHTML('beforeend', teleCellHtml(BAT_CELL));
    } else {
      var cellEl = $('[data-tc="bat"]', box);
      if (cellEl && cellEl.parentNode) cellEl.parentNode.removeChild(cellEl);
    }
    ['v', 'u', 'm', 'w', 't', 'tc'].forEach(function (k) { delete paintCache['bat.' + k]; });
  }

  /* 电池/电源格：soc% · 电压 V · 电流 mA · 温度 °C · 充电 ICL mA */
  function paintBattery(hw) {
    var p = hw.power;
    var b = p && p.battery ? p.battery : null;
    var has = !!(b && (b.soc != null || b.voltage_mv != null || b.current_ma != null || b.temp_c != null));
    ensureBatCell(has);
    if (!has) return;
    var chg = p.charging || {};
    var pmic = p.pmic || {};
    var cp = p.cp || {};
    var cpActive = cp.active != null ? Number(cp.active) : 0;
    var isChg = cpActive > 0 || pmic.charging === 1 || pmic.charging === true;
    var hasUsb = cpActive > 0 || pmic.usbin === 1 || pmic.usbin === true;
    var tag = cpActive >= 2 ? 'CP×2' : (cpActive === 1 ? 'CP×1' :
      (isChg ? 'CHG' : (hasUsb ? (b.soc != null && b.soc >= 100 ? 'FULL' : 'USB') : 'BAT')));
    var tagCls = (isChg || hasUsb) ? 'on' : 'off';
    var parts = [];
    if (b.voltage_mv != null) parts.push((b.voltage_mv / 1000).toFixed(2) + ' V');
    if (b.current_ma != null) {
      var ma = Number(b.current_ma);
      parts.push((ma > 0 ? '+' : '') + ma + ' mA');
    }
    if (b.voltage_mv != null && b.current_ma != null) {
      var w = (Number(b.voltage_mv) * Number(b.current_ma)) / 1000000;
      parts.push((w >= 0.05 ? '+' : (w <= -0.05 ? '-' : '')) + Math.abs(w).toFixed(1) + ' W');
    }
    if (cpActive > 0 && cp.input_mw != null && Number(cp.input_mw) > 0) {
      parts.push('IN ' + (Number(cp.input_mw) / 1000).toFixed(1) + ' W');
    }
    if (b.temp_c != null) parts.push(Number(b.temp_c).toFixed(1) + ' °C');
    if (chg.icl_ma != null && cpActive === 0) parts.push('ICL ' + chg.icl_ma + ' mA');
    cell('bat', b.soc == null ? '--' : b.soc, '%',
      parts.length ? parts.join(' · ') : '--',
      b.soc == null ? 0 : b.soc, tag, tagCls);
  }

  function buildTelemetry() {
    var cells = $('#teleCells');
    var row = $('#teleCpu');
    if (!cells || !row) return;
    paintCache = Object.create(null);
    coreCache = { key: null, max: 0 };
    row.innerHTML = '';
    cells.innerHTML = TELE_CELLS.map(teleCellHtml).join('');
    paintCoreRow(null);
  }

  /* 逐核 CPU 条：任意核数自适应，每核仅 C<n> + 频点（无 mV） */
  var coreCache = { key: null, max: 0 };

  var CORE_SVG = '<svg class="tc-ico" viewBox="0 0 16 16" width="13" height="13" aria-hidden="true">' +
    '<rect x="4.3" y="4.3" width="7.4" height="7.4" rx="1.3" fill="currentColor"/>' +
    '<g stroke="currentColor" stroke-width="1.1" stroke-linecap="round" fill="none">' +
    '<path d="M6 2.1v1.6M10 2.1v1.6M6 12.3v1.6M10 12.3v1.6M2.1 6h1.6M2.1 10h1.6M12.3 6h1.6M12.3 10h1.6"/>' +
    '</g></svg>';

  function coreChips(list) {
    var row = $('#teleCpu');
    if (!row) return;
    if (list.length) {
      row.innerHTML = list.map(function (c) {
        return '<div class="tcore" data-core="' + c.core + '" data-lv="0">' +
          '<span class="tc-top">' + CORE_SVG + '<span class="tc-k">C' + c.core + '</span></span>' +
          '<span class="tc-v" data-cv="' + c.core + '">--</span>' +
          '<i class="tc-u">MHz</i>' +
          '<span class="tc-bar"><b data-cb="' + c.core + '"></b></span></div>';
      }).join('');
    } else {
      row.innerHTML = '<div class="tcore tcore-na">' +
        '<span class="tc-top">' + CORE_SVG + '<span class="tc-k">CPU</span></span>' +
        '<span class="tc-v">--</span><i class="tc-u">MHz</i>' +
        '<span class="tc-bar"><b></b></span></div>';
    }
  }

  function paintCoreRow(t) {
    var row = $('#teleCpu');
    if (!row) return;
    var list = (t && t.connected && t.cpu) ? t.cpu : [];

    if (!list.length) {
      if (coreCache.key) {
        /* 曾连上：保留逐核布局，只把值清成 --（掉线不跳版） */
        $$('[data-cv]', row).forEach(function (v) {
          if (v.textContent !== '--') v.textContent = '--';
        });
        $$('[data-cb]', row).forEach(function (b) { b.style.width = '0%'; });
        $$('.tcore[data-core]', row).forEach(function (c) {
          if (c.getAttribute('data-lv') !== '0') c.setAttribute('data-lv', '0');
        });
        return;
      }
      if (coreCache.key !== '') { coreCache.key = ''; coreCache.max = 0; coreChips([]); }
      return;
    }

    var key = list.map(function (c) { return c.core; }).join(',');
    if (coreCache.key !== key) {
      coreCache.key = key;
      coreChips(list);
    }
    var max = 0;
    list.forEach(function (c) { if (c.mhz > max) max = c.mhz; });
    coreCache.max = max;

    list.forEach(function (c) {
      var v = row.querySelector('[data-cv="' + c.core + '"]');
      if (v && v.textContent !== String(c.mhz)) v.textContent = String(c.mhz);
      var b = row.querySelector('[data-cb="' + c.core + '"]');
      if (b) {
        var w = max > 0 ? Math.round((c.mhz / max) * 100) : 0;
        if (b.style.width !== w + '%') b.style.width = w + '%';
      }
      var chip = row.querySelector('.tcore[data-core="' + c.core + '"]');
      if (chip) {
        var ratio = max > 0 ? c.mhz / max : 0;
        var lv = ratio < 0.5 ? '0' : (ratio < 0.85 ? '1' : '2');
        if (chip.getAttribute('data-lv') !== lv) chip.setAttribute('data-lv', lv);
      }
    });
  }

  /* dirty-check: only touch the DOM when a value actually changed */
  var paintCache = Object.create(null);

  function put(key, val, apply) {
    if (paintCache[key] === val) return;
    paintCache[key] = val;
    apply(val);
  }

  function cell(key, val, unit, meta, percent, tagText, tagCls) {
    var v = $('[data-v="' + key + '"]');
    var u = $('[data-u="' + key + '"]');
    var m = $('[data-m="' + key + '"]');
    var bar = $('[data-p="' + key + '"]');
    var tag = $('[data-tag="' + key + '"]');
    if (v) put(key + '.v', String(val), function (x) { v.textContent = x; });
    if (u) put(key + '.u', unit || '', function (x) { u.textContent = x; });
    if (m) put(key + '.m', meta == null ? '' : String(meta), function (x) { m.textContent = x; });
    if (bar) put(key + '.w', pct(percent), function (x) { bar.style.width = x + '%'; });
    if (tag && tagText != null) {
      put(key + '.t', String(tagText), function (x) { tag.textContent = x; });
      put(key + '.tc', 't-tag' + (tagCls ? ' ' + tagCls : ''), function (x) { tag.className = x; });
    }
  }

  function paintTelemetry(t) {
    var ok = !!(t && t.connected);
    var tp = $('#tDot');
    var tm = $('#tMsg');
    paintCoreRow(t);
    renderTelePanel();
    var dpuCell = $('[data-tc="dpu"]');
    if (dpuCell) dpuCell.classList.remove('low');
    if (tm) tm.classList.remove('low');

    if (!ok) {
      ensureBatCell(false);
      if (tp) tp.className = 'dot bad';
      if (tm) tm.textContent = S.teleOn ? '未开启' : '已关闭';
      cell('gpu', '--', 'MHz', 'on -- · err --', 0, 'OFF', 'off');
      cell('vpu', '--', 'MHz', 'OPP -- · 解 -- / 编 --', 0, '--');
      cell('dpu', '--', 'Hz', '背光 --', 0, '--');
      cell('mem', '--', 'MB', '常驻 --', 0, '--');
      return;
    }

    if (tp) tp.className = 'dot ok live';
    if (tm) tm.textContent = '2s · up ' + (t.uptime_s == null ? '--' : Math.round(t.uptime_s)) + 's';
    paintBattery(t);

    var g = t.gpu;
    if (g) {
      var gOn = g.active === 1 || g.active === true;
      cell('gpu', n(g.mhz), 'MHz', (gOn ? 'ON' : 'OFF') + ' · err ' + n(g.errs),
        gOn ? 100 : 0, gOn ? 'ON' : 'OFF', gOn ? 'on' : 'off');
    } else {
      cell('gpu', '--', 'MHz', 'on -- · err --', 0, 'OFF', 'off');
    }

    /* VPU (IRIS2): live OPP frequency 240/338/366/444 MHz + 帧计数 */
    var v = t.vpu;
    if (v && v.mhz != null) {
      var vp = ((v.mhz - VF_MIN) / (VF_MAX - VF_MIN)) * 100;
      var oppLabel = v.opp == null ? 'OPP --' : 'OPP' + v.opp + (v.opp_name ? ' ' + v.opp_name : '');
      var vOn = v.active === 1 || v.active === true;
      cell('vpu', v.mhz, 'MHz', oppLabel + ' · 解' + n(v.dec_frames) + ' / 编' + n(v.enc_frames),
        vp, vOn ? 'ON' : (v.active == null ? '--' : 'OFF'), vOn ? 'on' : 'off');
    } else {
      cell('vpu', '--', 'MHz', 'OPP -- · 解 -- / 编 --', 0, '--');
    }

    var d = t.disp || {};
    var mem = t.mem || {};
    var lowMem = mem.free_mb != null && mem.free_mb < 400;
    if (dpuCell) dpuCell.classList.toggle('low', lowMem);
    if (tm) tm.classList.toggle('low', lowMem);

    var blPct = d.bl_pct != null ? Math.max(0, Math.min(100, Math.round(Number(d.bl_pct)))) : null;
    var blMeta = blPct != null
      ? ('背光 ' + blPct + '%' +
        (d.bl_level != null ? ' (' + d.bl_level + (d.bl_max != null ? '/' + d.bl_max : '') + ')' : ''))
      : (d.bl_level != null ? ('背光 ' + d.bl_level) : '背光 --');
    var blTag = blPct != null ? (blPct + '%') : (d.bl_level != null ? String(d.bl_level) : '--');
    cell('dpu', n(d.hz), 'Hz', blMeta, blPct == null ? 0 : blPct, blTag, blPct != null ? 'on' : '');
    cell('mem', n(mem.free_mb), 'MB', '常驻 ' + n(mem.wired_mb) + ' MB', 0,
      lowMem ? '低内存' : '可用', lowMem ? 'low' : '');
  }

  /* ------------------------------------------- hardware profile（硬件信息源层） */
  /* 两条独立路径：
     A 本机节点 sys.* / cpu.model / gpu.model / vpu.model / disp.model …
     B 浏览器原生探测 UA-CH + WebGL + hardwareConcurrency + deviceMemory + rAF
     原则：按实际硬件动态更新；没有就空着，绝不显示写死的错误型号。 */

  var hwSubs = [];
  var HW_FIELDS = ['board', 'soc', 'os', 'cpuModel', 'gpuModel', 'vpuModel', 'dispModel',
    'audioModel', 'touchModel', 'sensorModel', 'wifiModel'];

  function blankProfile() {
    return {
      ok: false, source: '', board: '', soc: '', os: '', cpuModel: '', cpuCount: 0,
      gpuModel: '', vpuModel: '', dispModel: '', audioModel: '', touchModel: '',
      sensorModel: '', wifiModel: '', memGb: 0, platform: '', rafHz: 0,
      secure: !!window.isSecureContext,
      screen: { w: screen.width, h: screen.height, dpr: window.devicePixelRatio || 1 },
      hasAgent: false, updatedAt: 0
    };
  }

  function getHardwareProfile() { return S.hw; }

  function onHardwareProfile(fn) {
    if (typeof fn !== 'function') return function () {};
    hwSubs.push(fn);
    if (S.hw) { try { fn(S.hw); } catch (e) { /* 忽略 */ } }
    return function () {
      var i = hwSubs.indexOf(fn);
      if (i >= 0) hwSubs.splice(i, 1);
    };
  }

  function strOf(v) { return v == null ? '' : String(v).trim(); }

  /* A + B 合并：节点优先，浏览器补空；节点掉线后自动回落到浏览器值 */
  function recomputeHardware() {
    var b = S.hwBase || blankProfile();
    var n = S.hwNode || {};
    var h = blankProfile();
    h.source = '';
    HW_FIELDS.forEach(function (k) {
      if (strOf(n[k])) { h[k] = strOf(n[k]); h.source += 'N'; }
      else if (strOf(b[k])) { h[k] = strOf(b[k]); h.source += 'B'; }
      else h[k] = '';
    });
    h.cpuCount = Number(n.cpuCount) || Number(b.cpuCount) || 0;
    h.memGb = Number(n.memGb) || Number(b.memGb) || 0;
    h.platform = strOf(b.platform);
    h.rafHz = Number(b.rafHz) || 0;
    h.hasAgent = !!(S.tele && S.tele.connected);
    h.ok = !!(h.board || h.cpuModel || h.gpuModel || h.vpuModel || h.cpuCount || h.os);
    S.hw = h;
    emitHardware();
  }

  function emitHardware() {
    var h = S.hw || blankProfile();
    h.updatedAt = Date.now();
    var sig = HW_FIELDS.map(function (k) { return h[k]; }).join('|') + '#' +
      h.cpuCount + '#' + h.memGb + '#' + h.rafHz + '#' + h.hasAgent;
    if (sig === S.hwSig) return;
    S.hwSig = sig;
    applyDrivers(h);
    paintHardwareCards();
    hwSubs.slice().forEach(function (fn) {
      try { fn(h); } catch (e) { log('app', '硬件档案回调异常 ' + (e && e.message || e), 'error'); }
    });
  }

  /* 模块副标题：有实际信息才显示，没有就空着 */
  function applyDrivers(h) {
    setDriver('decode', h.vpuModel);
    setDriver('encode', h.vpuModel);
    setDriver('gpu', [h.gpuModel, h.dispModel].filter(Boolean).join(' · '));
    setDriver('audio', h.audioModel);
    setDriver('touch', h.touchModel);
    setDriver('sensors', h.sensorModel);
    setDriver('wifi', h.wifiModel);
  }

  function setDriver(id, text) {
    var mod = S.byId[id];
    if (!mod) return;
    var t = strOf(text);
    if (mod.driver === t) return;
    mod.driver = t;
    var card = document.querySelector('.card[data-id="' + id + '"] .c-drv');
    if (card) card.textContent = t;
    var vh = document.querySelector('#view-' + id + ' .vh-drv');
    if (vh) vh.textContent = t;
    var ni = document.querySelector('.nav-item[data-id="' + id + '"] .ni-drv');
    if (ni) ni.textContent = t;
  }

  function cleanGpu(s, max) {
    var t = String(s || '');
    t = t.replace(/^ANGLE\s*\(/i, '');
    t = t.replace(/ANGLE Metal Renderer:\s*/i, '');
    t = t.replace(/Adreno\s*\(TM\)/gi, 'Adreno');
    t = t.replace(/,\s*(Direct3D|Vulkan|OpenGL|D3D|Unspecified)[^)]*\)?/i, '');
    t = t.replace(/\([^)]*\)/g, ' ');
    t = t.replace(/\s+/g, ' ').trim();
    var m = Math.max(8, max || 22);
    return t.length > m ? t.slice(0, m - 1) + '…' : t;
  }

  function uaAndroidModel(ua) {
    ua = String(ua || '');
    var m = /Android[^;]*;\s*([^;)]+?)\s+Build\//i.exec(ua);
    if (m) return m[1].trim();
    m = /Android[^;]*;\s*([^;)]+?)\)/i.exec(ua);   /* 部分 UA 省略 Build 段 */
    return m ? m[1].trim() : '';
  }

  /* 路径 B：浏览器原生独立探测（Android Chrome 可得真实机型） */
  async function loadBrowserProfile() {
    var b = S.hwBase || blankProfile();
    b.cpuCount = navigator.hardwareConcurrency || 0;
    b.memGb = Number(navigator.deviceMemory) || 0;
    b.secure = !!window.isSecureContext;
    var g = glInfo();
    if (g.ok) b.gpuModel = cleanGpu(g.renderer, 32);
    try {
      if (navigator.userAgentData && navigator.userAgentData.getHighEntropyValues) {
        var hv = await navigator.userAgentData.getHighEntropyValues(['model', 'platform', 'platformVersion']);
        if (hv && hv.model) b.board = String(hv.model);
        var pl = strOf(hv && hv.platform);
        var pv = strOf(hv && hv.platformVersion);
        if (pl) b.platform = pl + (pv ? ' ' + pv : '');
      }
    } catch (e) { /* 隐私模式或无 UA-CH */ }
    if (!b.board) b.board = uaAndroidModel(navigator.userAgent);
    if (!b.platform) {
      var am = /Android\s+([\d.]+)/i.exec(navigator.userAgent);
      if (am) b.platform = 'Android ' + am[1];
    }
    b.os = b.platform;
    S.hwBase = b;
    recomputeHardware();
  }

  function syncNodeProfile(map) {
    if (!map) S.hwNode = null;
    else {
      S.hwNode = {
        board: map['sys.board'], soc: map['sys.soc'], os: map['sys.os'],
        cpuModel: map['cpu.model'], gpuModel: map['gpu.model'], vpuModel: map['vpu.model'],
        dispModel: map['disp.model'], audioModel: map['audio.model'],
        touchModel: map['touch.model'], sensorModel: map['sensor.model'],
        wifiModel: map['wifi.model'],
        cpuCount: numOf(map['cpu.count']), memGb: numOf(map['mem.total_gb'])
      };
    }
    recomputeHardware();
  }

  /* 主页 4 张基础硬件卡：真实档案驱动，读不到省略 */
  function paintHardwareCards() {
    var h = S.hw || blankProfile();
    var dev = $('#b-dev'), devM = $('#b-dev-m');
    if (dev) dev.textContent = h.board || h.soc || '--';
    if (devM) devM.textContent = h.os || (h.hasAgent ? '本机节点' : '浏览器探测');

    var cp = $('#b-cpu'), cpM = $('#b-cpu-m');
    if (cp) cp.textContent = h.cpuModel || (h.cpuCount ? h.cpuCount + ' 核' : '--');
    if (cpM) cpM.textContent = [h.soc, h.memGb ? h.memGb + ' GB' : ''].filter(Boolean).join(' · ') || '--';

    var gv = $('#b-gpu'), gm = $('#b-gpu-m');
    if (gv) gv.textContent = h.gpuModel || '--';
    if (gm) {
      var sc = h.screen || { w: screen.width, h: screen.height, dpr: window.devicePixelRatio || 1 };
      gm.textContent = sc.w + '×' + sc.h + ' @' + sc.dpr + 'x' + (h.rafHz ? ' · rAF ' + h.rafHz + 'Hz' : '');
    }
  }

  /* ------------------------------------------- 节点 / 模块掩码 / RW 写入 */
  var MASK_BITS = [{ bit: 1, name: '基础' }, { bit: 2, name: '详尽' }, { bit: 4, name: '调试' }];

  function listOf(j) {
    if (!j) return [];
    var a = Array.isArray(j) ? j
      : (Array.isArray(j.nodes) ? j.nodes : (Array.isArray(j.list) ? j.list : []));
    return a.map(function (x) {
      if (!x) return null;
      if (typeof x === 'string') return { path: x };
      var p = x.path || x.name;
      if (!p) return null;
      return {
        path: p, group: x.group || '', module: x.module || x.group || '',
        value: x.value, unit: x.unit || '',
        perms: x.perms || x.perm || ''
      };
    }).filter(Boolean);
  }

  function masksOf(j) {
    var out = {};
    if (!j) return out;
    var m = j.masks || j.modules || j.mask || j;
    if (Array.isArray(m)) {
      m.forEach(function (x) {
        if (!x) return;
        var k = x.module || x.name || x.id;
        if (k) out[k] = Number(x.mask) || 0;
      });
      return out;
    }
    if (m && typeof m === 'object') {
      Object.keys(m).forEach(function (k) {
        if (k === 'ok' || k === 'ts') return;
        if (typeof m[k] === 'number') out[k] = m[k];
        else if (m[k] && typeof m[k].mask === 'number') out[k] = m[k].mask;
      });
    }
    return out;
  }

  /* 可复用节点面板：搜索 + 模块掩码 + 全量节点表 + RW 写入 */
  function nodesPanel(host) {
    if (!host) return null;
    host.innerHTML =
      '<div class="nd-bar">' +
      '<input type="search" class="node-q" placeholder="搜索节点：cpu. / gpu. / vpu. / disp. / power. / sensor. / mem.">' +
      '<button type="button" class="btn mini" data-np="refresh">刷新</button>' +
      '<span class="nd-meta" data-np="meta"></span></div>' +
      '<div class="nd-mask" data-np="mask"></div>' +
      '<div class="nd-table" data-np="table"><p class="nd-hint">读取中…</p></div>';

    var q = host.querySelector('.node-q');
    var maskBox = host.querySelector('[data-np="mask"]');
    var tblBox = host.querySelector('[data-np="table"]');
    var metaEl = host.querySelector('[data-np="meta"]');
    var st = { rows: [], masks: {}, busy: false };

    function localNodes() {
      var t = S.tele;
      if (!t || !t.connected || !t.nodes) return [];
      return t.nodes.map(function (nd) {
        return {
          path: nd.path, group: nd.group || '', module: nd.group || '',
          value: nd.value, unit: nd.unit || '', perms: ''
        };
      });
    }

    function renderMask() {
      var keys = Object.keys(st.masks);
      if (!keys.length) {
        /* 服务未提供 /api/mask 时才用节点分组兜底，避免伪造掩码模块 */
        st.rows.forEach(function (r) {
          if (r.module && keys.indexOf(r.module) < 0) keys.push(r.module);
        });
      }
      keys.sort();
      if (!keys.length) {
        maskBox.innerHTML = '<p class="nd-hint">本机服务未上报模块掩码（/api/mask）</p>';
        return;
      }
      maskBox.innerHTML = '<p class="nd-hint">模块掩码 基础 0x1 · 详尽 0x2 · 调试 0x4' +
        '（关闭「详尽」即隐藏 vpu 帧计数 / gpu fence）</p>' +
        keys.map(function (k) {
          var v = st.masks[k] == null ? 0 : st.masks[k];
          return '<div class="nd-mrow" data-mod="' + esc(k) + '"><b>' + esc(k) + '</b>' +
            MASK_BITS.map(function (b) {
              return '<label><input type="checkbox" data-bit="' + b.bit + '"' +
                ((v & b.bit) ? ' checked' : '') + '><span>' + b.name + '</span></label>';
            }).join('') + '</div>';
        }).join('');
    }

    function renderTable() {
      var qv = q && q.value ? String(q.value).trim().toLowerCase() : '';
      var rows = st.rows.filter(function (r) {
        return !qv || (r.path + ' ' + r.group + ' ' + (r.value == null ? '' : r.value) + ' ' + r.unit)
          .toLowerCase().indexOf(qv) >= 0;
      });
      var rw = st.rows.filter(function (r) { return r.perms === 'rw'; }).length;
      if (metaEl) metaEl.textContent = st.rows.length + ' 节点' + (rw ? ' · ' + rw + ' 可写' : '');
      if (!rows.length) {
        tblBox.innerHTML = '<p class="nd-hint">' +
          (st.rows.length ? '无匹配节点' : '未连接本机节点 ' + esc(getAgentUrl())) + '</p>';
        return;
      }
      tblBox.innerHTML = '<table class="cap-table node-table"><thead><tr><th>节点</th><th>组</th>' +
        '<th>值</th><th>单位</th><th>权限</th></tr></thead><tbody>' + rows.map(function (r) {
          var w = r.perms === 'rw'
            ? '<span class="nd-w"><input class="nd-in" data-wp="' + esc(r.path) + '" value="' +
              esc(r.value == null ? '' : r.value) + '"><button type="button" class="btn mini" data-wb="' +
              esc(r.path) + '">写入</button></span>'
            : '';
          return '<tr><td class="mono">' + esc(r.path) + '</td><td>' + esc(r.group || '--') +
            '</td><td class="val">' + esc(r.value == null ? '--' : r.value) + '</td><td>' +
            esc(r.unit || '') + '</td><td>' + (r.perms ? '<span class="nd-perm">' + esc(r.perms) +
            '</span>' : '') + w + '</td></tr>';
        }).join('') + '</tbody></table>';
    }

    function paint() { renderMask(); renderTable(); }

    async function reload() {
      if (st.busy) return;
      st.busy = true;
      try {
        var list = null, mask = null, live = null;
        try { list = await agentFetch('/api/list', { timeout: 4000 }); } catch (e) { list = null; }
        try { mask = await agentFetch('/api/mask', { timeout: 3000 }); } catch (e) { mask = null; }
        try { live = await agentFetch('/api/nodes', { timeout: 3000 }); } catch (e) { live = null; }
        var liveMap = Object.create(null);
        if (live && Array.isArray(live.nodes)) {
          live.nodes.forEach(function (nd) { if (nd && nd.path) liveMap[nd.path] = nd.value; });
        } else if (S.tele && S.tele.map) {
          liveMap = S.tele.map;
        }
        var rows = listOf(list);
        if (rows.length) {
          rows.forEach(function (r) {
            if (r.value == null && liveMap[r.path] !== undefined) r.value = liveMap[r.path];
          });
        }
        st.rows = rows.length ? rows : localNodes();
        st.masks = masksOf(mask);
        paint();
      } finally { st.busy = false; }
    }

    function inputFor(path) {
      var all = host.querySelectorAll('[data-wp]');
      for (var i = 0; i < all.length; i++) {
        if (all[i].getAttribute('data-wp') === path) return all[i];
      }
      return null;
    }

    if (q) q.addEventListener('input', renderTable);

    host.addEventListener('change', function (e) {
      var cb = e.target;
      if (!cb || cb.getAttribute('data-bit') == null) return;
      var row = cb.closest('.nd-mrow');
      if (!row) return;
      var mod = row.getAttribute('data-mod');
      var mask = 0;
      Array.prototype.forEach.call(row.querySelectorAll('[data-bit]'), function (x) {
        if (x.checked) mask |= Number(x.getAttribute('data-bit'));
      });
      st.masks[mod] = mask;
      agentFetch('/api/mask', {
        method: 'POST', timeout: 4000,
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ group: mod, mask: mask })
      }).then(function () {
        toast('mask ' + mod + ' = 0x' + mask.toString(16));
        log('app', '模块掩码 ' + mod + ' = 0x' + mask.toString(16) + '（' + maskText(mask) + '）', 'info');
        reconnectTele();
        reload();
      }, function (err) {
        toast('掩码写入失败');
        log('app', '掩码写入失败 ' + (err && err.message || err), 'error');
        reload();
      });
    });

    host.addEventListener('click', function (e) {
      var b = e.target && e.target.closest ? e.target.closest('[data-wb],[data-np]') : null;
      if (!b || !host.contains(b)) return;
      var wb = b.getAttribute('data-wb');
      if (wb) {
        var inp = inputFor(wb);
        var val = inp ? inp.value : '';
        b.disabled = true;
        agentFetch('/api/node', {
          method: 'POST', timeout: 4000,
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ path: wb, value: val })
        }).then(function (r) {
          var v = r && r.value != null ? r.value : val;
          toast('已写入 ' + wb + ' = ' + v);
          log('app', '写入节点 ' + wb + ' = ' + v, 'ok');
        }, function (err) {
          toast('写入失败');
          log('app', '写入失败 ' + wb + ' · ' + (err && err.message || err), 'error');
        }).then(function () { b.disabled = false; reload(); });
        return;
      }
      if (b.getAttribute('data-np') === 'refresh') reload();
    });

    return { refresh: reload };
  }

  function maskText(m) {
    var out = [];
    MASK_BITS.forEach(function (b) { if (m & b.bit) out.push(b.name); });
    return out.join('+') || 'none';
  }

  function openNodes() {
    var wrap = openSheet('全部节点', '<div class="nd-host"></div>', [
      { label: '刷新', pri: true, close: false, fn: function () { np.refresh(); } }
    ]);
    var np = nodesPanel(wrap.querySelector('.nd-host'));
    np.refresh();
    return wrap;
  }

  function stopTeleTimer() {
    if (S.teleTimer) { clearInterval(S.teleTimer); S.teleTimer = 0; }
  }

  function startTeleTimer() {
    stopTeleTimer();
    S.teleTimer = setInterval(pollTelemetry, S.teleBackoff ? TELE_BACKOFF : TELE_PERIOD);
  }

  function setTelemetry(on) {
    S.teleOn = !!on;
    var btn = $('#btnTele');
    if (btn) btn.classList.toggle('on', S.teleOn);
    if (S.teleOn) {
      S.teleFails = 0;
      S.teleBackoff = false;
      S.teleEverOk = false;
      pollTelemetry();
      if (!document.hidden) startTeleTimer();
    } else {
      stopTeleTimer();
      S.teleFails = 0;
      S.teleBackoff = false;
      var dot = $('#teleDot');
      if (dot) dot.className = 'dot';
      S.tele = Hw.setOffline(getAgentUrl());
      paintTelemetry(S.tele);
      emitTelemetry(S.tele);
    }
    renderTelePanel();
    log('app', '本机节点采集 ' + (S.teleOn ? '开' : '关'), 'info');
  }

  /* --------------------------------------------------------------- router */
  function navigate(id) {
    var target = (id === 'home' || S.byId[String(id)]) ? String(id) : 'home';
    if ((location.hash || '').slice(1) !== target) {
      S.hashAt = Date.now();
      location.hash = target;
    }
    show(target);
    return DaguLab;
  }

  function show(id) {
    var target = (id === 'home' || S.byId[id]) ? String(id) : 'home';
    if (S.current === target) return DaguLab;
    var prev = S.current;
    if (prev && S.byId[prev]) hook(prev, 'onHide');
    S.current = target;
    $$('.view').forEach(function (v) { v.classList.toggle('active', v.id === 'view-' + target); });
    $$('.nav-item').forEach(function (b) { b.classList.toggle('active', b.getAttribute('data-id') === target); });
    if (S.viewsEl) S.viewsEl.scrollTop = 0;
    if (S.byId[target]) hook(target, 'onShow');
    return DaguLab;
  }

  function onHash() {
    if (Date.now() - S.hashAt < 150) return;
    show((location.hash || '').slice(1) || 'home');
  }

  /* -------------------------------------------------------------- render */
  function buildViews() {
    S.modules.forEach(function (mod) {
      var view = document.getElementById('view-' + mod.id);
      if (!view) {
        view = document.createElement('section');
        view.className = 'view';
        view.id = 'view-' + mod.id;
        view.innerHTML =
          '<div class="view-head"><span class="vh-ico">' + esc(mod.icon) + '</span>' +
          '<span class="vh-name">' + esc(mod.name) + '</span>' +
          '<span class="vh-drv">' + esc(mod.driver) + '</span>' +
          '<span class="pill" data-pill="' + esc(mod.id) + '">未测</span></div>' +
          '<div class="mod-body"></div>';
        S.viewsEl.appendChild(view);
      }
      if (!mod.mounted) {
        mod.mounted = true;
        try {
          if (mod.mount) mod.mount(bodyOf(mod.id), DaguLab);
        } catch (err) {
          log(mod.id, '挂载失败 ' + (err && err.message || err), 'error');
          setStatus(mod.id, 'fail', '挂载失败');
        }
      }
    });
    S.modules.forEach(function (m) { paintStatus(m.id); });
  }

  function navItem(id, icon, name) {
    var b = document.createElement('button');
    b.type = 'button';
    b.className = 'nav-item' + (S.current === id ? ' active' : '');
    b.setAttribute('data-id', id);
    b.innerHTML = '<span class="ni-ico">' + esc(icon) + '</span>' +
      '<span class="ni-txt"><span class="ni-name">' + esc(name) + '</span>' +
      '<span class="ni-drv"></span></span><span class="ni-dot"></span>';
    b.addEventListener('click', function () { navigate(id); });
    return b;
  }

  function renderNav() {
    var nav = $('#nav');
    if (!nav) return;
    nav.innerHTML = '';
    nav.appendChild(navItem('home', '🏠', '总览'));
    S.modules.forEach(function (m) {
      var item = navItem(m.id, m.icon, m.name);
      var drv = item.querySelector('.ni-drv');
      if (drv) drv.textContent = m.driver || '';
      nav.appendChild(item);
    });
  }

  function renderCards() {
    var box = $('#cards');
    if (!box) return;
    var list = S.modules.filter(function (m) { return m.card; });
    box.innerHTML = '';
    list.forEach(function (m) {
      var st = S.status[m.id] || { state: 'idle', summary: '' };
      var card = document.createElement('button');
      card.type = 'button';
      card.className = 'card';
      card.setAttribute('data-id', m.id);
      card.innerHTML =
        '<div class="card-top"><span class="c-ico">' + esc(m.icon) + '</span>' +
        '<span class="c-name">' + esc(m.name) + '</span>' +
        '<span class="pill ' + st.state + '">' + (PILL[st.state] || PILL.idle) + '</span></div>' +
        '<span class="c-drv">' + esc(m.driver) + '</span>' +
        '<div class="c-sum">' + esc(st.summary || PILL[st.state] || '未测') + '</div>';
      card.addEventListener('click', function () { navigate(m.id); });
      box.appendChild(card);
    });
    var count = $('#modCount');
    if (count) count.textContent = String(list.length);
  }

  /* --------------------------------------------------------------- sheets */
  function openSheet(title, html, actions) {
    closeSheet();
    var wrap = document.createElement('div');
    wrap.className = 'sheet-wrap';
    wrap.innerHTML =
      '<div class="sheet" role="dialog" aria-modal="true">' +
      '<div class="sheet-head"><b>' + esc(title) + '</b>' +
      '<button type="button" class="btn ghost" data-close>关闭</button></div>' +
      '<div class="sheet-body">' + html + '<div class="sheet-actions" data-actions></div></div></div>';
    var box = wrap.querySelector('[data-actions]');
    (actions || []).forEach(function (a) {
      var b = document.createElement('button');
      b.type = 'button';
      b.className = 'btn' + (a.pri ? ' pri' : '');
      b.textContent = a.label;
      b.addEventListener('click', function () {
        try { if (a.fn) a.fn(); } finally { if (a.close !== false) closeSheet(); }
      });
      box.appendChild(b);
    });
    if (!actions || !actions.length) box.parentNode.removeChild(box);
    wrap.addEventListener('click', function (e) {
      if (e.target === wrap || e.target.closest('[data-close]')) closeSheet();
    });
    document.body.appendChild(wrap);
    S.sheet = wrap;
    return wrap;
  }

  function closeSheet() {
    if (S.sheet && S.sheet.parentNode) S.sheet.parentNode.removeChild(S.sheet);
    S.sheet = null;
  }

  var toastTimer = 0;
  function toast(msg) {
    var t = $('#toast');
    if (!t) {
      t = document.createElement('div');
      t.id = 'toast';
      t.className = 'toast';
      document.body.appendChild(t);
    }
    t.textContent = msg;
    t.classList.add('show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { t.classList.remove('show'); }, 1600);
  }

  async function copyText(text) {
    try {
      if (navigator.clipboard && window.isSecureContext) {
        await navigator.clipboard.writeText(text);
        return true;
      }
    } catch (e) { /* fall through */ }
    try {
      var ta = document.createElement('textarea');
      ta.value = text;
      ta.style.position = 'fixed';
      ta.style.opacity = '0';
      document.body.appendChild(ta);
      ta.select();
      var ok = document.execCommand('copy');
      document.body.removeChild(ta);
      return ok;
    } catch (e2) { return false; }
  }

  function download(name, text) {
    try {
      var blob = new Blob([text], { type: 'text/plain;charset=utf-8' });
      var url = URL.createObjectURL(blob);
      var a = document.createElement('a');
      a.href = url;
      a.download = name;
      document.body.appendChild(a);
      a.click();
      document.body.removeChild(a);
      setTimeout(function () { URL.revokeObjectURL(url); }, 5000);
      return true;
    } catch (e) { return false; }
  }

  function logText() {
    var head = [
      'dagu Hardware Lab · ' + new Date().toISOString(),
      'ua: ' + navigator.userAgent,
      'screen: ' + screen.width + 'x' + screen.height + ' @' + (window.devicePixelRatio || 1) + 'x',
      'telemetry: ' + JSON.stringify(S.tele),
      ''
    ].join('\n');
    return head + S.logs.map(function (l) {
      return clock(l.t) + ' [' + l.mod + '] ' + l.level.toUpperCase() + ' ' + l.msg;
    }).join('\n') + '\n';
  }

  /* ------------------------------------------------------------- baseline */
  function probeScreen() {
    var w = screen.width;
    var h = screen.height;
    var dpr = window.devicePixelRatio || 1;
    var dprTxt = Number.isInteger(dpr) ? String(dpr) : dpr.toFixed(1);
    var badge = $('#screenBadge');
    if (badge) badge.textContent = w + '×' + h + ' @' + dprTxt + 'x';
    paintHardwareCards();
  }

  function measureRaf() {
    return new Promise(function (resolve) {
      if (document.hidden) { resolve(null); return; }
      var frames = 0;
      var t0 = 0;
      var done = false;
      function finish(v) {
        if (done) return;
        done = true;
        clearTimeout(guard);
        resolve(v);
      }
      var guard = setTimeout(function () { finish(null); }, 1600);
      function tick(t) {
        if (done) return;
        if (!t0) t0 = t;
        frames++;
        if (t - t0 < 1000) requestAnimationFrame(tick);
        else finish(Math.round(frames * 1000 / (t - t0)));
      }
      requestAnimationFrame(tick);
    });
  }

  var glCache = null;

  /* one WebGL context for the whole app: baseline + caps + modules share it */
  function glInfo() {
    if (glCache) return glCache;
    try {
      var c = document.createElement('canvas');
      var gl2 = c.getContext('webgl2');
      var gl = gl2 || c.getContext('webgl') || c.getContext('experimental-webgl');
      if (!gl) {
        glCache = { ok: false, api: '无 WebGL', renderer: '', vendor: '', version: '' };
        return glCache;
      }
      var dbg = gl.getExtension('WEBGL_debug_renderer_info');
      glCache = {
        ok: true,
        api: gl2 ? 'WebGL2' : 'WebGL1',
        renderer: dbg ? String(gl.getParameter(dbg.UNMASKED_RENDERER_WEBGL)) : String(gl.getParameter(gl.RENDERER)),
        vendor: dbg ? String(gl.getParameter(dbg.UNMASKED_VENDOR_WEBGL)) : String(gl.getParameter(gl.VENDOR)),
        version: String(gl.getParameter(gl.VERSION)),
        maxTex: gl.getParameter(gl.MAX_TEXTURE_SIZE)
      };
      return glCache;
    } catch (e) {
      glCache = { ok: false, api: '异常', renderer: String(e && e.message || e), vendor: '', version: '' };
      return glCache;
    }
  }

  function shortGpu(s) {
    return cleanGpu(s, 22) || '--';
  }

  var CODECS = [
    { name: 'H.264', enc: 'avc1.42E01E', dec: 'avc1.42E01E' },
    { name: 'HEVC', enc: 'hvc1.1.6.L93.B0', dec: 'hvc1.1.6.L93.B0' },
    { name: 'VP9', enc: 'vp09.00.10.08', dec: 'vp09.00.10.08' },
    { name: 'AV1', enc: 'av01.0.04M.08', dec: 'av01.0.04M.08' }
  ];

  async function probeCodecs() {
    var VE = window.VideoEncoder;
    var VD = window.VideoDecoder;
    var out = [];
    for (var i = 0; i < CODECS.length; i++) {
      var c = CODECS[i];
      var row = { name: c.name, codec: c.dec, enc: null, dec: null };
      if (VE && VE.isConfigSupported) {
        try {
          var re = await VE.isConfigSupported({
            codec: c.enc, width: 1280, height: 720, bitrate: 4000000, framerate: 30
          });
          row.enc = !!(re && re.supported);
        } catch (e) { row.enc = false; }
      }
      if (VD && VD.isConfigSupported) {
        try {
          var rd = await VD.isConfigSupported({ codec: c.dec, codedWidth: 1280, codedHeight: 720 });
          row.dec = !!(rd && rd.supported);
        } catch (e2) { row.dec = false; }
      }
      out.push(row);
    }
    return out;
  }

  function codecRows() {
    if (!S.codecPromise) S.codecPromise = probeCodecs();
    return S.codecPromise;
  }

  var audioCache = null;

  function probeAudio() {
    if (audioCache) return audioCache;
    var AC = window.AudioContext || window.webkitAudioContext;
    if (!AC) {
      audioCache = { ok: false, sr: null };
      return audioCache;
    }
    try {
      var ac = new AC();
      var sr = ac.sampleRate;
      if (ac.close) ac.close();
      audioCache = { ok: true, sr: sr };
    } catch (e) {
      audioCache = { ok: true, sr: null };
    }
    return audioCache;
  }

  /* --------------------------------------------- capabilities (Layer 0) */
  var capSubs = [];
  var capPromise = null;

  function codecMap(rows) {
    var map = {};
    (rows || []).forEach(function (r) {
      map[r.name] = { codec: r.codec, dec: r.dec, enc: r.enc };
    });
    return map;
  }

  function emitCapabilities(d) {
    capSubs.slice().forEach(function (fn) {
      try { fn(d); } catch (e) { log('app', '能力回调异常 ' + (e && e.message || e), 'error'); }
    });
  }

  /* single-flight: baseline, caps page and modules all share one probe */
  function capabilities() {
    if (!capPromise) {
      capPromise = probeAll().then(function (d) {
        S.caps = d;
        emitCapabilities(d);
        return d;
      }).catch(function (err) {
        capPromise = null;
        throw err;
      });
    }
    return capPromise;
  }

  function getCapabilities() { return S.caps || null; }

  function onCapabilities(fn) {
    if (typeof fn !== 'function') return function () {};
    capSubs.push(fn);
    var cur = getCapabilities();
    if (cur) {
      Promise.resolve().then(function () {
        try { fn(cur); } catch (e) { /* subscriber bug, ignore */ }
      });
    }
    return function () {
      var i = capSubs.indexOf(fn);
      if (i >= 0) capSubs.splice(i, 1);
    };
  }

  function netInfo() {
    var c = navigator.connection || navigator.mozConnection || navigator.webkitConnection;
    if (!c) return 'n/a';
    var bits = [];
    if (c.type) bits.push(c.type);
    else if (c.effectiveType) bits.push(c.effectiveType);
    if (c.downlink) bits.push(c.downlink + 'Mb');
    return bits.join(' · ') || 'n/a';
  }

  async function paintBaseline() {
    paintHardwareCards();
    try {
      var d = await capabilities();
      var dec = d.codecs.filter(function (r) { return r.dec === true; }).length;
      var enc = d.codecs.filter(function (r) { return r.enc === true; }).length;
      var cv = $('#b-codec'); var cm = $('#b-codec-m');
      if (cv) cv.textContent = d.wc ? dec + '/4 解' : 'WebCodecs ✕';
      if (cm) {
        cm.textContent = d.wc ? ('解 ' + dec + '/4 · 编 ' + enc + '/4')
          : (window.isSecureContext ? '浏览器不支持 WebCodecs' : '需 HTTPS / 127.0.0.1');
      }
      if (d.rafHz != null) {
        S.hwBase = S.hwBase || blankProfile();
        S.hwBase.rafHz = d.rafHz;
        recomputeHardware();
      }
    } catch (e) {
      log('app', '能力探测失败 ' + (e && e.message || e), 'error');
    }
    renderCards();   /* refresh any status summaries */
  }

  /* --------------------------------------------------------------- caps */
  var MR_TYPES = [
    'video/mp4;codecs=avc1.42E01E',
    'video/mp4;codecs=hvc1.1.6.L93.B0',
    'video/mp4',
    'video/webm;codecs=vp9',
    'video/webm;codecs=vp8',
    'video/webm;codecs=av01',
    'audio/mp4',
    'audio/webm;codecs=opus'
  ];

  function mark(v) {
    if (v === true) return '<span class="yes">✓</span>';
    if (v === false) return '<span class="no">✕</span>';
    return '<span class="na">—</span>';
  }

  function table(head, rows) {
    return '<table class="cap-table"><thead><tr>' +
      head.map(function (h) { return '<th>' + esc(h) + '</th>'; }).join('') +
      '</tr></thead><tbody>' + rows.map(function (r) {
        return '<tr>' + r.map(function (c, i) {
          return i === 0 ? '<td>' + c + '</td>' : '<td class="val">' + c + '</td>';
        }).join('') + '</tr>';
      }).join('') + '</tbody></table>';
  }

  async function probeAll() {
    var dpr = window.devicePixelRatio || 1;
    var env = {
      ua: navigator.userAgent,
      screen: screen.width + '×' + screen.height + ' @' + dpr + 'x',
      viewport: window.innerWidth + '×' + window.innerHeight,
      lang: navigator.language,
      secure: window.isSecureContext,
      cpu: navigator.hardwareConcurrency || null
    };
    var gl = glInfo();
    var rafP = measureRaf();
    var codecs = await codecRows();
    var mr = null;
    if (typeof MediaRecorder !== 'undefined' && MediaRecorder.isTypeSupported) {
      mr = MR_TYPES.map(function (t) { return { type: t, ok: MediaRecorder.isTypeSupported(t) }; });
    }
    var audio = probeAudio();
    var rafHz = await rafP;
    var wc = !!(window.VideoDecoder || window.VideoEncoder);
    return {
      env: env,
      webgl: gl,
      gl: gl,
      codecs: codecs,
      webcodecs: codecMap(codecs),
      mr: mr,
      mediaRecorder: mr,
      audio: audio,
      gum: !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia),
      motion: ('DeviceMotionEvent' in window) || ('DeviceOrientationEvent' in window),
      webgpu: !!navigator.gpu,
      offscreen: typeof OffscreenCanvas !== 'undefined',
      wc: wc,
      rafHz: rafHz,
      probedAt: Date.now()
    };
  }

  function renderCaps(root, d) {
    if (!root) return;
    var e = d.env;
    var html = '';

    html += '<div class="cap-sec"><h3>环境</h3>' + table(['项', '值'], [
      ['UA', '<span class="val">' + esc(e.ua) + '</span>'],
      ['分辨率', esc(e.screen)],
      ['视口', esc(e.viewport)],
      ['语言', esc(e.lang)],
      ['核心', esc(e.cpu == null ? '--' : e.cpu)],
      ['安全上下文', e.secure ? '<span class="yes">✓</span>' : '<span class="no">✕</span>']
    ]) + '</div>';

    html += '<div class="cap-sec"><h3>WebGL</h3>' + table(['项', '值'], [
      ['API', esc(d.gl.ok ? d.gl.api : '不可用')],
      ['Renderer', '<span class="val">' + esc(shortGpu(d.gl.renderer) || '--') + '</span>'],
      ['Vendor', '<span class="val">' + esc(d.gl.vendor || '--') + '</span>'],
      ['MaxTex', esc(d.gl.maxTex == null ? '--' : d.gl.maxTex)]
    ]) + '</div>';

    html += '<div class="cap-sec"><h3>WebCodecs</h3>' + table(['编码', '解码', '编码器'], d.codecs.map(function (c) {
      return [esc(c.name) + ' <span class="na">' + esc(c.codec) + '</span>', mark(c.dec), mark(c.enc)];
    })) + '</div>';

    if (d.mr) {
      html += '<div class="cap-sec"><h3>MediaRecorder</h3>' + table(['类型', '支持'], d.mr.map(function (r) {
        return ['<span class="val">' + esc(r.type) + '</span>', mark(r.ok)];
      })) + '</div>';
    } else {
      html += '<div class="cap-sec"><h3>MediaRecorder</h3><p class="dim">不支持</p></div>';
    }

    html += '<div class="cap-sec"><h3>能力</h3>' + table(['能力', '状态'], [
      ['WebAudio', d.audio.ok ? '<span class="yes">✓</span> ' + (d.audio.sr ? (d.audio.sr / 1000) + ' kHz' : '') : '<span class="no">✕</span>'],
      ['getUserMedia', mark(d.gum)],
      ['DeviceMotion', mark(d.motion)],
      ['WebCodecs', mark(d.wc)],
      ['WebGPU', mark(d.webgpu)],
      ['OffscreenCanvas', mark(d.offscreen)]
    ]) + '</div>';

    root.innerHTML = html;
  }

  var capsModule = {
    id: 'caps',
    name: '能力矩阵',
    icon: '📊',
    driver: 'Web APIs',
    order: 9,
    card: true,
    mount: function (root) {
      root.innerHTML = '<div class="cap-sec"><h3>探测中</h3><p class="dim">WebCodecs · WebGL · MediaRecorder</p></div>';
      capabilities().then(function (d) {
        renderCaps(root, d);
        var dec = d.codecs.filter(function (c) { return c.dec === true; }).length;
        var enc = d.codecs.filter(function (c) { return c.enc === true; }).length;
        setStatus('caps', 'pass', '解 ' + dec + '/4 · 编 ' + enc + '/4');
        log('caps', '矩阵就绪 · 解 ' + dec + '/4 · 编 ' + enc + '/4', 'ok');
      }).catch(function (err) {
        root.innerHTML = '<div class="cap-sec"><h3>探测失败</h3><p class="dim">' + esc(err && err.message || err) + '</p></div>';
        setStatus('caps', 'fail', '探测失败');
        log('caps', '探测失败 ' + (err && err.message || err), 'error');
      });
    },
    onShow: function (root) { if (S.caps) renderCaps(root, S.caps); }
  };

  /* ---------------------------------------------------------------- boot */
  function bindUI() {
    var smoke = $('#btnSmoke');
    if (smoke) smoke.addEventListener('click', openSmoke);

    var tele = $('#btnTele');
    if (tele) tele.addEventListener('click', function () { setTelemetry(!S.teleOn); });

    ['#btnTeleRe', '#btnTeleRe2'].forEach(function (sel) {
      var b = $(sel);
      if (b) b.addEventListener('click', reconnectTele);
    });
    var termux = $('#btnTermux');
    if (termux) termux.addEventListener('click', function () {
      copyText(termuxCmd()).then(function (ok) {
        if (!ok) { toast('复制失败，请手动复制'); return; }
        termux.textContent = '已复制';
        termux.disabled = true;
        setTimeout(function () {
          termux.textContent = '复制 Termux 命令';
          termux.disabled = false;
        }, 1500);
      });
    });

    var teleExpand = $('#btnTeleExpand');
    if (teleExpand) teleExpand.addEventListener('click', function () {
      S.teleOpen = !S.teleOpen;
      renderTelePanel();
    });

    var nodesBtn = $('#btnNodes');
    if (nodesBtn) nodesBtn.addEventListener('click', openNodes);

    var logs = $('#btnLogs');
    if (logs) logs.addEventListener('click', openExport);

    var toggle = $('#btnLogToggle');
    if (toggle) toggle.addEventListener('click', function () { toggleLogDrawer(); });
    var copy = $('#btnLogCopy');
    if (copy) copy.addEventListener('click', async function () {
      var ok = await copyText(logText());
      toast(ok ? '已复制' : '复制失败');
    });
    var clear = $('#btnLogClear');
    if (clear) clear.addEventListener('click', function () {
      S.logs = [];
      paintLogList();
      paintLogLine({ t: Date.now(), mod: 'app', msg: '已清空', level: 'info' });
      toast('已清空');
    });

    document.addEventListener('keydown', function (e) {
      if (e.key === 'Escape') closeSheet();
    });
  }

  function openSmoke() {
    var plan = [
      ['解码', '4K60 H.264 / HEVC'],
      ['编码', '1080p30 H.264'],
      ['GPU', 'WebGL2 · 3s'],
      ['VPU', '并发 2 路'],
      ['音频', '48k 回环'],
      ['触摸', '5 点轨迹'],
      ['传感器', 'IMU 200Hz'],
      ['内网', '上下行 MB/s']
    ];
    var html = '<p>Phase 2 · 8 项</p><ol>' + plan.map(function (p) {
      return '<li><b>' + esc(p[0]) + '</b> ' + esc(p[1]) + '</li>';
    }).join('') + '</ol>';
    openSheet('一键冒烟', html, [
      { label: '知道了', pri: true, fn: function () { toast('Phase 2 待接入'); } }
    ]);
  }

  function openExport() {
    openSheet('导出日志', '<p>共 ' + S.logs.length + ' 条</p>', [
      {
        label: '复制', pri: true, fn: async function () {
          var ok = await copyText(logText());
          toast(ok ? '已复制' : '复制失败');
        }
      },
      {
        label: '下载', fn: function () {
          download('dagu-lab-' + stamp() + '.log', logText());
          toast('已下载');
        }
      },
      {
        label: '清空', fn: function () {
          S.logs = [];
          paintLogList();
          toast('已清空');
        }
      }
    ]);
  }

  var pingTimer = 0;

  function setServerOnline(ok) {
    var dot = $('#srvDot');
    var txt = $('#srvTxt');
    if (dot) dot.className = 'dot ' + (ok ? 'ok' : 'bad');
    if (txt) txt.textContent = ok ? '服务' : '离线';
  }

  async function pingServer() {
    try {
      var r = await jsonGet('/api/ping');
      setServerOnline(!!(r && r.ok));
    } catch (e) {
      setServerOnline(false);
    }
  }

  /* 远端网页服务器只管页面/视频/测速：15s 轻量心跳（不涉及串口） */
  function syncHeartbeat() {
    if (pingTimer) clearInterval(pingTimer);
    pingTimer = setInterval(pingServer, 15000);
  }

  function init() {
    if (S.booted) return DaguLab;
    S.booted = true;
    S.viewsEl = $('#views');

    bindUI();
    resolveAgent();
    buildTelemetry();
    buildViews();
    renderNav();
    renderCards();
    paintLogList();

    S.hwBase = blankProfile();
    S.hwNode = null;
    S.hw = blankProfile();
    probeScreen();
    loadBrowserProfile();
    paintBaseline();
    paintTelemetry(Hw.setOffline(getAgentUrl()));

    setTelemetry(true);
    pingServer();
    syncHeartbeat();

    window.addEventListener('hashchange', onHash);
    window.addEventListener('pagehide', flushPost);
    document.addEventListener('visibilitychange', function () {
      if (document.hidden) {
        stopTeleTimer();
        if (S.current && S.byId[S.current]) hook(S.current, 'onHide');
        flushPost();
      } else {
        if (S.teleOn) { pollTelemetry(); startTeleTimer(); }
        if (S.current && S.byId[S.current]) hook(S.current, 'onShow');
      }
    });

    show((location.hash || '').slice(1) || 'home');
    log('app', '外壳就绪 · ' + S.modules.length + ' 模块', 'ok');
    return DaguLab;
  }

  /* ---------------------------------------------------------------- API */
  var DaguLab = {
    version: '1.1.0',
    registerModule: registerModule,
    log: log,
    setStatus: setStatus,
    navigate: navigate,
    getTelemetry: getTelemetry,
    onTelemetry: onTelemetry,
    getHw: function () { return Hw ? Hw.get() : null; },
    getHwDomain: function (name) { return Hw ? Hw.getDomain(name) : null; },
    onHw: function (domain, fn) { return Hw ? Hw.on(domain, fn) : function () {}; },
    getAgentUrl: getAgentUrl,
    agentFetch: agentFetch,
    reconnectTelemetry: reconnectTele,
    getHardwareProfile: getHardwareProfile,
    onHardwareProfile: onHardwareProfile,
    nodesPanel: nodesPanel,
    openNodes: openNodes,
    download: download,
    getCapabilities: getCapabilities,
    onCapabilities: onCapabilities,
    init: init,
    /* documented extras */
    toast: toast,
    openSheet: openSheet,
    closeSheet: closeSheet,
    escape: esc,
    state: S
  };

  window.DaguLab = DaguLab;

  registerModule(capsModule);

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', init);
  } else {
    setTimeout(init, 0);
  }
})();
