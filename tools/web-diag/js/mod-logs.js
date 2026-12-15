/* dagu Hardware Lab — 系统日志（内核 / 用户态 / 崩溃 / 全部节点）
 * 数据源：本机 dagu-diagd（默认 127.0.0.1:8766），绝不走远端网页服务器的串口。
 * 性能：文本区最多保留 800 行；onHide() 停止跟流定时器并 abort 所有未完成请求。
 */
(function () {
  'use strict';

  var ID = 'logs';
  var MAX_LINES = 800;      /* DOM 行上限：长时间跟流不爆内存 */
  var FOLLOW_MS = 2000;

  var TABS = [
    { k: 'klog', t: '内核日志', s: 'KLOG' },
    { k: 'oslog', t: '用户态日志', s: 'OSLog' },
    { k: 'crash', t: '崩溃日志', s: '.ips' },
    { k: 'nodes', t: '全部节点', s: 'nodes' }
  ];

  var ST = {
    tab: 'klog',
    lines: { klog: [], oslog: [] },
    cursor: '',
    follow: 0,
    ctrls: [],
    known: false,
    online: false,
    crashes: [],
    crashFile: '',
    kFail: 0,
    lastErrAt: 0
  };

  var offTele = null;
  var ROOT = null;
  var NP = null;

  function D() { return window.DaguLab || null; }
  function qs(sel, root) { return (root || ROOT || document).querySelector(sel); }
  function qsa(sel, root) { return Array.prototype.slice.call((root || ROOT || document).querySelectorAll(sel)); }
  function esc(v) { var d = D(); return d && d.escape ? d.escape(v) : String(v == null ? '' : v); }
  function logg(m, l) { var d = D(); if (d && d.log) { try { d.log(ID, m, l || 'info'); } catch (e) { /* 忽略 */ } } }
  function setStatus(s, t) { var d = D(); if (d && d.setStatus) { try { d.setStatus(ID, s, t || ''); } catch (e) { /* 忽略 */ } } }
  function toast(m) { var d = D(); if (d && d.toast) { try { d.toast(m); } catch (e) { /* 忽略 */ } } }
  function download(name, text) {
    var d = D();
    return d && d.download ? d.download(name, text) : false;
  }
  function api() {
    var d = D();
    return d && d.getAgentUrl ? d.getAgentUrl() : 'http://127.0.0.1:8766';
  }
  function apiHost() { return api().replace(/^https?:\/\//, ''); }

  /* ------------------------------------------------------------ 数据格式容错 */
  function lineOf(x) {
    if (x == null) return '';
    if (typeof x === 'string') return x;
    if (typeof x !== 'object') return String(x);
    var ts = x.ts != null ? x.ts : (x.time != null ? x.time : x.t);
    var p = x.process || x.proc || x.subsystem || x.sub || '';
    var m = x.msg != null ? x.msg : (x.message != null ? x.message : x.text);
    if (m == null) return JSON.stringify(x);
    return (ts ? String(ts) + '  ' : '') + (p ? '[' + p + '] ' : '') + String(m);
  }

  function textOf(j) {
    if (j == null) return '';
    if (typeof j === 'string') return j;
    if (Array.isArray(j)) return j.map(lineOf).join('\n');
    if (j.lines != null) {
      return typeof j.lines === 'string' ? j.lines : [].concat(j.lines).map(lineOf).join('\n');
    }
    if (j.entries != null) return [].concat(j.entries).map(lineOf).join('\n');
    if (typeof j.text === 'string') return j.text;
    if (typeof j.chunk === 'string') return j.chunk;
    if (typeof j.content === 'string') return j.content;
    if (typeof j.data === 'string') return j.data;
    return JSON.stringify(j, null, 0);
  }

  function cursorOf(j) {
    if (!j || typeof j !== 'object') return '';
    var c = j.cursor != null ? j.cursor : (j.next != null ? j.next : j.next_cursor);
    return c == null ? '' : String(c);
  }

  function filesOf(j) {
    if (!j) return [];
    var arr;
    if (Array.isArray(j)) arr = j;
    else if (Array.isArray(j.files)) arr = j.files;
    else if (Array.isArray(j.crashes)) arr = j.crashes;
    else if (Array.isArray(j.items)) arr = j.items;
    else if (Array.isArray(j.list)) arr = j.list;
    else if (Array.isArray(j.data)) arr = j.data;
    else arr = [];
    return arr.map(function (f) {
      if (typeof f === 'string') return { name: f };
      return {
        name: f.name || f.file || f.path || '',
        size: f.size != null ? f.size : f.bytes,
        mtime: f.mtime != null ? f.mtime : (f.ts != null ? f.ts : f.time)
      };
    }).filter(function (f) { return !!f.name; });
  }

  function sizeTxt(n) {
    var v = Number(n);
    if (!isFinite(v) || v <= 0) return '';
    if (v < 1024) return v + ' B';
    if (v < 1024 * 1024) return Math.round(v / 1024) + ' KB';
    return (v / 1024 / 1024).toFixed(1) + ' MB';
  }

  function isAbort(e) {
    return !!e && (e.name === 'AbortError' || /abort/i.test(String(e.message || '')));
  }

  function errMsg(e) {
    if (!e) return '未知错误';
    if (e.name === 'TypeError' || /failed to fetch|networkerror/i.test(String(e.message || ''))) {
      return '本机服务未开启';
    }
    return String(e.message || e);
  }

  /* --------------------------------------------------------------- 请求层 */
  function fetchAgent(path, opts) {
    opts = opts || {};
    var d = D();
    if (!d || typeof d.agentFetch !== 'function') return Promise.reject(new Error('agentFetch 不可用'));
    var ctrl = typeof AbortController !== 'undefined' ? new AbortController() : null;
    if (ctrl) ST.ctrls.push(ctrl);
    function done() {
      if (!ctrl) return;
      var i = ST.ctrls.indexOf(ctrl);
      if (i >= 0) ST.ctrls.splice(i, 1);
    }
    return d.agentFetch(path, { ctrl: ctrl, timeout: opts.timeout || 6000, method: opts.method })
      .then(function (j) { done(); return j; }, function (e) { done(); throw e; });
  }

  function abortAll() {
    ST.ctrls.slice().forEach(function (c) { try { c.abort(); } catch (e) { /* 忽略 */ } });
    ST.ctrls = [];
  }

  function fail(what, e) {
    var now = Date.now();
    var net = isAbort(e) || /未开启/.test(errMsg(e));
    if (now - ST.lastErrAt < 5000) return;
    ST.lastErrAt = now;
    if (net) setStatus('idle', '未连接本机服务');
    else setStatus('fail', what + ' 失败');
    logg(what + ' 失败 · ' + errMsg(e), net ? 'warn' : 'error');
  }

  /* ---------------------------------------------------------------- DOM */
  function paneHtml(k) {
    if (k === 'klog') {
      return '<section class="lg-pane" data-pane="klog">' +
        '<div class="lg-tools">' +
        '<button type="button" class="btn mini pri" data-a="k-tail">拉取最新</button>' +
        '<button type="button" class="btn mini" data-a="k-next">增量追加</button>' +
        '<button type="button" class="btn mini" data-a="k-follow">自动跟流</button>' +
        '<button type="button" class="btn mini" data-a="k-clear">清空</button>' +
        '<button type="button" class="btn mini" data-a="k-dl">下载 .log</button>' +
        '<input type="search" class="lg-q" data-f="klog" placeholder="过滤关键字">' +
        '</div>' +
        '<p class="lg-hint">source=klog · max=16384 · 最多保留 ' + MAX_LINES + ' 行</p>' +
        '<pre class="lg-out" data-out="klog">点「拉取最新」读取内核日志</pre>' +
        '</section>';
    }
    if (k === 'oslog') {
      return '<section class="lg-pane" data-pane="oslog" hidden>' +
        '<div class="lg-tools">' +
        '<select class="lg-sel" data-f="since" aria-label="时间窗">' +
        '<option value="30">30s</option><option value="60">60s</option>' +
        '<option value="300">300s</option></select>' +
        '<select class="lg-sel" data-f="limit" aria-label="条数">' +
        '<option value="200">200 条</option><option value="500">500 条</option></select>' +
        '<input class="lg-in" data-f="proc" placeholder="process">' +
        '<input class="lg-in" data-f="subsys" placeholder="subsystem">' +
        '<button type="button" class="btn mini pri" data-a="o-go">刷新</button>' +
        '<button type="button" class="btn mini" data-a="o-dl">下载 .txt</button>' +
        '</div>' +
        '<p class="lg-hint">OSLog 用户态日志 · 可按进程 / subsystem 过滤</p>' +
        '<pre class="lg-out" data-out="oslog">选择范围后点「刷新」</pre>' +
        '</section>';
    }
    if (k === 'crash') {
      return '<section class="lg-pane" data-pane="crash" hidden>' +
        '<div class="lg-tools">' +
        '<button type="button" class="btn mini pri" data-a="c-list">刷新列表</button>' +
        '<button type="button" class="btn mini" data-a="c-dl">下载预览</button>' +
        '</div>' +
        '<p class="lg-hint">崩溃报告 .ips · 点击文件名预览</p>' +
        '<div class="lg-files" data-out="crash-list"><p class="lg-hint" style="padding:10px">点「刷新列表」加载</p></div>' +
        '<pre class="lg-out" data-out="crash">选择上方文件查看内容</pre>' +
        '</section>';
    }
    return '<section class="lg-pane" data-pane="nodes" hidden>' +
      '<p class="lg-hint">本机内核注册的全部节点 · 模块掩码（基础/详尽/调试）· RW 节点写入</p>' +
      '<div class="nd-host" data-r="nodes"></div>' +
      '</section>';
  }

  function mount(root) {
    if (!root) return;
    ROOT = root;
    root.innerHTML =
      '<div class="lg-tabs">' + TABS.map(function (t) {
        return '<button type="button" class="lg-tab' + (t.k === ST.tab ? ' active' : '') +
          '" data-tab="' + t.k + '">' + t.t + '<span class="na"> ' + t.s + '</span></button>';
      }).join('') + '</div>' +
      '<div class="lg-banner" data-banner hidden>' +
      '<span class="lg-btxt" data-banner-txt></span>' +
      '<button type="button" class="btn mini" data-a="retry">重试</button>' +
      '<button type="button" class="btn mini" data-a="stop" disabled>停止服务</button>' +
      '</div>' +
      TABS.map(function (t) { return paneHtml(t.k); }).join('');

    root.addEventListener('click', onClick);
    root.addEventListener('input', onInput);
    root.addEventListener('change', onInput);

    var host = qs('[data-r="nodes"]', root);
    var api = D();
    if (host && api && typeof api.nodesPanel === 'function') NP = api.nodesPanel(host);

    var t = api && api.getTelemetry ? api.getTelemetry() : null;
    if (t) onTele(t);
    setStatus('idle', 'Kernel · OSLog · Crash');
  }

  function onClick(e) {
    var el = e.target;
    var hit = el && el.closest ? el.closest('[data-a],[data-tab],[data-crash]') : null;
    if (!hit || !ROOT.contains(hit)) return;
    var tab = hit.getAttribute('data-tab');
    if (tab) { setTab(tab); return; }
    var crash = hit.getAttribute('data-crash');
    if (crash) { openCrash(crash); return; }
    var a = hit.getAttribute('data-a');
    switch (a) {
      case 'k-tail': kFetch(true); break;
      case 'k-next': kFetch(false); break;
      case 'k-follow': if (ST.follow) stopFollow(); else startFollow(); break;
      case 'k-clear': ST.lines.klog = []; ST.cursor = ''; paintLog('klog'); break;
      case 'k-dl': dlText('klog', 'klog'); break;
      case 'o-go': osFetch(); break;
      case 'o-dl': dlText('oslog', 'oslog'); break;
      case 'c-list': loadCrashes(); break;
      case 'c-dl': dlCrash(); break;
      case 'n-re': if (NP) NP.refresh(); break;
      case 'retry': retry(); break;
      case 'stop': stopService(); break;
      default: break;
    }
  }

  function onInput(e) {
    var f = e.target && e.target.getAttribute ? e.target.getAttribute('data-f') : '';
    if (f === 'klog') paintLog('klog');
  }

  function setTab(k) {
    if (!k || ST.tab === k) return;
    stopFollow();
    abortAll();
    ST.tab = k;
    qsa('[data-tab]').forEach(function (b) {
      b.classList.toggle('active', b.getAttribute('data-tab') === k);
    });
    qsa('[data-pane]').forEach(function (p) {
      p.hidden = p.getAttribute('data-pane') !== k;
    });
    if (k === 'nodes' && NP) NP.refresh();
    if (k === 'crash' && !ST.crashes.length) loadCrashes();
    if (k === 'oslog' && !ST.lines.oslog.length) osFetch();
  }

  /* ------------------------------------------------------------- banner */
  function onTele(t) {
    ST.known = true;
    ST.online = !!(t && t.connected);
    paintBanner();
  }

  function paintBanner() {
    var b = qs('[data-banner]');
    if (!b) return;
    b.hidden = !(ST.known && !ST.online);
    var stopBtn = qs('[data-a="stop"]', b);
    if (stopBtn) stopBtn.disabled = !ST.online;
    var txt = qs('[data-banner-txt]', b);
    if (txt) {
      txt.textContent = '未检测到本机诊断服务 ' + apiHost() + '（请先手动开启 dagu-diagd）';
    }
  }

  /* --------------------------------------------------------------- 内核 */
  function appendLines(kind, txt, append) {
    var lines = String(txt == null ? '' : txt).split('\n');
    if (lines.length && lines[lines.length - 1] === '') lines.pop();
    if (!append) ST.lines[kind] = [];
    var arr = ST.lines[kind];
    for (var i = 0; i < lines.length; i++) arr.push(lines[i]);
    if (arr.length > MAX_LINES) arr.splice(0, arr.length - MAX_LINES);
    paintLog(kind);
  }

  function paintLog(kind) {
    var out = qs('[data-out="' + kind + '"]');
    if (!out) return;
    var q = (qs('[data-f="' + kind + '"]') || {}).value || '';
    var lines = ST.lines[kind] || [];
    if (q) {
      var lq = String(q).toLowerCase();
      lines = lines.filter(function (l) { return l.toLowerCase().indexOf(lq) >= 0; });
    }
    var txt = lines.length ? lines.join('\n') : '（空）';
    if (out.textContent !== txt) out.textContent = txt;
    if (kind === 'klog') out.scrollTop = out.scrollHeight;
  }

  async function kFetch(tail) {
    var cursor = tail ? 'tail' : (ST.cursor || 'next');
    try {
      var j = await fetchAgent('/api/logs/kernel?source=klog&cursor=' +
        encodeURIComponent(cursor) + '&max=16384', { timeout: 5000 });
      var txt = textOf(j);
      var next = cursorOf(j);
      if (next) ST.cursor = next;
      else if (tail) ST.cursor = '';
      appendLines('klog', txt, !tail);
      ST.kFail = 0;
      setStatus('pass', 'KLOG ' + ST.lines.klog.length + ' 行');
      if (tail) logg('内核日志 ' + ST.lines.klog.length + ' 行', 'ok');
    } catch (e) {
      if (isAbort(e)) return;
      ST.kFail++;
      if (ST.follow && ST.kFail >= 2) stopFollow();
      fail('内核日志', e);
    }
  }

  function startFollow() {
    stopFollow();
    ST.follow = setInterval(function () {
      if (document.hidden) { stopFollow(); return; }
      kFetch(false);
    }, FOLLOW_MS);
    var b = qs('[data-a="k-follow"]');
    if (b) { b.classList.add('on'); b.textContent = '跟流中 ●'; }
    logg('内核日志自动跟流 · ' + (FOLLOW_MS / 1000) + 's', 'info');
  }

  function stopFollow() {
    if (ST.follow) { clearInterval(ST.follow); ST.follow = 0; }
    var b = qs('[data-a="k-follow"]');
    if (b) { b.classList.remove('on'); b.textContent = '自动跟流'; }
  }

  /* ------------------------------------------------------------- 用户态 */
  async function osFetch() {
    var since = (qs('[data-f="since"]') || {}).value || '30';
    var limit = (qs('[data-f="limit"]') || {}).value || '200';
    var proc = (qs('[data-f="proc"]') || {}).value || '';
    var subsys = (qs('[data-f="subsys"]') || {}).value || '';
    var q = '/api/logs/userspace?since_s=' + encodeURIComponent(since) +
      '&limit=' + encodeURIComponent(limit);
    if (proc) q += '&process=' + encodeURIComponent(proc);
    if (subsys) q += '&subsystem=' + encodeURIComponent(subsys);
    try {
      var j = await fetchAgent(q, { timeout: 6000 });
      ST.lines.oslog = [];
      appendLines('oslog', textOf(j), false);
      setStatus('pass', 'OSLog ' + ST.lines.oslog.length + ' 行');
      logg('用户态日志 ' + ST.lines.oslog.length + ' 行', 'ok');
    } catch (e) {
      if (!isAbort(e)) fail('用户态日志', e);
    }
  }

  /* --------------------------------------------------------------- 崩溃 */
  async function loadCrashes() {
    var box = qs('[data-out="crash-list"]');
    if (!box) return;
    try {
      var j = await fetchAgent('/api/logs/crashes?limit=30', { timeout: 6000 });
      var files = filesOf(j);
      ST.crashes = files;
      if (!files.length) {
        box.innerHTML = '<p class="lg-hint" style="padding:10px">无崩溃日志</p>';
        setStatus('pass', '无崩溃日志');
        return;
      }
      box.innerHTML = files.map(function (f) {
        return '<button type="button" class="lg-file" data-crash="' + esc(f.name) + '">' +
          '<span class="lf-n">' + esc(f.name) + '</span>' +
          '<span class="lf-s">' + esc(sizeTxt(f.size)) + '</span></button>';
      }).join('');
      setStatus('pass', '崩溃日志 ' + files.length + ' 个');
      logg('崩溃日志 ' + files.length + ' 个', 'ok');
    } catch (e) {
      if (isAbort(e)) return;
      box.innerHTML = '<p class="lg-hint" style="padding:10px">列表读取失败 · ' +
        esc(errMsg(e)) + '</p>';
      fail('崩溃列表', e);
    }
  }

  async function openCrash(name) {
    ST.crashFile = name;
    qsa('[data-crash]').forEach(function (b) {
      b.classList.toggle('on', b.getAttribute('data-crash') === name);
    });
    var out = qs('[data-out="crash"]');
    if (out) out.textContent = '读取 ' + name + ' …';
    try {
      var j = await fetchAgent('/api/logs/crashes/' + encodeURIComponent(name), { timeout: 8000 });
      var txt = typeof j === 'string' ? j : textOf(j);
      var lines = txt.split('\n');
      if (lines.length > MAX_LINES) {
        lines = lines.slice(0, MAX_LINES);
        lines.push('… 已截断（预览上限 ' + MAX_LINES + ' 行），下载查看完整文件');
      }
      if (out) {
        out.textContent = lines.join('\n') || '（空）';
        out.scrollTop = 0;
      }
      setStatus('pass', '崩溃 ' + name);
    } catch (e) {
      if (isAbort(e)) return;
      if (out) out.textContent = '读取失败：' + errMsg(e);
      fail('崩溃预览', e);
    }
  }

  function dlCrash() {
    var out = qs('[data-out="crash"]');
    if (!ST.crashFile || !out) { toast('先选择一个 .ips 文件'); return; }
    var ok = download(ST.crashFile, out.textContent || '');
    toast(ok ? '已下载 ' + ST.crashFile : '下载失败');
  }

  function dlText(kind, label) {
    var lines = ST.lines[kind] || [];
    if (!lines.length) { toast('暂无内容'); return; }
    var ext = kind === 'klog' ? '.log' : '.txt';
    var name = 'dagu-' + label + '-' + stampTxt() + ext;
    var ok = download(name, lines.join('\n') + '\n');
    toast(ok ? '已下载 ' + name : '下载失败');
  }

  function stampTxt() {
    var d = new Date();
    function p(n) { return n < 10 ? '0' + n : '' + n; }
    return d.getFullYear() + p(d.getMonth() + 1) + p(d.getDate()) + '-' + p(d.getHours()) + p(d.getMinutes());
  }

  /* --------------------------------------------------------------- 节点 */
  /* 节点表 / 模块掩码 / RW 写入统一由 app.js 的 nodesPanel 提供 */

  function refreshNodes() {
    if (NP) NP.refresh();
  }

  /* ------------------------------------------------------------- 服务控制 */
  function retry() {
    logg('重试本机服务 ' + api(), 'info');
    var d = D();
    if (d && d.reconnectTelemetry) d.reconnectTelemetry();
    refreshNodes();
  }

  async function stopService() {
    try {
      await fetchAgent('/api/stop', { method: 'POST', timeout: 3000 });
      toast('已请求停止 dagu-diagd');
      logg('已请求停止本机服务', 'warn');
      setTimeout(function () {
        var d = D();
        if (d && d.reconnectTelemetry) d.reconnectTelemetry();
      }, 700);
    } catch (e) {
      if (!isAbort(e)) { toast('停止失败'); fail('停止服务', e); }
    }
  }

  /* --------------------------------------------------------------- 注册 */
  var mod = {
    id: ID,
    name: '系统日志',
    icon: '🧾',
    driver: 'Kernel · OSLog · Crash',
    order: 8,
    card: true,
    mount: mount,
    onShow: function () {
      if (!offTele) {
        var d = D();
        if (d && d.onTelemetry) offTele = d.onTelemetry(onTele);
      }
      var t = D() && D().getTelemetry ? D().getTelemetry() : null;
      if (t) onTele(t);
      paintBanner();
      if (ST.tab === 'nodes') refreshNodes();
    },
    onHide: function () {
      stopFollow();
      abortAll();
      if (offTele) { try { offTele(); } catch (e) { /* 忽略 */ } offTele = null; }
    }
  };

  (function boot() {
    function tryRegister() {
      var d = window.DaguLab;
      if (!d || typeof d.registerModule !== 'function') return false;
      try { d.registerModule(mod); } catch (e) { console.error('[logs] registerModule 失败', e); }
      return true;
    }
    if (tryRegister()) return;
    var tries = 0;
    var iv = setInterval(function () {
      tries++;
      if (tryRegister() || tries > 120) clearInterval(iv);
    }, 50);
  })();
})();
