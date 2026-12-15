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
  function getTelemetry() { return S.tele; }

  /* telemetry subscribers: mod-video/mod-hardware can read live VPU freq without polling */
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

  async function pollTelemetry() {
    if (!S.teleOn) return;
    var ok = false;
    try {
      var t = await jsonGet('/api/telemetry');
      S.tele = t;
      ok = !!(t && t.connected);
      paintTelemetry(t);
      emitTelemetry(t);
      setServerOnline(true);
      var dot = $('#teleDot');
      if (dot) dot.className = 'dot ' + (ok ? 'ok live' : 'bad');
    } catch (err) {
      S.tele = null;
      paintTelemetry(null);
      emitTelemetry(null);
      setServerOnline(false);
      var d2 = $('#teleDot');
      if (d2) d2.className = 'dot bad';
    }
    noteTele(ok);
  }

  /* ------- 遥测退避：连续 3 次未连 → 15s 慢轮询 + 「重连」入口，避免 Android/拔线刷屏 ---- */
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
      if (wasOff) log('app', '遥测已连', 'ok');
      return;
    }
    S.teleFails++;
    if (!S.teleBackoff && S.teleFails >= TELE_FAIL_MAX) {
      S.teleBackoff = true;
      stopTeleTimer();
      if (S.teleOn && !document.hidden) S.teleTimer = setInterval(pollTelemetry, TELE_BACKOFF);
      log('app', '遥测未连 · 退避 ' + (TELE_BACKOFF / 1000) + 's', 'warn');
    }
    renderTelePanel();
  }

  function reconnectTele() {
    S.teleFails = 0;
    S.teleBackoff = false;
    if (!S.teleOn) { setTelemetry(true); return; }
    pollTelemetry();
    if (!document.hidden) startTeleTimer();
    renderTelePanel();
    log('app', '遥测重连', 'info');
  }

  /* 未连遥测 → 面板收起为 1 行极简条（省 Android 首屏空间）；连上自动展开 8 格 */
  var telePanelKey = '';

  function renderTelePanel() {
    var panel = $('#telePanel');
    if (!panel) return;
    var off = !S.teleOn || !(S.tele && S.tele.connected);
    var expanded = !off || S.teleOpen;
    var key = (off ? 1 : 0) + '|' + (expanded ? 1 : 0) + '|' + (S.teleOn ? 1 : 0) + '|' +
      (S.teleBackoff ? 1 : 0) + '|' + (S.tele ? 1 : 0);
    if (telePanelKey === key) return;
    telePanelKey = key;

    var grid = $('#teleGrid'), strip = $('#teleStrip'), head = $('#teleHead');
    var re1 = $('#btnTeleRe'), ex = $('#btnTeleExpand');
    if (grid) grid.hidden = !expanded;
    if (head) head.hidden = !expanded;
    if (strip) strip.hidden = !off;
    panel.classList.toggle('tele-off', off);
    panel.classList.toggle('tele-collapsed', !expanded);
    var k = strip ? strip.querySelector('.ts-k') : null;
    if (k) {
      k.textContent = !S.teleOn ? '硬件遥测：已关'
        : (off ? (S.tele || S.teleFails ? '硬件遥测：未连' : '硬件遥测：连接中') : '硬件遥测：已连');
    }
    if (ex) ex.textContent = S.teleOpen ? '收起' : '展开';
    if (re1) re1.hidden = !S.teleBackoff;
  }

  var TELE_CELLS = [
    { id: 'cpu-L', label: 'CPU0..3 (L)', tag: 'L', bar: '' },
    { id: 'cpu-G', label: 'CPU4..6 (G)', tag: 'G', bar: '' },
    { id: 'cpu-P', label: 'CPU7 (P)', tag: 'P', bar: '' },
    { id: 'gpu', label: 'GPU (A650)', tag: 'ON', bar: 'g' },
    { id: 'vpu', label: 'VPU (IRIS2)', tag: '--', bar: 'o' },
    { id: 'npu', label: 'NPU (CDSP)', tag: 'off', bar: '' },
    { id: 'dpu', label: 'DPU / RAM', tag: '背光', bar: '' },
    { id: 'pwr', label: '温控 / 充电', tag: 'plug', bar: 'g' }
  ];

  function buildTelemetry() {
    var grid = $('#teleGrid');
    if (!grid) return;
    paintCache = Object.create(null);
    grid.innerHTML = TELE_CELLS.map(function (c) {
      return '<div class="tcell" data-tc="' + c.id + '">' +
        '<div class="t-top"><span class="t-label">' + esc(c.label) +
        '</span><span class="t-tag" data-tag="' + c.id + '">' + esc(c.tag) + '</span></div>' +
        '<div class="t-val"><b data-v="' + c.id + '">--</b><i data-u="' + c.id + '"></i></div>' +
        '<div class="t-meta" data-m="' + c.id + '">--</div>' +
        (c.bar ? '<div class="t-bar ' + c.bar + '"><span data-p="' + c.id + '"></span></div>' : '') +
        '</div>';
    }).join('');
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

  function cpuCell(key, c) {
    if (!c) { cell(key, '--', 'MHz', '-- MHz', 0); return; }
    var p = c.max > c.min ? ((c.mhz - c.min) / (c.max - c.min)) * 100 : 0;
    cell(key, c.mhz, 'MHz', c.min + '-' + c.max + ' MHz', p);
  }

  function paintTelemetry(t) {
    var tp = $('#tDot');
    var tm = $('#tMsg');
    renderTelePanel();
    $$('.tcell').forEach(function (c) { c.classList.remove('dim-2'); });
    var dpuCell = $('[data-tc="dpu"]');
    if (dpuCell) dpuCell.classList.remove('low');
    if (tm) tm.classList.remove('low');

    if (!t || !t.connected) {
      if (tp) tp.className = 'dot bad';
      if (tm) tm.textContent = t && t.reason === 'no-data' ? '无数据' : '未连接';
      ['cpu-L', 'cpu-G', 'cpu-P'].forEach(function (k) { cell(k, '--', 'MHz', 'USB CDC 未连', 0); });
      cell('gpu', '--', 'MHz', 'on -- · err --', 0, 'OFF', 'off');
      cell('vpu', '--', 'MHz', '解 -- · 编 --', 0, '--');
      cell('npu', '--', '', '未接入', 0, 'off');
      cell('dpu', '--', 'Hz', 'Free -- · Wire -- MB', 0, '--%');
      cell('pwr', '--', '°C', '-- mA', 0, '--');
      var npu0 = $('[data-tc="npu"]');
      if (npu0) npu0.classList.add('dim-2');
      return;
    }

    if (tp) tp.className = 'dot ok live';
    if (tm) tm.textContent = '2s · up ' + (t.uptime_s == null ? '--' : Math.round(t.uptime_s)) + 's';

    var byCluster = {};
    (t.cpu || []).forEach(function (c) { byCluster[c.cluster] = c; });
    cpuCell('cpu-L', byCluster.L);
    cpuCell('cpu-G', byCluster.G);
    cpuCell('cpu-P', byCluster.P);

    var g = t.gpu || {};
    cell('gpu', n(g.mhz), 'MHz', (g.on ? 'ON' : 'OFF') + ' · err ' + n(g.errs) + ' · hang ' + n(g.hangs),
      g.on ? 100 : 0, g.on ? 'ON' : 'OFF', g.on ? 'on' : 'off');

    /* VPU (IRIS2): live OPP frequency 240/338/366/444 MHz + sessions + frames */
    var v = t.vpu || {};
    var vf = v.mhz;
    var vp = vf == null ? 0 : ((vf - VF_MIN) / (VF_MAX - VF_MIN)) * 100;
    var oppLabel = v.opp == null ? 'OPP --' : 'OPP' + v.opp + (v.opp_name ? ' ' + v.opp_name : '');
    cell('vpu', vf == null ? '--' : vf, 'MHz',
      oppLabel + ' · 解' + n(v.dec_frames) + ' / 编' + n(v.enc_frames),
      vp, v.active || '--/--');

    cell('npu', '--', '', (t.npu && t.npu.status) || '未接入', 0, 'off');
    var npu = $('[data-tc="npu"]');
    if (npu) npu.classList.add('dim-2');

    var d = t.disp || {};
    var mem = t.mem || {};
    /* low free memory = Jetsam risk, flag it early but subtly */
    var lowMem = mem.free_mb != null && mem.free_mb < 400;
    if (dpuCell) dpuCell.classList.toggle('low', lowMem);
    if (tm) tm.classList.toggle('low', lowMem);
    cell('dpu', n(d.hz), 'Hz', 'Free ' + n(mem.free_mb) + ' · Wire ' + n(mem.wire_mb) + ' MB',
      d.bl_pct, lowMem ? '低内存' : '背光 ' + n(d.bl_pct) + '%');

    var pw = t.power || {};
    var tc = pw.temp_c;
    cell('pwr', tc == null ? '--' : (tc > 0 ? '+' : '') + tc, '°C',
      n(pw.icl_ma) + ' mA · ' + (pw.plug ? 'plug' : 'batt'),
      tc == null ? 0 : ((tc - 15) / 40) * 100, pw.zone || '--');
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
      pollTelemetry();
      if (!document.hidden) startTeleTimer();
    } else {
      stopTeleTimer();
      S.teleFails = 0;
      S.teleBackoff = false;
      var dot = $('#teleDot');
      if (dot) dot.className = 'dot';
    }
    renderTelePanel();
    syncHeartbeat();
    log('app', '遥测 ' + (S.teleOn ? '开' : '关'), 'info');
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
          '<span class="vh-drv">' + esc(mod.driver || '—') + '</span>' +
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
    b.innerHTML = '<span class="ni-ico">' + esc(icon) + '</span><span class="ni-name">' + esc(name) + '</span><span class="ni-dot"></span>';
    b.addEventListener('click', function () { navigate(id); });
    return b;
  }

  function renderNav() {
    var nav = $('#nav');
    if (!nav) return;
    nav.innerHTML = '';
    nav.appendChild(navItem('home', '🏠', '总览'));
    S.modules.forEach(function (m) { nav.appendChild(navItem(m.id, m.icon, m.name)); });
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
        '<span class="c-drv">' + esc(m.driver || '—') + '</span>' +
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
    var v = $('#b-screen');
    if (v) v.textContent = w + '×' + h + ' @' + dprTxt + 'x';
    var m = $('#b-screen-m');
    if (m) m.textContent = 'rAF 测量中';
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
    var t = String(s || '').replace(/^ANGLE\s*\(/, '');
    t = t.replace(/ANGLE Metal Renderer:\s*/i, '');
    t = t.replace(/,\s*Unspecified Version[^)]*\)?/i, '');
    t = t.replace(/[()]/g, ' ').replace(/\s+/g, ' ').trim();
    return t.length > 22 ? t.slice(0, 21) + '…' : (t || '--');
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
    var g = glInfo();
    var gpuv = $('#b-gpu'); var gpum = $('#b-gpu-m');
    if (gpuv) gpuv.textContent = g.ok ? g.api : '不可用';
    if (gpum) gpum.textContent = g.ok ? shortGpu(g.renderer) : '无 WebGL';

    var au = probeAudio();
    var iov = $('#b-io'); var iom = $('#b-io-m');
    if (iov) iov.textContent = au.sr ? (au.sr / 1000) + ' kHz' : (au.ok ? 'Audio' : '无声');
    if (iom) iom.textContent = netInfo();

    try {
      var d = await capabilities();          /* shared single-flight probe */
      var dec = d.codecs.filter(function (r) { return r.dec === true; }).length;
      var enc = d.codecs.filter(function (r) { return r.enc === true; }).length;
      var cv = $('#b-codec'); var cm = $('#b-codec-m');
      if (cv) cv.textContent = d.wc ? dec + '/4 解' : 'WebCodecs ✕';
      if (cm) cm.textContent = d.wc ? ('解 ' + dec + '/4 · 编 ' + enc + '/4') : '需 HTTPS';
      var sm = $('#b-screen-m');
      if (sm) sm.textContent = d.rafHz == null ? 'rAF --' : 'rAF ' + d.rafHz + ' Hz';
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
    order: 1,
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
    var teleExpand = $('#btnTeleExpand');
    if (teleExpand) teleExpand.addEventListener('click', function () {
      S.teleOpen = !S.teleOpen;
      renderTelePanel();
    });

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

  /* telemetry already proves the server is alive: only ping while it is off */
  function syncHeartbeat() {
    if (pingTimer) { clearInterval(pingTimer); pingTimer = 0; }
    if (!S.teleOn) pingTimer = setInterval(pingServer, 10000);
  }

  function init() {
    if (S.booted) return DaguLab;
    S.booted = true;
    S.viewsEl = $('#views');

    bindUI();
    buildTelemetry();
    buildViews();
    renderNav();
    renderCards();
    paintLogList();

    probeScreen();
    paintBaseline();
    buildTelemetry();
    paintTelemetry(null);

    setTelemetry(true);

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
    version: '1.0.0',
    registerModule: registerModule,
    log: log,
    setStatus: setStatus,
    navigate: navigate,
    getTelemetry: getTelemetry,
    onTelemetry: onTelemetry,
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
