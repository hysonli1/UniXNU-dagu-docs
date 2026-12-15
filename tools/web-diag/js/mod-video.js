/* ============================================================================
 * dagu Hardware Lab · mod-video.js
 *   模块 1  decode  视频硬解   order 2   AppleD5500 · IRIS2
 *   模块 2  encode  视频硬编   order 3   VtParavirt ver=3
 * 只依赖 app.js 暴露的 DaguLab 全局接口 + 后端 GET /api/videos。
 * 自包含渲染与 scoped 样式，不触碰任何其它文件。
 * ==========================================================================*/
(function () {
  'use strict';

  var STYLE_ID = 'dagu-mv-style';

  var CSS = `
.mv{--bg:#161a22;--bd:#252b36;--fg:#dfe4ee;--mut:#7c8698;--acc:#3f7dff;--ok:#35c46b;--warn:#ffb02e;--bad:#ff5a5f;
  color:var(--fg);font-family:-apple-system,"PingFang SC",system-ui,sans-serif;font-size:13px;line-height:1.45;-webkit-text-size-adjust:100%}
.mv *{box-sizing:border-box}
.mv-card{background:var(--bg);border:1px solid var(--bd);border-radius:10px;padding:8px;margin:0 0 8px}
.mv-head{display:flex;align-items:baseline;justify-content:space-between;gap:8px;margin:0 0 6px}
.mv-h{font-size:10.5px;font-weight:700;color:var(--mut);letter-spacing:.4px;margin:0 0 4px}
.mv-hint{font-size:11px;color:var(--mut);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.mv-srcs{display:grid;grid-template-columns:repeat(auto-fill,minmax(112px,1fr));gap:5px}
.mv-btn{min-height:42px;padding:5px 10px;border:1px solid #2c3648;border-radius:8px;background:#1b2130;color:var(--fg);
  font-family:inherit;font-size:12px;font-weight:600;line-height:1.3;cursor:pointer;
  display:flex;flex-direction:column;justify-content:center;gap:2px;text-align:left;
  transition:background .12s,border-color .12s;-webkit-tap-highlight-color:transparent}
.mv-btn:hover{background:#232c3e}
.mv-btn.on{border-color:var(--acc);background:#182c4e;color:#cfe0ff}
.mv-btn.pri{background:#1d4ed8;border-color:#2f6bff;color:#fff}
.mv-btn[disabled]{opacity:.4;cursor:default}
.mv-s2{font-size:10px;font-weight:500;color:var(--mut)}
.mv-ctrl{display:flex;flex-wrap:wrap;gap:5px;margin:8px 0 0}
.mv-ctrl>.mv-btn{flex:1 1 96px;align-items:center;flex-direction:row;justify-content:center;text-align:center}
.mv-metrics{display:grid;grid-template-columns:repeat(auto-fill,minmax(96px,1fr));gap:1px;background:var(--bd);
  border:1px solid var(--bd);border-radius:8px;overflow:hidden;margin:0 0 8px}
.mv-m{background:#12161d;padding:5px 7px;min-width:0;display:flex;flex-direction:column;gap:1px}
.mv-k{font-size:9.5px;color:var(--mut);letter-spacing:.3px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.mv-v{font-size:12.5px;font-weight:700;font-variant-numeric:tabular-nums;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.mv-v.ok{color:var(--ok)}.mv-v.warn{color:var(--warn)}.mv-v.bad{color:var(--bad)}
.mv-video,.mv-pane canvas,.mv-pane video{width:100%;display:block;background:#000;border:1px solid var(--bd);border-radius:8px}
.mv-video{max-height:44vh;object-fit:contain}
.mv-cv-wrap{display:grid;grid-template-columns:1fr 1fr;gap:6px;margin:8px 0 0}
.mv-pane{min-width:0}
.mv-pane canvas,.mv-pane video{max-height:34vh;object-fit:contain}
.mv-tabs{display:flex;gap:5px}
.mv-tabs>.mv-btn{flex:1}
.mv-tbl{width:100%;border-collapse:collapse;font-size:11px;font-variant-numeric:tabular-nums;margin:6px 0 0}
.mv-tbl th{text-align:left;font-size:9.5px;color:var(--mut);font-weight:700;letter-spacing:.3px;
  padding:4px 5px;border-bottom:1px solid var(--bd);white-space:nowrap}
.mv-tbl td{padding:4px 5px;border-bottom:1px solid #1c222e;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;max-width:132px}
.mv-tbl tr:last-child td{border-bottom:0}
.mv-tbl td.ok{color:var(--ok)}.mv-tbl td.bad{color:var(--bad)}
@media (max-width:560px){.mv-cv-wrap{grid-template-columns:1fr}}
`;

  /* ---------------------------------------------------------------- helpers */

  function injectStyle() {
    if (document.getElementById(STYLE_ID)) return;
    var s = document.createElement('style');
    s.id = STYLE_ID;
    s.textContent = CSS;
    (document.head || document.documentElement).appendChild(s);
  }

  function el(tag, cls, txt) {
    var n = document.createElement(tag);
    if (cls) n.className = cls;
    if (txt != null) n.textContent = txt;
    return n;
  }

  function logg(id, msg, level) {
    try {
      var L = window.DaguLab;
      if (L && typeof L.log === 'function') L.log(id, msg, level || 'info');
    } catch (e) { /* 日志失败不影响测试 */ }
  }

  function stat(id, state, summary) {
    try {
      var L = window.DaguLab;
      if (L && typeof L.setStatus === 'function') L.setStatus(id, state, summary);
    } catch (e) { /* ignore */ }
  }

  function sleep(ms) { return new Promise(function (r) { setTimeout(r, ms); }); }

  function fmtMB(bytes) { return (bytes / 1048576).toFixed(1) + 'MB'; }

  function fmtBytes(b) {
    if (b >= 1048576) return (b / 1048576).toFixed(2) + 'MB';
    if (b >= 1024) return (b / 1024).toFixed(1) + 'KB';
    return b + 'B';
  }

  function mbps(bytes, ms) {
    if (!(ms > 0)) return '—';
    return (bytes * 8 / (ms / 1000) / 1e6).toFixed(1);
  }

  function fmtTime(v) {
    if (!isFinite(v) || v < 0) return '—';
    var m = Math.floor(v / 60), s = Math.floor(v % 60);
    return m + ':' + (s < 10 ? '0' : '') + s;
  }

  /* 指标条：返回 { 标签 -> 数值节点 } */
  function metricStrip(host, keys) {
    var wrap = el('div', 'mv-metrics');
    var cells = {};
    keys.forEach(function (k) {
      var c = el('div', 'mv-m');
      var kk = el('div', 'mv-k', k);
      var vv = el('div', 'mv-v', '—');
      c.appendChild(kk); c.appendChild(vv);
      wrap.appendChild(c);
      cells[k] = vv;
    });
    host.appendChild(wrap);
    return cells;
  }

  function setM(cells, key, val, cls) {
    var c = cells[key];
    if (!c) return;
    c.textContent = val == null ? '—' : String(val);
    c.className = 'mv-v' + (cls ? ' ' + cls : '');
  }

  /* 文件名 → 紧凑标签：4K / 60fps / HEVC 10-bit */
  function parseTags(name) {
    var base = String(name || '').replace(/\.[a-z0-9]+$/i, '');
    var toks = base.split(/[_\-.]+/).filter(Boolean);
    var res = '', fps = '', codec = '';
    for (var i = 0; i < toks.length; i++) {
      var t = toks[i].toLowerCase();
      if (!res) {
        if (t === '8k') { res = '8K'; continue; }
        if (t === '4kdci') { res = '4K DCI'; continue; }
        if (t === '4k') { res = '4K'; continue; }
        if (t === '2k') { res = '2K'; continue; }
        var rm = /^(\d{3,4})p$/.exec(t);
        if (rm) { res = rm[1] + 'p'; continue; }
      }
      if (!fps && /^\d{2,3}$/.test(t)) {
        var n = parseInt(t, 10);
        if (n >= 15 && n <= 480) { fps = n + 'fps'; continue; }
      }
      if (!codec) {
        if (t === 'h264' || t === 'avc' || t === 'avc1') { codec = 'H.264'; continue; }
        if (t === 'hevc' || t === 'h265') { codec = 'HEVC'; continue; }
        var hm = /^hevc(\d+)$/.exec(t);
        if (hm) { codec = 'HEVC ' + hm[1] + '-bit'; continue; }
        var am = /^h264(\d+)$/.exec(t);
        if (am) { codec = 'H.264 ' + am[1] + '-bit'; continue; }
      }
    }
    var parts = [];
    if (res) parts.push(res);
    if (fps) parts.push(fps);
    if (codec) parts.push(codec);
    if (!parts.length) parts.push(base || '未知');
    return { label: parts.join(' '), res: res || ('—'), codec: codec, fps: fps };
  }

  /* =========================================================== 解码模块 == */

  function createDecode() {
    var ID = 'decode';
    var S = {
      list: [], cur: -1, timer: 0, t0: 0, first: null, lastFrames: -1, lastAt: 0,
      fps: 0, passed: false, loading: false, rvfc: 0
    };
    var D = {}, M = {}, BTNS = [];

    var KEYS = ['片名', '分辨率', '时长', '总帧', '掉帧', '掉帧率', '实时 fps', '首帧'];

    function build(container) {
      injectStyle();
      if (D.root) { container.appendChild(D.root); return; }
      var root = el('div', 'mv');
      root.innerHTML =
        '<div class="mv-card">' +
          '<div class="mv-head"><span class="mv-h">片源</span><span class="mv-hint" data-r="hint">加载中…</span></div>' +
          '<div class="mv-srcs" data-r="srcs"></div>' +
        '</div>' +
        '<div class="mv-card">' +
          '<div data-r="metrics"></div>' +
          '<video class="mv-video" data-r="video" controls playsinline preload="metadata"></video>' +
          '<div class="mv-ctrl">' +
            '<button class="mv-btn" data-a="play">播放</button>' +
            '<button class="mv-btn" data-a="mute">静音</button>' +
            '<button class="mv-btn" data-a="next">下一个片子</button>' +
            '<button class="mv-btn" data-a="stop">停止</button>' +
          '</div>' +
        '</div>';

      D.root = root;
      D.srcs = root.querySelector('[data-r="srcs"]');
      D.hint = root.querySelector('[data-r="hint"]');
      D.video = root.querySelector('[data-r="video"]');
      D.btnPlay = root.querySelector('[data-a="play"]');
      var btnMute = root.querySelector('[data-a="mute"]');
      var btnNext = root.querySelector('[data-a="next"]');
      var btnStop = root.querySelector('[data-a="stop"]');
      M = metricStrip(root.querySelector('[data-r="metrics"]'), KEYS);

      D.btnPlay.addEventListener('click', function () {
        var v = D.video;
        if (!v.src) { logg(ID, '先选片源', 'warn'); return; }
        if (v.paused) {
          var p = v.play();
          if (p && p.catch) p.catch(function (e) { logg(ID, '播放受限: ' + e.message, 'warn'); });
        } else { v.pause(); }
      });
      btnMute.addEventListener('click', function () {
        D.video.muted = !D.video.muted;
        btnMute.textContent = D.video.muted ? '取消静音' : '静音';
      });
      btnNext.addEventListener('click', function () {
        if (!S.list.length) return;
        select((S.cur + 1) % S.list.length);
      });
      btnStop.addEventListener('click', function () { stopAll(false); });

      var v = D.video;
      v.addEventListener('play', function () { D.btnPlay.textContent = '暂停'; startTimer(); });
      v.addEventListener('pause', function () { D.btnPlay.textContent = '播放'; });
      v.addEventListener('loadedmetadata', function () {
        setM(M, '分辨率', v.videoWidth + '×' + v.videoHeight);
        setM(M, '时长', '0:00 / ' + fmtTime(v.duration));
      });
      v.addEventListener('playing', function () {
        if (S.first === null && S.t0) { S.first = performance.now() - S.t0; setM(M, '首帧', Math.round(S.first) + 'ms', 'ok'); }
      });
      v.addEventListener('ended', function () {
        stopTimer();
        logg(ID, '播放结束', 'info');
      });
      v.addEventListener('error', function () {
        var err = v.error;
        var code = err ? err.code : '?';
        var msg = '解码失败 code=' + code + (err && err.message ? ' ' + err.message : '');
        logg(ID, msg, 'err');
        stopTimer();
        stat(ID, 'fail', '解码失败 ' + code);
      });

      container.appendChild(root);
      loadList();
    }

    function loadList() {
      if (S.loading) return;
      S.loading = true;
      D.hint.textContent = '拉取中…';
      fetch('/api/videos', { cache: 'no-store' })
        .then(function (r) { if (!r.ok) throw new Error('HTTP ' + r.status); return r.json(); })
        .then(function (list) {
          S.list = (Array.isArray(list) ? list : []).filter(function (x) { return x && x.url; });
          renderList();
          D.hint.textContent = S.list.length ? (S.list.length + ' 条') : '无片源';
          if (S.list.length) logg(ID, '片源 ' + S.list.length + ' 条', 'info');
          else { logg(ID, '片源为空', 'warn'); stat(ID, 'idle', '无片源'); }
        })
        .catch(function (e) {
          D.hint.textContent = '加载失败';
          logg(ID, '片源加载失败: ' + e.message, 'err');
          stat(ID, 'fail', '片源加载失败');
        })
        .then(function () { S.loading = false; });
    }

    function renderList() {
      D.srcs.innerHTML = '';
      BTNS = [];
      S.list.forEach(function (src, i) {
        var tag = parseTags(src.name);
        var b = el('button', 'mv-btn');
        var l1 = el('span', null, tag.label);
        var l2 = el('span', 'mv-s2', src.size ? fmtMB(src.size) : '—');
        b.appendChild(l1); b.appendChild(l2);
        b.title = src.name;
        b.addEventListener('click', function () { select(i); });
        D.srcs.appendChild(b);
        BTNS.push(b);
      });
    }

    function markActive(i) {
      for (var k = 0; k < BTNS.length; k++) BTNS[k].classList.toggle('on', k === i);
    }

    function select(i) {
      var src = S.list[i];
      if (!src) return;
      var v = D.video;
      S.cur = i;
      S.first = null; S.passed = false; S.lastFrames = -1; S.liveFps = 0; S.fps = 0;
      if (S.rvfc && v.cancelVideoFrameCallback) { try { v.cancelVideoFrameCallback(S.rvfc); } catch (e) {} }
      S.rvfc = 0;
      markActive(i);
      resetMetrics();
      var tag = parseTags(src.name);
      setM(M, '片名', tag.label + ' · ' + shortName(src.name));
      stat(ID, 'running', tag.label);
      logg(ID, '▶ ' + shortName(src.name) + ' · ' + tag.label + (src.size ? ' · ' + fmtMB(src.size) : ''), 'info');

      v.pause();
      v.muted = false;
      v.src = src.url;
      v.load();
      S.t0 = performance.now();
      if (v.requestVideoFrameCallback) {
        S.rvfc = v.requestVideoFrameCallback(function () {
          S.rvfc = 0;
          if (S.first === null) { S.first = performance.now() - S.t0; setM(M, '首帧', Math.round(S.first) + 'ms', 'ok'); }
        });
      }
      var p = v.play();
      if (p && p.catch) {
        p.catch(function (e) {
          logg(ID, '自动播放受限(' + e.name + ')，改静音重试', 'warn');
          v.muted = true;
          var p2 = v.play();
          if (p2 && p2.catch) p2.catch(function (e2) { logg(ID, '播放失败: ' + e2.message, 'err'); stat(ID, 'fail', '播放失败'); });
        });
      }
      startTimer();
    }

    function shortName(n) {
      var s = String(n || '');
      return s.length > 26 ? s.slice(0, 24) + '…' : s;
    }

    function resetMetrics() {
      KEYS.forEach(function (k) { setM(M, k, '—'); });
    }

    function startTimer() { if (S.timer) return; S.timer = setInterval(tick, 500); }
    function stopTimer() { if (S.timer) { clearInterval(S.timer); S.timer = 0; } }

    function tick() {
      var v = D.video;
      if (!v || !v.src) return;
      var q = (typeof v.getVideoPlaybackQuality === 'function') ? v.getVideoPlaybackQuality() : null;
      var total = q ? q.totalVideoFrames : 0;
      var dropped = q ? q.droppedVideoFrames : 0;
      var now = performance.now();
      if (S.lastFrames >= 0 && total > S.lastFrames && !v.paused) {
        var dt = (now - S.lastAt) / 1000;
        if (dt > 0) S.fps = (total - S.lastFrames) / dt;
      }
      S.lastFrames = total;
      S.lastAt = now;

      var dur = isFinite(v.duration) ? v.duration : NaN;
      var rate = total > 0 ? (dropped / total) * 100 : 0;
      setM(M, '分辨率', v.videoWidth ? (v.videoWidth + '×' + v.videoHeight) : '—');
      setM(M, '时长', fmtTime(v.currentTime) + ' / ' + fmtTime(dur));
      setM(M, '总帧', total || '—');
      setM(M, '掉帧', dropped || '0', dropped > 0 ? 'warn' : 'ok');
      setM(M, '掉帧率', total > 0 ? rate.toFixed(1) + '%' : '—',
        total > 0 ? (rate > 10 ? 'bad' : (rate > 0 ? 'warn' : 'ok')) : '');
      setM(M, '实时 fps', v.paused ? '—' : (S.fps ? S.fps.toFixed(1) : '—'));
      if (S.first !== null) setM(M, '首帧', Math.round(S.first) + 'ms', 'ok');

      if (!S.passed && total >= 15 && !v.paused) {
        S.passed = true;
        var res = v.videoWidth ? (v.videoWidth + '×' + v.videoHeight) : '已播';
        stat(ID, 'pass', res + ' · 掉帧' + rate.toFixed(1) + '%');
        logg(ID, 'PASS ' + res + ' · 掉帧' + rate.toFixed(1) + '% · ' + S.fps.toFixed(1) + 'fps', 'pass');
      }
    }

    function stopAll(quiet) {
      var v = D.video;
      stopTimer();
      if (v) {
        try { v.pause(); } catch (e) {}
        try { if (S.rvfc && v.cancelVideoFrameCallback) v.cancelVideoFrameCallback(S.rvfc); } catch (e) {}
        S.rvfc = 0;
        try { v.removeAttribute('src'); v.load(); } catch (e) {}
      }
      S.cur = -1; S.passed = false; S.first = null; S.lastFrames = -1; S.fps = 0;
      markActive(-1);
      resetMetrics();
      if (!quiet) {
        stat(ID, 'idle', '已停止');
        logg(ID, '■ 停止', 'info');
      }
    }

    return {
      id: ID,
      name: '视频硬解',
      icon: '🎬',
      driver: 'AppleD5500 · IRIS2',
      order: 2,
      mount: function (container) { try { build(container); } catch (e) { logg(ID, '挂载失败: ' + e.message, 'err'); } },
      onShow: function () { if (!S.list.length && D.root) loadList(); },
      onHide: function () {
        stopTimer();
        if (D.video) { try { D.video.pause(); } catch (e) {} }
      }
    };
  }

  /* =========================================================== 编码模块 == */

  var BARS = ['#ebebeb', '#ebeb10', '#10ebeb', '#10eb10', '#eb10eb', '#eb1010', '#1010eb', '#101010'];

  function drawSrc(ctx, w, h, idx) {
    var bw = w / BARS.length;
    for (var i = 0; i < BARS.length; i++) {
      ctx.fillStyle = BARS[i];
      ctx.fillRect(i * bw, 0, bw + 1, h);
    }
    var bx = (idx * 18) % Math.max(1, w - 160);
    var by = Math.floor(h * 0.35 + Math.sin(idx * 0.15) * h * 0.2);
    ctx.fillStyle = '#000'; ctx.fillRect(bx - 4, by - 4, 168, 108);
    ctx.fillStyle = '#ff3b30'; ctx.fillRect(bx, by, 160, 100);
    ctx.fillStyle = '#fff';
    ctx.font = 'bold ' + Math.round(h / 12) + 'px monospace';
    ctx.fillText('DAGU ENC #' + idx + ' ' + w + 'x' + h, 32, Math.round(h * 0.15));
  }

  function makeCanvasFrame(ctx, cv, w, h, i) {
    ctx.fillStyle = 'hsl(' + ((i * 35) % 360) + ',70%,40%)';
    ctx.fillRect(0, 0, w, h);
    ctx.fillStyle = '#fff';
    ctx.font = 'bold ' + Math.round(h / 12) + 'px sans-serif';
    ctx.fillText('F#' + i, 120, Math.round(h * 0.2));
    return new VideoFrame(cv, { timestamp: i * 33333, duration: 33333 });
  }

  function makeNv12Frame(w, h, i) {
    var ySize = w * h, uvSize = (w * h) / 2;
    var buf = new Uint8Array(ySize + uvSize);
    buf.fill((40 + i * 15) & 0xff, 0, ySize);
    buf.fill(128, ySize);
    return new VideoFrame(buf, {
      format: 'NV12', codedWidth: w, codedHeight: h,
      timestamp: i * 33333, duration: 33333
    });
  }

  var CASES_EFGH = [
    { id: 'E', label: 'E · Fast', name: 'E_Canvas_AVC_Quality_Fast10', codec: 'avc1.4d0028', fmt: 'avc', lm: 'quality', nv12: false, delay: 0 },
    { id: 'F', label: 'F · HEVC Slow', name: 'F_Canvas_HEVC_Quality_Slow10', codec: 'hvc1.1.6.L120.B0', fmt: null, lm: 'quality', nv12: false, delay: 120 },
    { id: 'G', label: 'G · HEVC NV12', name: 'G_NV12_HEVC_Quality_Slow10', codec: 'hvc1.1.6.L120.B0', fmt: null, lm: 'quality', nv12: true, delay: 120 },
    { id: 'H', label: 'H · Fast NV12', name: 'H_NV12_AVC_Quality_Fast10', codec: 'avc1.4d0028', fmt: 'avc', lm: 'quality', nv12: true, delay: 0 }
  ];

  var CASES_ABCD = [
    { id: 'A', label: 'A · AVC Slow', name: 'A_Canvas_AVC_Quality_Slow10', codec: 'avc1.4d0028', fmt: 'avc', lm: 'quality', nv12: false, delay: 120 },
    { id: 'B', label: 'B · AVC NV12', name: 'B_NV12_AVC_Quality_Slow10', codec: 'avc1.4d0028', fmt: 'avc', lm: 'quality', nv12: true, delay: 120 },
    { id: 'C', label: 'C · AnnexB', name: 'C_Canvas_AnnexB_Quality_Slow10', codec: 'avc1.4d0028', fmt: 'annexb', lm: 'quality', nv12: false, delay: 120 },
    { id: 'D', label: 'D · Realtime', name: 'D_Canvas_AVC_Realtime_Slow10', codec: 'avc1.4d0028', fmt: 'avc', lm: 'realtime', nv12: false, delay: 120 }
  ];

  function createEncode() {
    var ID = 'encode';
    var st = {
      tab: 'main', drawing: false, drawRaf: 0, rec: null, recStream: null, recTimer: 0,
      dec: null, decRaf: 0, decLatest: null, pbTimer: 0, abort: false, matrixBusy: false,
      blob: null, blobUrl: null, blobName: '', lastWC: null
    };
    var D = {}, M = {}, mx = null, mxCtx = null;
    var KEYS = ['编码帧', 'Key 帧', '字节 · 码率', '耗时 · fps', '回放解码'];

    function build(container) {
      injectStyle();
      if (D.root) { container.appendChild(D.root); return; }
      var root = el('div', 'mv');
      root.innerHTML =
        '<div class="mv-card">' +
          '<div class="mv-tabs">' +
            '<button class="mv-btn on" data-t="main">常规硬编实测</button>' +
            '<button class="mv-btn" data-t="matrix">H.264/HEVC 对照矩阵</button>' +
          '</div>' +
        '</div>' +
        '<div class="mv-card" data-p="main">' +
          '<div class="mv-ctrl">' +
            '<button class="mv-btn pri" data-a="rec720">MediaRecorder 720p H.264 (5s)</button>' +
            '<button class="mv-btn pri" data-a="rec1080">MediaRecorder 1080p H.264 (5s)</button>' +
            '<button class="mv-btn pri" data-a="wc264">WebCodecs H.264 1080p (90帧)</button>' +
            '<button class="mv-btn pri" data-a="wchev">WebCodecs HEVC 1080p (90帧)</button>' +
          '</div>' +
          '<div data-r="metrics" style="margin-top:8px"></div>' +
          '<div class="mv-ctrl">' +
            '<button class="mv-btn" data-a="replay">重播</button>' +
            '<button class="mv-btn" data-a="stop">停止</button>' +
            '<button class="mv-btn" data-a="download" disabled>下载 MP4</button>' +
          '</div>' +
          '<div class="mv-cv-wrap">' +
            '<div class="mv-pane"><div class="mv-h">源画布</div>' +
              '<canvas data-r="cv" width="1280" height="720"></canvas></div>' +
            '<div class="mv-pane"><div class="mv-h" data-r="pbTitle">回放区</div>' +
              '<video data-r="vp" controls playsinline muted style="display:none"></video>' +
              '<canvas data-r="pc" width="1280" height="720" style="display:none"></canvas></div>' +
          '</div>' +
        '</div>' +
        '<div class="mv-card" data-p="matrix" hidden>' +
          '<div class="mv-ctrl">' +
            '<button class="mv-btn pri" data-a="efgh">跑 E/F/G/H (Fast/HEVC)</button>' +
            '<button class="mv-btn" data-a="abcd">跑 A/B/C/D (Slow/AnnexB/RT)</button>' +
            '<button class="mv-btn" data-a="mstop">停止</button>' +
          '</div>' +
          '<table class="mv-tbl"><thead><tr>' +
            '<th>Case</th><th>输入</th><th>编码</th><th>结果</th><th>首帧 ts</th>' +
          '</tr></thead><tbody data-r="tb"></tbody></table>' +
        '</div>';

      D.root = root;
      D.paneMain = root.querySelector('[data-p="main"]');
      D.paneMatrix = root.querySelector('[data-p="matrix"]');
      D.cv = root.querySelector('[data-r="cv"]');
      D.cvCtx = D.cv.getContext('2d');
      D.vp = root.querySelector('[data-r="vp"]');
      D.pc = root.querySelector('[data-r="pc"]');
      D.pcCtx = D.pc.getContext('2d');
      D.pbTitle = root.querySelector('[data-r="pbTitle"]');
      D.tb = root.querySelector('[data-r="tb"]');
      D.btnDl = root.querySelector('[data-a="download"]');
      D.tabMain = root.querySelector('[data-t="main"]');
      D.tabMatrix = root.querySelector('[data-t="matrix"]');
      M = metricStrip(root.querySelector('[data-r="metrics"]'), KEYS);

      root.addEventListener('click', function (ev) {
        var t = ev.target;
        if (!t || !t.closest) return;
        var hit = t.closest('[data-a],[data-t]');
        if (!hit || !root.contains(hit)) return;
        var a = hit.getAttribute('data-a');
        if (a) { act(a); return; }
        switchTab(hit.getAttribute('data-t'));
      });

      D.vp.addEventListener('ended', function () { stopPbTimer(); logg(ID, '回放结束', 'info'); });

      container.appendChild(root);
      setTab('main');
    }

    function switchTab(name) {
      if (name !== 'main' && name !== 'matrix') return;
      if (st.tab !== name) { stopAll(true); }
      setTab(name);
    }

    function setTab(name) {
      st.tab = name;
      D.tabMain.classList.toggle('on', name === 'main');
      D.tabMatrix.classList.toggle('on', name === 'matrix');
      D.paneMain.hidden = name !== 'main';
      D.paneMatrix.hidden = name !== 'matrix';
    }

    function act(a) {
      switch (a) {
        case 'rec720': startRec(1280, 720, 5000, 'video/mp4;codecs=avc1.42E01E', 'Rec 720p'); break;
        case 'rec1080': startRec(1920, 1080, 5000, 'video/mp4;codecs=avc1.640028', 'Rec 1080p'); break;
        case 'wc264': runWC('avc1.4d0028', 1920, 1080, 90, 'H264 1080p'); break;
        case 'wchev': runWC('hvc1.1.6.L120.90', 1920, 1080, 90, 'HEVC 1080p'); break;
        case 'replay': replay(); break;
        case 'stop': stopAll(false); break;
        case 'download': download(); break;
        case 'efgh': runMatrix('efgh'); break;
        case 'abcd': runMatrix('abcd'); break;
        case 'mstop': st.abort = true; logg(ID, '矩阵停止请求', 'warn'); break;
      }
    }

    /* ---------------------------------------------------- 画布 / 定时器 */

    function startDraw(w, h, onFrame) {
      st.drawing = true;
      var frame = 0;
      var loop = function () {
        if (!st.drawing) return;
        drawSrc(D.cvCtx, w, h, frame++);
        if (onFrame && frame % 15 === 0) onFrame(frame);
        st.drawRaf = requestAnimationFrame(loop);
      };
      st.drawRaf = requestAnimationFrame(loop);
      return function () { return frame; };
    }

    function stopDraw() {
      st.drawing = false;
      if (st.drawRaf) { cancelAnimationFrame(st.drawRaf); st.drawRaf = 0; }
    }

    function stopPbTimer() { if (st.pbTimer) { clearInterval(st.pbTimer); st.pbTimer = 0; } }

    function startPbTimer() {
      stopPbTimer();
      st.pbTimer = setInterval(function () {
        var q = (typeof D.vp.getVideoPlaybackQuality === 'function') ? D.vp.getVideoPlaybackQuality() : null;
        if (q && q.totalVideoFrames) setM(M, '回放解码', q.totalVideoFrames + ' 帧');
        if (D.vp.ended || D.vp.paused) stopPbTimer();
      }, 400);
    }

    function resetMain() {
      st.abort = false;
      ['编码帧', 'Key 帧', '字节 · 码率', '耗时 · fps', '回放解码'].forEach(function (k) { setM(M, k, '—'); });
    }

    /* ------------------------------------------------------- MediaRecorder */

    function startRec(w, h, durMs, mime, tag) {
      if (typeof MediaRecorder === 'undefined') {
        logg(ID, 'MediaRecorder 不可用', 'err');
        stat(ID, 'fail', '无 MediaRecorder');
        return;
      }
      stopAll(true);
      resetMain();
      stopPbTimer();
      D.vp.style.display = 'block';
      D.pc.style.display = 'none';
      D.pbTitle.textContent = '回放区 · MediaRecorder';
      D.cv.width = w; D.cv.height = h;

      var chosen = MediaRecorder.isTypeSupported(mime) ? mime
        : (MediaRecorder.isTypeSupported('video/mp4') ? 'video/mp4' : '');
      logg(ID, '● ' + tag + ' · ' + w + '×' + h + ' · ' + (chosen || 'default'), 'info');

      var chunks = [], total = 0, frames = 0, t0 = performance.now();
      var counter = startDraw(w, h, function (f) {
        frames = f;
        setM(M, '编码帧', String(f));
      });
      frames = 0;

      var stream;
      try { stream = D.cv.captureStream(30); } catch (e) {
        stopDraw(); logg(ID, 'captureStream 失败: ' + e.message, 'err'); stat(ID, 'fail', 'captureStream 失败'); return;
      }
      st.recStream = stream;
      var opts = { videoBitsPerSecond: 6000000 };
      if (chosen) opts.mimeType = chosen;
      var rec;
      try { rec = new MediaRecorder(stream, opts); } catch (e) {
        stopDraw(); logg(ID, 'MediaRecorder 创建失败: ' + e.message, 'err'); stat(ID, 'fail', '创建失败'); return;
      }
      st.rec = rec;
      rec.ondataavailable = function (e) {
        if (e.data && e.data.size > 0) {
          chunks.push(e.data);
          total += e.data.size;
          setM(M, '字节 · 码率', fmtMB(total));
        }
      };
      rec.onerror = function (e) {
        logg(ID, '录制异常: ' + (e && e.error ? e.error.message : e), 'err');
        stat(ID, 'fail', '录制异常');
      };
      rec.onstop = function () {
        if (st.rec !== rec) return;      /* 已被新一轮测试取代，丢弃旧回调 */
        stopDraw();
        frames = counter ? counter() : frames;
        cleanupStream();
        var ms = performance.now() - t0;
        var blob = new Blob(chunks, { type: chosen || 'video/mp4' });
        var fps = ms > 0 ? frames / (ms / 1000) : 0;
        setM(M, '编码帧', String(frames), 'ok');
        setM(M, 'Key 帧', '—');
        setM(M, '字节 · 码率', fmtBytes(blob.size) + ' · ' + mbps(blob.size, ms) + 'Mbps', 'ok');
        setM(M, '耗时 · fps', Math.round(ms) + 'ms · ' + fps.toFixed(1), 'ok');
        logg(ID, '完成 ' + fmtBytes(blob.size) + ' · ' + frames + ' 帧 · ' + fps.toFixed(1) + 'fps', 'pass');
        if (blob.size > 0) {
          if (st.blobUrl) { URL.revokeObjectURL(st.blobUrl); st.blobUrl = null; }
          st.blob = blob;
          st.blobUrl = URL.createObjectURL(blob);
          st.blobName = 'dagu-' + tag.replace(/[^A-Za-z0-9]+/g, '-').toLowerCase() + '.mp4';
          D.btnDl.disabled = false;
          st.lastWC = null;
          D.vp.src = st.blobUrl;
          D.vp.loop = false;
          D.vp.load();
          var p = D.vp.play();
          if (p && p.catch) p.catch(function (e) { logg(ID, '回放播放受限: ' + e.message, 'warn'); });
          startPbTimer();
          stat(ID, 'pass', tag + ' · ' + fmtMB(blob.size));
        } else {
          logg(ID, '产物为空', 'err');
          stat(ID, 'fail', '产物为空');
        }
      };
      rec.start(1000);
      st.recTimer = setTimeout(function () {
        if (rec.state !== 'inactive') { try { rec.stop(); } catch (e) {} }
      }, durMs);
      stat(ID, 'running', tag + ' ' + durMs / 1000 + 's');
    }

    function cleanupStream() {
      if (st.recStream) {
        try { st.recStream.getTracks().forEach(function (t) { try { t.stop(); } catch (e) {} }); } catch (e) {}
        st.recStream = null;
      }
      if (st.recTimer) { clearTimeout(st.recTimer); st.recTimer = 0; }
    }

    /* ---------------------------------------------------------- WebCodecs */

    async function runWC(codec, w, h, count, tag) {
      if (typeof VideoEncoder === 'undefined') {
        logg(ID, 'WebCodecs VideoEncoder 不可用', 'err');
        stat(ID, 'fail', '无 VideoEncoder');
        return;
      }
      stopAll(true);
      resetMain();
      st.abort = false;
      D.cv.width = w; D.cv.height = h;
      D.pc.style.display = 'none';
      D.btnDl.disabled = true;
      D.pbTitle.textContent = '回放区 · VideoDecoder';

      var cfg = {
        codec: codec, width: w, height: h,
        bitrate: 6000000, framerate: 30,
        hardwareAcceleration: 'prefer-hardware'
      };
      if (codec.indexOf('avc1') === 0) cfg.avc = { format: 'avc' };
      try {
        var sup = await VideoEncoder.isConfigSupported(cfg);
        if (!sup || !sup.supported) {
          logg(ID, '不支持 ' + codec, 'err');
          stat(ID, 'fail', '不支持 ' + codec);
          return;
        }
      } catch (e) {
        logg(ID, 'isConfigSupported 异常: ' + e.message, 'err');
        stat(ID, 'fail', '配置不支持');
        return;
      }

      var chunks = [], keys = 0, bytes = 0, decCfg = null, errs = 0;
      var enc;
      try {
        enc = new VideoEncoder({
          output: function (chunk, meta) {
            chunks.push(chunk);
            bytes += chunk.byteLength;
            if (chunk.type === 'key') keys++;
            if (!decCfg && meta && meta.decoderConfig) {
              var d = meta.decoderConfig;
              decCfg = {
                codec: d.codec || codec,
                codedWidth: d.codedWidth || w,
                codedHeight: d.codedHeight || h,
                description: d.description ? new Uint8Array(d.description) : undefined,
                hardwareAcceleration: 'prefer-hardware'
              };
            }
            if (chunks.length % 15 === 0) {
              setM(M, '编码帧', chunks.length + '/' + count);
              setM(M, '字节 · 码率', fmtMB(bytes));
            }
          },
          error: function (e) { errs++; logg(ID, '编码器异常: ' + e, 'err'); }
        });
        enc.configure(cfg);
      } catch (e) {
        logg(ID, '编码器初始化失败: ' + e.message, 'err');
        stat(ID, 'fail', '初始化失败');
        return;
      }

      logg(ID, '● ' + tag + ' · ' + codec + ' · ' + count + ' 帧', 'info');
      var t0 = performance.now();
      for (var i = 0; i < count; i++) {
        if (st.abort) break;
        drawSrc(D.cvCtx, w, h, i);
        var vf;
        try { vf = new VideoFrame(D.cv, { timestamp: i * 33333, duration: 33333 }); }
        catch (e) { logg(ID, '建帧失败 #' + i + ': ' + e.message, 'err'); break; }
        try { enc.encode(vf, { keyFrame: (i % 30 === 0) }); }
        catch (e) { logg(ID, 'encode 异常 #' + i + ': ' + e.message, 'err'); vf.close(); break; }
        vf.close();
        setM(M, '编码帧', (i + 1) + '/' + count);
        if (enc.encodeQueueSize > 6) await sleep(8);
      }
      try { await enc.flush(); } catch (e) { logg(ID, 'flush 异常: ' + e.message, 'warn'); }
      var ms = performance.now() - t0;
      try { if (enc.state !== 'closed') enc.close(); } catch (e) {}

      var fps = ms > 0 ? chunks.length / (ms / 1000) : 0;
      setM(M, '编码帧', chunks.length + '/' + count, chunks.length >= count ? 'ok' : 'warn');
      setM(M, 'Key 帧', String(keys), keys > 0 ? 'ok' : '');
      setM(M, '字节 · 码率', fmtBytes(bytes) + ' · ' + mbps(bytes, ms) + 'Mbps', 'ok');
      setM(M, '耗时 · fps', Math.round(ms) + 'ms · ' + fps.toFixed(1), 'ok');

      var short = codec.indexOf('avc1') === 0 ? 'H264' : 'HEVC';
      var label = short + ' ' + chunks.length + '/' + count + ' · ' + fps.toFixed(1) + 'fps';
      if (!chunks.length || errs) {
        logg(ID, '编码失败 chunks=' + chunks.length + ' errs=' + errs, 'err');
        stat(ID, 'fail', label);
        return;
      }
      logg(ID, 'PASS ' + label, 'pass');
      st.lastWC = decCfg ? { cfg: decCfg, chunks: chunks, label: label } : null;
      if (!decCfg) { stat(ID, 'pass', label); logg(ID, '无 decoderConfig，跳过回放', 'warn'); return; }
      await playWC(decCfg, chunks, label);
    }

    /* 单遍回放：喂满 90 帧 → flush → close，绝不倒跳时间戳防 Jetsam OOM */
    async function playWC(cfgRaw, chunks, label) {
      stopPlayback();
      if (typeof VideoDecoder === 'undefined') {
        logg(ID, '无 VideoDecoder，跳过回放', 'warn');
        stat(ID, 'pass', label);
        return;
      }
      var cfg = {
        codec: cfgRaw.codec,
        codedWidth: cfgRaw.codedWidth,
        codedHeight: cfgRaw.codedHeight,
        hardwareAcceleration: 'prefer-hardware'
      };
      if (cfgRaw.description) cfg.description = cfgRaw.description;
      try {
        var sup = await VideoDecoder.isConfigSupported(cfg);
        if (!sup || !sup.supported) {
          logg(ID, '回放解码不支持 ' + cfg.codec, 'warn');
          stat(ID, 'pass', label);
          return;
        }
      } catch (e) {
        logg(ID, '回放 isConfigSupported 异常: ' + e.message, 'warn');
        stat(ID, 'pass', label);
        return;
      }

      D.vp.pause();
      D.vp.style.display = 'none';
      D.pc.style.display = 'block';
      D.pc.width = cfg.codedWidth || 1920;
      D.pc.height = cfg.codedHeight || 1080;
      D.pbTitle.textContent = '回放区 · ' + (cfg.codedWidth || '?') + '×' + (cfg.codedHeight || '?');

      var pctx = D.pcCtx;
      var decCount = 0, rafId = 0, latest = null, stopped = false;
      var render = function () {
        rafId = 0;
        if (!latest) return;
        try { pctx.drawImage(latest, 0, 0, D.pc.width, D.pc.height); } catch (e) {}
        try { latest.close(); } catch (e) {}
        latest = null;
      };
      var dec;
      try {
        dec = new VideoDecoder({
          output: function (frame) {
            decCount++;
            if (latest) { try { latest.close(); } catch (e) {} }
            latest = frame;
            if (!rafId && !stopped) rafId = requestAnimationFrame(render);
          },
          error: function (e) {
            logg(ID, '回放解码异常: ' + e, 'err');
            stat(ID, 'fail', '回放解码异常');
          }
        });
        dec.configure(cfg);
      } catch (e) {
        logg(ID, '回放解码器初始化失败: ' + e.message, 'err');
        stat(ID, 'pass', label);
        return;
      }
      st.dec = dec;
      var total = chunks.length;
      for (var i = 0; i < total; i++) {
        if (st.abort || dec.state !== 'configured') break;
        try { dec.decode(chunks[i]); }
        catch (e) { logg(ID, '投入失败 #' + i + ': ' + e.message, 'err'); break; }
        if (i % 15 === 0) setM(M, '回放解码', decCount + '/' + total);
        while (dec.decodeQueueSize > 6 && !st.abort) await sleep(6);
      }
      try { await dec.flush(); } catch (e) {}
      if (latest) render();
      if (rafId) { cancelAnimationFrame(rafId); rafId = 0; }
      stopped = true;
      try { if (dec.state !== 'closed') dec.close(); } catch (e) {}
      if (st.dec === dec) st.dec = null;
      setM(M, '回放解码', decCount + '/' + total, decCount >= total ? 'ok' : 'warn');
      if (st.abort) { logg(ID, '回放中止 ' + decCount + '/' + total, 'warn'); return; }
      logg(ID, '回放 ' + decCount + '/' + total + ' 帧', 'pass');
      stat(ID, 'pass', label);
    }

    /* ------------------------------------------------------------ 矩阵 */

    function addRow(c) {
      var tr = document.createElement('tr');
      var tCase = el('td', null, c.label);
      tCase.title = c.name;
      var tIn = el('td', null, c.nv12 ? 'NV12' : 'Canvas');
      var tCodec = el('td', null, c.fmt === 'annexb' ? 'AVC/annexB' : (c.codec.indexOf('avc1') === 0 ? 'H.264' : 'HEVC'));
      var tRes = el('td', null, '…');
      var tTs = el('td', null, '—');
      tr.appendChild(tCase); tr.appendChild(tIn); tr.appendChild(tCodec);
      tr.appendChild(tRes); tr.appendChild(tTs);
      D.tb.appendChild(tr);
      return {
        tr: tr,
        set: function (chunks, errs, ts) {
          tRes.textContent = chunks + '/' + errs;
          if (ts !== null && ts !== undefined) tTs.textContent = String(ts);
        },
        verdict: function (ok) { tRes.className = ok ? 'ok' : 'bad'; }
      };
    }

    function matrixCanvas() {
      if (!mx) {
        mx = document.createElement('canvas');
        mx.width = 1920; mx.height = 1080;
        mxCtx = mx.getContext('2d');
      }
      return mx;
    }

    function runCase(c, row) {
      return new Promise(function (resolve) {
        var cvx = matrixCanvas();
        var chunks = 0, errs = 0, firstTs = null, fatal = null;
        var cfg = {
          codec: c.codec, width: 1920, height: 1080,
          bitrate: 6000000, framerate: 30,
          hardwareAcceleration: 'prefer-hardware'
        };
        if (c.fmt) cfg.avc = { format: c.fmt };
        if (c.lm) cfg.latencyMode = c.lm;
        logg(ID, '▷ ' + c.name, 'info');
        var enc = null;
        var step = 0;

        function finish() {
          var ok = !fatal && errs === 0 && chunks >= 10;
          row.set(chunks, errs, firstTs);
          row.verdict(ok);
          if (fatal) logg(ID, c.id + ' ✕ ' + fatal, 'warn');
          else logg(ID, (ok ? '✓ ' : '✕ ') + c.id + ' ' + chunks + '/10 errs=' + errs + ' ts=' + firstTs, ok ? 'pass' : 'warn');
          if (enc) { try { if (enc.state !== 'closed') enc.close(); } catch (e) {} }
          setTimeout(function () { resolve({ ok: ok }); }, 300);
        }

        function feed() {
          if (st.abort) { fatal = '已停止'; finish(); return; }
          if (step >= 10) {
            if (enc.state === 'configured') {
              enc.flush().then(finish, function (e) { fatal = 'flush 异常'; finish(); });
            } else finish();
            return;
          }
          var vf;
          try {
            vf = c.nv12 ? makeNv12Frame(1920, 1080, step) : makeCanvasFrame(mxCtx, cvx, 1920, 1080, step);
          } catch (e) {
            fatal = c.nv12 ? 'NV12 不支持' : '建帧失败';
            finish(); return;
          }
          try {
            enc.encode(vf, { keyFrame: (step % 30 === 0) });
          } catch (e) {
            vf.close(); fatal = 'encode 抛错'; finish(); return;
          }
          vf.close();
          step++;
          row.set(chunks, errs, firstTs);
          var wait = c.delay > 0 ? c.delay : (enc.encodeQueueSize > 4 ? 10 : 0);
          if (wait > 0) setTimeout(feed, wait); else feed();
        }

        try {
          enc = new VideoEncoder({
            output: function (chunk) {
              chunks++;
              if (firstTs === null) firstTs = chunk.timestamp;
              row.set(chunks, errs, firstTs);
            },
            error: function (e) {
              errs++;
              row.set(chunks, errs, firstTs);
              logg(ID, c.id + ' 编码异常: ' + e, 'err');
            }
          });
          enc.configure(cfg);
        } catch (e) {
          fatal = '初始化失败';
          finish(); return;
        }
        feed();
      });
    }

    async function runMatrix(which) {
      if (st.matrixBusy) { logg(ID, '矩阵正在运行', 'warn'); return; }
      if (typeof VideoEncoder === 'undefined') {
        logg(ID, '无 VideoEncoder', 'err');
        stat(ID, 'fail', '无 VideoEncoder');
        return;
      }
      stopAll(true);
      setTab('matrix');
      st.matrixBusy = true;
      st.abort = false;
      D.tb.innerHTML = '';
      var cases = which === 'efgh' ? CASES_EFGH : CASES_ABCD;
      var rows = cases.map(addRow);
      stat(ID, 'running', which === 'efgh' ? 'E/F/G/H' : 'A/B/C/D');
      logg(ID, '▶ 矩阵 ' + (which === 'efgh' ? 'E/F/G/H' : 'A/B/C/D') + ' (10 帧/项)', 'info');
      var ok = 0, bad = 0;
      for (var i = 0; i < cases.length; i++) {
        if (st.abort) break;
        var r = await runCase(cases[i], rows[i]);
        if (r.ok) ok++; else bad++;
      }
      st.matrixBusy = false;
      if (st.abort) { logg(ID, '矩阵已中止', 'warn'); stat(ID, 'idle', '已停止'); return; }
      logg(ID, '矩阵结束 通过 ' + ok + ' / 失败 ' + bad, bad ? 'warn' : 'pass');
      stat(ID, bad ? 'fail' : 'pass', '矩阵 ' + ok + '/' + cases.length + ' 通过');
    }

    /* ------------------------------------------------------- 重播 / 停止 */

    function replay() {
      if (st.lastWC) { playWC(st.lastWC.cfg, st.lastWC.chunks, st.lastWC.label); return; }
      if (st.blobUrl) {
        stopPlayback();
        D.pc.style.display = 'none';
        D.vp.style.display = 'block';
        D.vp.currentTime = 0;
        var p = D.vp.play();
        if (p && p.catch) p.catch(function (e) { logg(ID, '重播受限: ' + e.message, 'warn'); });
        startPbTimer();
        return;
      }
      logg(ID, '无可重播内容', 'warn');
    }

    function download() {
      if (!st.blob || !st.blobUrl) { logg(ID, '暂无 MP4 产物', 'warn'); return; }
      var a = document.createElement('a');
      a.href = st.blobUrl;
      a.download = st.blobName || 'dagu-rec.mp4';
      document.body.appendChild(a);
      a.click();
      a.remove();
      logg(ID, '导出 ' + st.blobName, 'pass');
    }

    function stopPlayback() {
      if (st.dec) {
        try { if (st.dec.state !== 'closed') st.dec.close(); } catch (e) {}
        st.dec = null;
      }
      if (st.decRaf) { cancelAnimationFrame(st.decRaf); st.decRaf = 0; }
      if (st.decLatest) { try { st.decLatest.close(); } catch (e) {} st.decLatest = null; }
      stopPbTimer();
      try { D.vp.pause(); } catch (e) {}
    }

    function stopAll(quiet) {
      st.abort = true;
      stopDraw();
      if (st.rec && st.rec.state !== 'inactive') { try { st.rec.stop(); } catch (e) {} }
      st.rec = null;
      cleanupStream();
      stopPlayback();
      if (!quiet) {
        stat(ID, 'idle', '已停止');
        logg(ID, '■ 停止', 'info');
      }
    }

    return {
      id: ID,
      name: '视频硬编',
      icon: '🎥',
      driver: 'VtParavirt ver=3',
      order: 3,
      mount: function (container) { try { build(container); } catch (e) { logg(ID, '挂载失败: ' + e.message, 'err'); } },
      onShow: function () { if (D.root) setTab(st.tab); },
      onHide: function () { stopAll(true); }
    };
  }

  /* =========================================================== 注册入口 == */

  var registered = false;

  function register() {
    var L = window.DaguLab;
    if (registered || !L || typeof L.registerModule !== 'function') return false;
    L.registerModule(createDecode());
    L.registerModule(createEncode());
    registered = true;
    return true;
  }

  if (!register()) {
    document.addEventListener('DOMContentLoaded', register);
    window.addEventListener('load', register);
    var tries = 0;
    var timer = setInterval(function () {
      tries++;
      if (register() || tries > 60) clearInterval(timer);
    }, 100);
  }
})();
