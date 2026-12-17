/* ============================================================================
 * dagu Hardware Lab · mod-video.js
 *   模块 1  decode  视频硬解   order 2   driver 由 HardwareProfile 动态填充
 *   模块 2  encode  视频硬编   order 3   driver 由 HardwareProfile 动态填充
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
.mv-sub2{font-size:9px;color:var(--mut);font-variant-numeric:tabular-nums;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;margin-top:-1px}
.mv-sub2.bad{color:var(--bad)}
.mv-video,.mv-pane canvas,.mv-pane video{width:100%;display:block;background:#000;border:1px solid var(--bd);border-radius:8px}
.mv-video{max-height:44vh;object-fit:contain}
.mv-cv-wrap{display:grid;grid-template-columns:1fr 1fr;gap:6px;margin:8px 0 0}
.mv-pane{min-width:0}
.mv-pane canvas,.mv-pane video{max-height:34vh;object-fit:contain}
.mv-grp{border:1px solid var(--bd);border-radius:9px;margin:0 0 6px;overflow:hidden;background:#12161d}
.mv-ghead{display:flex;align-items:center;gap:6px;width:100%;min-height:42px;padding:0 8px;border:0;background:#1a202c;
  color:var(--fg);font-family:inherit;font-size:12.5px;font-weight:700;cursor:pointer;text-align:left;
  -webkit-tap-highlight-color:transparent}
.mv-ghead:hover{background:#222a39}
.mv-ga{flex:0 0 12px;color:var(--mut);font-size:10px}
.mv-gn{flex:0 0 auto}
.mv-gc{color:var(--mut);font-weight:600;font-size:11px}
.mv-gp{margin-left:auto;color:var(--ok);font-size:11px;font-weight:700;font-variant-numeric:tabular-nums}
.mv-badge{margin-left:6px;font-size:9px;font-weight:700;color:var(--mut);border:1px solid #39435a;border-radius:4px;padding:0 4px;line-height:14px;white-space:nowrap}
.mv-gbody{overflow:hidden;transition:max-height .26s ease,opacity .2s ease}
.mv-row{display:flex;align-items:center;gap:6px;padding:5px 8px;border-top:1px solid #1c222e}
.mv-rlab{flex:0 0 44px;font-size:10.5px;font-weight:700;color:var(--mut);letter-spacing:.2px}
.mv-pills{display:flex;flex-wrap:wrap;gap:4px;min-width:0}
.mv-pill{min-height:42px;padding:3px 8px;border:1px solid #2c3648;border-radius:8px;background:#1b2130;color:var(--fg);
  font-family:inherit;cursor:pointer;display:inline-flex;align-items:center;gap:5px;
  transition:background .12s,border-color .12s;-webkit-tap-highlight-color:transparent}
.mv-pill:hover{background:#232c3e}
.mv-pill.on{border-color:var(--acc);background:#182c4e}
.mv-pm{font-size:12px;font-weight:700;display:inline-flex;align-items:center;gap:3px;font-variant-numeric:tabular-nums}
.mv-ft{font-size:9px;font-weight:700;color:#0d1117;background:var(--warn);border-radius:3px;padding:0 3px;font-style:normal;line-height:13px}
.mv-ft.dci{background:#9ad0ff}
.mv-ft.orig{background:#8ff0c8}
.mv-ps{font-size:10px;color:var(--mut);font-variant-numeric:tabular-nums}
.mv-pill.no{opacity:.6}
.mv-nb{font-size:9px;font-weight:700;color:#5d6675;border:1px solid #333c4b;border-radius:3px;padding:0 3px;font-style:normal;line-height:12px}
.mv-dot{width:6px;height:6px;border-radius:50%;background:#39435a;flex:0 0 auto}
.mv-dot.run{background:var(--acc)}
.mv-dot.ok{background:var(--ok)}
.mv-dot.err{background:var(--bad)}
.mv-params{display:flex;flex-wrap:wrap;gap:5px 8px;align-items:center}
.mv-pgrp{display:flex;align-items:center;gap:4px}
.mv-plab{font-size:9.5px;color:var(--mut);font-weight:700;letter-spacing:.3px}
.mv-chips{display:flex;gap:3px}
.mv-chip{min-height:38px;padding:0 8px;border:1px solid #2c3648;border-radius:7px;background:#1b2130;color:var(--mut);
  font-family:inherit;font-size:11px;font-weight:700;cursor:pointer;-webkit-tap-highlight-color:transparent}
.mv-chip.on{background:#182c4e;border-color:var(--acc);color:#cfe0ff}
.mv-mx{margin-left:auto;min-height:38px;padding:0 10px;align-items:center;flex-direction:row;justify-content:center}
.mv-adv{display:flex;flex-wrap:wrap;gap:5px 8px;align-items:center;margin-top:6px;padding-top:6px;border-top:1px solid #1c222e}
.mv-adv[hidden]{display:none}
.mv-tabs{display:flex;gap:5px}
.mv-tbl{width:100%;border-collapse:collapse;font-size:11px;font-variant-numeric:tabular-nums;margin:6px 0 0}
.mv-tbl th{text-align:left;font-size:9.5px;color:var(--mut);font-weight:700;letter-spacing:.3px;
  padding:4px 5px;border-bottom:1px solid var(--bd);white-space:nowrap}
.mv-tbl td{padding:4px 5px;border-bottom:1px solid #1c222e;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;max-width:132px}
.mv-tbl tr:last-child td{border-bottom:0}
.mv-tbl td.ok{color:var(--ok)}.mv-tbl td.bad{color:var(--bad)}
@media (max-width:560px){.mv-cv-wrap{grid-template-columns:1fr}.mv-rlab{flex-basis:38px}
  .mv-params{gap:5px 6px}.mv-chips{flex-wrap:wrap}.mv-ctrl>.mv-btn{flex:1 1 40%}
  .mv-metrics{grid-template-columns:repeat(auto-fill,minmax(84px,1fr))}}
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
  function fmtM(bytes) { return Math.round(bytes / 1048576) + 'M'; }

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

  function metricStrip(host, keys) {
    var wrap = el('div', 'mv-metrics');
    var cells = {}, subs = {};
    keys.forEach(function (k) {
      var c = el('div', 'mv-m');
      c.appendChild(el('div', 'mv-k', k));
      var vv = el('div', 'mv-v', '—');
      var ss = el('div', 'mv-sub2', '');
      ss.style.display = 'none';
      c.appendChild(vv); c.appendChild(ss);
      wrap.appendChild(c);
      cells[k] = vv;
      subs[k] = ss;
    });
    cells.__subs = subs;
    host.appendChild(wrap);
    return cells;
  }

  function setM(cells, key, val, cls) {
    var c = cells[key];
    if (!c) return;
    c.textContent = val == null ? '—' : String(val);
    c.className = 'mv-v' + (cls ? ' ' + cls : '');
  }

  /* 指标格副标（VPU OPP / 峰值等） */
  function setSub(cells, key, txt, cls) {
    var s = cells && cells.__subs && cells.__subs[key];
    if (!s) return;
    s.textContent = txt || '';
    s.className = 'mv-sub2' + (cls ? ' ' + cls : '');
    s.style.display = txt ? '' : 'none';
  }

  /* ------------------------------------------------------------ VPU 频点 */

  function vpuOf(t) {
    if (!t || !t.connected || !t.vpu || t.vpu.mhz == null) return null;
    var mhz = Number(t.vpu.mhz);
    if (!isFinite(mhz)) return null;
    var opp = t.vpu.opp, name = t.vpu.opp_name || '';
    var sub = '';
    if (opp != null && opp !== '') sub = 'OPP' + opp + (name ? ' ' + name : '');
    else if (name) sub = name;
    return { mhz: mhz, opp: opp, name: name, sub: sub };
  }

  /* 硬件遥测监听：优先订阅 DaguLab.onTelemetry（挂上即撤掉 500ms 兜底轮询），
     仅当 onTelemetry 尚不可用 / 加载顺序未就绪时用 getTelemetry() 定时兜底，挂上后立即 clearInterval。 */
  function createVpu(onData) {
    var timer = 0, off = null, subscribed = false;
    function clearTimer() { if (timer) { clearInterval(timer); timer = 0; } }
    function subscribe() {
      if (subscribed) return true;
      var L = window.DaguLab;
      if (!L || typeof L.onTelemetry !== 'function') return false;
      subscribed = true;
      try {
        var r = L.onTelemetry(function (t) { onData(t); });
        if (typeof r === 'function') off = r;
        else if (r && typeof r.unsubscribe === 'function') off = function () { r.unsubscribe(); };
        clearTimer();                 /* 推模式已建立，撤掉兜底轮询 */
        return true;
      } catch (e) {
        subscribed = false;           /* 订阅失败退回轮询 */
        return false;
      }
    }
    function pull() {
      if (subscribe()) return;        /* 刚挂上推模式，本拍无需再拉 */
      var L = window.DaguLab;
      onData(L && typeof L.getTelemetry === 'function' ? L.getTelemetry() : null);
    }
    function start() {
      if (subscribed || timer) return;
      if (subscribe()) return;        /* 纯推模式：零定时器 */
      pull();                         /* 首拉一次（可能为 null） */
      timer = setInterval(pull, 500);
    }
    function stop() {
      clearTimer();
      if (off) { try { off(); } catch (e) {} off = null; }
      subscribed = false;
    }
    return { start: start, stop: stop, pull: pull };
  }

  /* MediaRecorder 封装优选：MP4 优先，Android Chrome 无 MP4 录制时自动落到 WebM */
  var MR_PREF = [
    'video/mp4;codecs=avc1.640028',
    'video/mp4;codecs=avc1.42E01E',
    'video/mp4',
    'video/webm;codecs=h264',
    'video/webm;codecs=vp9',
    'video/webm;codecs=vp8',
    'video/webm'
  ];

  function mrPreferList(res) {
    if (res === '720p') {
      return ['video/mp4;codecs=avc1.42E01E', 'video/mp4;codecs=avc1.640028', 'video/mp4',
        'video/webm;codecs=h264', 'video/webm;codecs=vp9', 'video/webm;codecs=vp8', 'video/webm'];
    }
    return MR_PREF.slice();
  }

  /* 统一能力底座：DaguLab.getCapabilities().mr（缺失则回读 DaguLab.state.caps.mr），返回 MIME 列表 */
  function pickMrMime(res, can, capList) {
    var list = mrPreferList(res);
    for (var i = 0; i < list.length; i++) {
      var t = list[i], ok = false;
      try { ok = !!(can && can(t)); } catch (e) { ok = false; }
      if (!ok && capList && capList.indexOf(t) >= 0) ok = true;
      if (ok) return t;
    }
    if (capList) {
      for (var j = 0; j < capList.length; j++) if (/^video\//.test(capList[j])) return capList[j];
    }
    return '';
  }

  function mrExt(mime) {
    return /webm/i.test(String(mime || '')) ? 'webm' : 'mp4';
  }

  /* 片源容器/编码 → canPlayType MIME 字符串 */
  function srcMime(name, p) {
    var m = /\.([a-z0-9]+)$/i.exec(String(name || ''));
    var ext = m ? m[1].toLowerCase() : '';
    var cont = ext === 'webm' ? 'video/webm' : (ext === 'mkv' ? 'video/x-matroska' : 'video/mp4');
    var codec = '';
    var g = p && p.group;
    if (g === 'h264') codec = 'avc1.42E01E';
    else if (g === 'hevc') codec = 'hvc1.1.6.L120.90';
    else if (g === 'hevc10') codec = 'hvc1.2.4.L120.B0';
    else if (g === 'vp9') codec = 'vp09.00.10.08';
    else if (g === 'av1') codec = 'av01.0.04M.08';
    if (!codec) return cont;
    return cont + '; codecs="' + codec + '"';
  }

  /* 轻量可播检测：只是提示，不锁点击；明确返回 "" 才打「不支持」 */
  function playHint(name, p, canPlay) {
    if (typeof canPlay !== 'function') return { ok: true, mime: '' };
    var mime = srcMime(name, p);
    try {
      if (canPlay(mime) !== '') return { ok: true, mime: mime };
    } catch (e) {
      return { ok: true, mime: mime };
    }
    return { ok: false, mime: mime };
  }

  /* 浏览器 <video> 轻量探测；不可用时返回 null，调用方保持全部可点 */
  function canPlayFn() {
    if (typeof document === 'undefined' || !document.createElement) return null;
    try {
      var v = document.createElement('video');
      if (!v || typeof v.canPlayType !== 'function') return null;
      return function (mime) { try { return v.canPlayType(mime); } catch (e) { return ''; } };
    } catch (e) { return null; }
  }

  /* 编码器 meta.decoderConfig → VideoDecoder 配置（纯函数，供自检）。
     description 为空（VP9 / AV1 / Annex-B H.264）不算缺失：直接配置，不解码器层面拒绝。 */
  function buildDecCfg(raw, fallbackCodec, dim, hw) {
    var d = raw || {};
    var desc = d.description || null;
    var cfg = {
      codec: d.codec || fallbackCodec || '',
      codedWidth: d.codedWidth || (dim ? dim[0] : 0) || 1920,
      codedHeight: d.codedHeight || (dim ? dim[1] : 0) || 1080,
      hardwareAcceleration: hw || 'prefer-hardware'
    };
    if (desc && desc.byteLength) cfg.description = desc;
    return { cfg: cfg, hasDesc: !!(desc && desc.byteLength) };
  }

  function decSupported(cfg) {
    if (typeof VideoDecoder === 'undefined' || typeof VideoDecoder.isConfigSupported !== 'function') {
      return Promise.resolve(false);
    }
    try {
      return VideoDecoder.isConfigSupported(cfg).then(function (r) { return !!(r && r.supported); })
        .catch(function () { return false; });
    } catch (e) { return Promise.resolve(false); }
  }

  /* 重播前拷贝 chunk 字节再重建 EncodedVideoChunk：确保可重复喂给新的 VideoDecoder（Android Chrome） */
  function cloneChunks(list) {
    var out = [];
    if (!list || !list.length) return out;
    if (typeof EncodedVideoChunk === 'undefined') return list.slice();
    for (var i = 0; i < list.length; i++) {
      var c = list[i];
      try {
        var data = new Uint8Array(c.byteLength);
        c.copyTo(data);
        out.push(new EncodedVideoChunk({
          type: c.type, timestamp: c.timestamp, duration: c.duration, data: data
        }));
      } catch (e) { out.push(c); }
    }
    return out;
  }

  function mrTypesFromCaps() {
    var L = window.DaguLab, cap = null;
    if (!L) return null;
    try {
      if (typeof L.getCapabilities === 'function') cap = L.getCapabilities();
      if (!cap && L.state && L.state.caps) cap = L.state.caps;
    } catch (e) { return null; }
    var mr = cap && cap.mr;
    if (!mr) return null;
    var arr = Array.isArray(mr) ? mr : (mr.types || mr.list || null);
    if (!Array.isArray(arr)) return null;
    var out = [];
    arr.forEach(function (x) {
      if (typeof x === 'string') out.push(x);
      else if (x && x.type && x.ok !== false) out.push(x.type);
    });
    return out.length ? out : null;
  }

  /* ------------------------- 片源解析 / 分组 / 排序（纯函数，供离线自检） */

  var CODEC_GROUPS = [
    { key: 'h264', name: 'H.264' },
    { key: 'hevc', name: 'HEVC' },
    { key: 'hevc10', name: 'HEVC 10-bit' },
    { key: 'vp9', name: 'VP9' },
    { key: 'av1', name: 'AV1' },
    { key: 'other', name: '其他' }
  ];

  var RES_ORDER = ['480p', '720p', '1080p', '2K', '4K', '8K'];

  function resOf(t) {
    if (t === '8k') return '8K';
    if (t === '4kdci' || t === '4k') return '4K';
    if (t === '2k' || t === '1440p') return '2K';
    if (t === '2160p') return '4K';
    if (t === '4320p') return '8K';
    var m = /^(\d{3,4})p$/.exec(t);
    if (m) return m[1] + 'p';
    return '';
  }

  /* 文件名 → { group, res, fps, feat, label } */
  function parseSrc(name) {
    var base = String(name || '').replace(/\.[a-z0-9]+$/i, '');
    var toks = base.toLowerCase().split(/[_\-.]+/).filter(Boolean);
    var res = '', fps = 0, codec = '', is10 = false, feat = '';
    for (var i = 0; i < toks.length; i++) {
      var t = toks[i];
      if (!res) {
        var r = resOf(t);
        if (r) {
          res = r;
          if (t === '4kdci') feat = 'DCI';
          continue;
        }
      }
      if (!fps && /^\d{2,3}$/.test(t)) {
        var n = parseInt(t, 10);
        if (n >= 15 && n <= 480) { fps = n; continue; }
      }
      if (t === 'hevc10') { codec = 'hevc'; is10 = true; continue; }
      if (t === '10bit' || t === 'main10') { is10 = true; continue; }
      if (t === 'h264' || t === 'avc' || t === 'avc1') { if (!codec) codec = 'h264'; continue; }
      if (t === 'hevc' || t === 'h265') { if (!codec) codec = 'hevc'; continue; }
      if (t === 'vp9' || t === 'vp09') { if (!codec) codec = 'vp9'; continue; }
      if (t === 'av1' || t === 'av01') { if (!codec) codec = 'av1'; continue; }
      if (t === 'bframe' || t === 'bf' || t === 'bframes') { if (!feat) feat = 'B帧'; continue; }
      if (t === 'orig' || t === 'original') { feat = '原片'; continue; }
    }
    if (is10 && !codec) codec = 'hevc';
    var group = codec === 'hevc' ? (is10 ? 'hevc10' : 'hevc') : (codec || 'other');
    return {
      group: group, res: res || '其他', fps: fps, feat: feat,
      label: (res || '—') + (fps ? ' ' + fps + 'fps' : '') + (feat ? ' ' + feat : '')
    };
  }

  /* 组内排序：分辨率升序 → 帧率升序 → 普通片在特性片前 → 文件名 */
  function byRes(a, b) {
    var ra = RES_ORDER.indexOf(a), rb = RES_ORDER.indexOf(b);
    if (ra < 0) ra = 90; if (rb < 0) rb = 90;
    return ra - rb;
  }

  function byItem(a, b) {
    if (a.fps !== b.fps) return a.fps - b.fps;
    var fa = a.feat ? 1 : 0, fb = b.feat ? 1 : 0;
    if (fa !== fb) return fa - fb;
    return a.src.name < b.src.name ? -1 : (a.src.name > b.src.name ? 1 : 0);
  }

  /* 列表 → [ {key,name,count,rows:[{res,items:[...]}]} ]，空组剔除 */
  function buildGroups(list) {
    var bag = {};
    (list || []).forEach(function (src) {
      if (!src || !src.url) return;
      var p = parseSrc(src.name);
      p.src = src;
      (bag[p.group] = bag[p.group] || []).push(p);
    });
    var out = [];
    CODEC_GROUPS.forEach(function (cg) {
      var items = bag[cg.key];
      if (!items || !items.length) return;
      var rows = {};
      items.forEach(function (it) { (rows[it.res] = rows[it.res] || []).push(it); });
      var rowList = Object.keys(rows).sort(byRes).map(function (r) {
        return { res: r, items: rows[r].slice().sort(byItem) };
      });
      out.push({ key: cg.key, name: cg.name, count: items.length, rows: rowList });
    });
    return out;
  }

  /* 片源 → 展示计划（纯函数）：组头 A/B/C…，组内 1..n 连编，tag 形如 A2
     canPlay 可选（形如 video.canPlayType），仅用于给胶囊打「不支持」淡灰提示，不锁定点击 */
  function decPlan(list, canPlay) {
    return buildGroups(list).map(function (g, gi) {
      var letter = String.fromCharCode(65 + gi), no = 0;
      var rows = g.rows.map(function (row) {
        var items = row.items.map(function (it) {
          no += 1;
          var label = no + '. ' + (it.fps ? it.fps + 'fps' : '—');
          var hint = playHint(it.src.name, it, canPlay);
          return {
            res: row.res, src: it.src, fps: it.fps, feat: it.feat,
            n: no, tag: letter + no, label: label,
            full: label + (it.feat ? '·' + it.feat : ''),
            title: letter + no + ' · ' + it.src.name + (hint.ok ? '' : ' · 当前浏览器报告不支持该封装/编码'),
            hint: hint, unsupported: !hint.ok
          };
        });
        return { res: row.res, items: items };
      });
      return { key: g.key, letter: letter, name: letter + '. ' + g.name, count: g.count, rows: rows };
    });
  }

  /* =========================================================== 解码模块 == */

  function createDecode() {
    var ID = 'decode';
    var S = {
      list: [], ordered: [], cur: -1, curUrl: '', timer: 0, t0: 0, first: null,
      fps: 0, passed: false, loading: false, rvfc: 0, rvfcGen: 0, rvfcMode: false,
      rvfcPresented: 0, lastPresented: 0, fpsWin: [], lastFrameAt: 0,
      st: {}, dots: {}, groups: [], vpuLast: 0, vpuPeak: 0, kdec: null, decBase: null,
      blobTried: false, blobUrl: '', fetchCtrl: null
    };
    var D = {}, M = {};
    var KEYS = ['片名', '分辨率', '时长', '总帧', '掉帧', '掉帧率', '实时 fps', '首帧', 'VPU 频点'];

    function build(container) {
      injectStyle();
      if (D.root) { container.appendChild(D.root); return; }
      var root = el('div', 'mv');
      root.innerHTML =
        '<div class="mv-card">' +
          '<div class="mv-head"><span class="mv-h">片源</span><span class="mv-hint" data-r="hint">加载中…</span></div>' +
          '<div data-r="grps"></div>' +
        '</div>' +
        '<div class="mv-card">' +
          '<div data-r="metrics"></div>' +
          '<video class="mv-video" data-r="video" controls playsinline preload="metadata"></video>' +
          '<div class="mv-ctrl">' +
            '<button class="mv-btn" data-a="play">播放</button>' +
            '<button class="mv-btn" data-a="mute">静音</button>' +
            '<button class="mv-btn" data-a="next">下一个片子</button>' +
            '<button class="mv-btn" data-a="download" disabled>下载</button>' +
            '<button class="mv-btn" data-a="stop">停止</button>' +
          '</div>' +
        '</div>';

      D.root = root;
      D.grps = root.querySelector('[data-r="grps"]');
      D.hint = root.querySelector('[data-r="hint"]');
      D.video = root.querySelector('[data-r="video"]');
      D.btnPlay = root.querySelector('[data-a="play"]');
      D.btnDl = root.querySelector('[data-a="download"]');
      var btnMute = root.querySelector('[data-a="mute"]');
      M = metricStrip(root.querySelector('[data-r="metrics"]'), KEYS);
      D.vpu = createVpu(updateVpu);
      D.vpu.start();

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
      root.querySelector('[data-a="next"]').addEventListener('click', function () {
        if (!S.ordered.length) return;
        select((S.cur + 1) % S.ordered.length);
      });
      D.btnDl.addEventListener('click', downloadCurrent);
      root.querySelector('[data-a="stop"]').addEventListener('click', function () { stopAll(false); });

      var v = D.video;
      v.addEventListener('play', function () { D.btnPlay.textContent = '暂停'; seedFps(); startTimer(); });
      v.addEventListener('pause', function () { D.btnPlay.textContent = '播放'; resetFps(); });
      /* 暂停/拖动/结束都会在帧计数上留空档，必须清窗口，否则跨空档会算出离谱峰值 */
      v.addEventListener('seeking', resetFps);
      v.addEventListener('seeked', resetFps);
      v.addEventListener('loadedmetadata', function () {
        setM(M, '分辨率', v.videoWidth + '×' + v.videoHeight);
        setM(M, '时长', '0:00 / ' + fmtTime(v.duration));
      });
      v.addEventListener('playing', function () {
        if (S.first === null && S.t0) noteFirst(performance.now() - S.t0);
      });
      v.addEventListener('ended', function () {
        resetFps();
        stopTimer();
        logg(ID, '播放结束' + (S.vpuPeak ? ' · VPU 峰' + S.vpuPeak + 'MHz' : ''), 'info');
      });
      v.addEventListener('error', function () {
        var err = v.error, code = err ? err.code : '?';
        /* 自签 HTTPS：媒体进程不继承浏览器临时放行 → 同页 fetch 拉 Blob 兜底 */
        if (blobFallback(code)) return;
        logg(ID, '解码失败 code=' + code + (err && err.message ? ' ' + err.message : ''), 'err');
        stopTimer();
        if (S.curUrl) setState(S.curUrl, 'err');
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
          renderGroups();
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

    function renderGroups() {
      D.grps.innerHTML = '';
      S.dots = {};
      S.ordered = [];
      S.groups = decPlan(S.list, canPlayFn());
      S.groups.forEach(function (g) {
        var card = el('div', 'mv-grp');
        var head = el('button', 'mv-ghead');
        head.setAttribute('aria-expanded', 'true');
        var arrow = el('span', 'mv-ga', '▾');
        head.appendChild(arrow);
        head.appendChild(el('span', 'mv-gn', g.name));
        head.appendChild(el('span', 'mv-gc', '· ' + g.count + '片'));
        var pass = el('span', 'mv-gp', '');
        head.appendChild(pass);
        var body = el('div', 'mv-gbody');
        g.urls = [];
        g.rows.forEach(function (row) {
          var r = el('div', 'mv-row');
          r.appendChild(el('span', 'mv-rlab', row.res));
          var pills = el('div', 'mv-pills');
          row.items.forEach(function (it) {
            var idx = S.ordered.length;
            S.ordered.push({ src: it.src, tag: it.tag });
            g.urls.push(it.src.url);
            var b = el('button', 'mv-pill');
            b.title = it.title;
            var pm = el('span', 'mv-pm');
            pm.appendChild(document.createTextNode(it.label));
            if (it.feat) {
              var ft = el('em', 'mv-ft' + (it.feat === 'DCI' ? ' dci' : it.feat === '原片' ? ' orig' : ''), '·' + it.feat);
              pm.appendChild(ft);
            }
            var ps = el('span', 'mv-ps', it.src.size ? fmtM(it.src.size) : '—');
            var dot = el('i', 'mv-dot');
            if (it.unsupported) {
              b.classList.add('no');
              pm.appendChild(el('em', 'mv-nb', '不支持'));
            }
            b.appendChild(pm); b.appendChild(ps); b.appendChild(dot);
            b.addEventListener('click', function () { select(idx); });
            S.dots[it.src.url] = dot;
            pills.appendChild(b);
          });
          r.appendChild(pills);
          body.appendChild(r);
        });
        body.style.maxHeight = 'none';
        card.appendChild(head);
        card.appendChild(body);
        head.addEventListener('click', function () { collapse(card, head, body, arrow); });
        g.card = card; g.body = body; g.head = head; g.passEl = pass;
        D.grps.appendChild(card);
      });
      refreshPass();
    }

    function collapse(card, head, body, arrow) {
      var open = head.getAttribute('aria-expanded') !== 'false';
      if (open) {
        body.style.maxHeight = body.scrollHeight + 'px';
        void body.offsetHeight;
        body.style.maxHeight = '0px';
        body.style.opacity = '0';
        head.setAttribute('aria-expanded', 'false');
        arrow.textContent = '▸';
      } else {
        body.style.maxHeight = body.scrollHeight + 'px';
        body.style.opacity = '1';
        head.setAttribute('aria-expanded', 'true');
        arrow.textContent = '▾';
        clearTimeout(card._t);
        card._t = setTimeout(function () { body.style.maxHeight = 'none'; }, 280);
      }
    }

    function setState(url, st) {
      S.st[url] = st;
      var d = S.dots[url];
      if (d) d.className = 'mv-dot ' + st;
      refreshPass();
    }

    function refreshPass() {
      S.groups.forEach(function (g) {
        var ok = 0;
        for (var i = 0; i < g.urls.length; i++) if (S.st[g.urls[i]] === 'ok') ok++;
        g.passEl.textContent = ok ? '✓' + ok : '';
      });
    }

    function markActive(url) {
      Object.keys(S.dots).forEach(function (k) {
        S.dots[k].parentNode && S.dots[k].parentNode.classList.toggle('on', k === url);
      });
    }

    function updateVpu(t) {
      var v = vpuOf(t);
      var vp = (t && t.connected) ? (t.vpu || null) : null;
      if (vp && vp.dec_frames != null && isFinite(Number(vp.dec_frames))) {
        S.kdec = Number(vp.dec_frames);
        if (S.decBase == null && S.curUrl) S.decBase = S.kdec;
      } else {
        S.kdec = null;                                    /* DETAIL 掩码关闭：干净隐藏增量 */
        S.decBase = null;
      }
      if (!v) {
        setM(M, 'VPU 频点', '--');
        setSub(M, 'VPU 频点', '');
        return;
      }
      S.vpuLast = v.mhz;
      if (S.curUrl && v.mhz > S.vpuPeak) S.vpuPeak = v.mhz;
      setM(M, 'VPU 频点', v.mhz + ' MHz', 'ok');
      var parts = [];
      if (v.sub) parts.push(v.sub);
      if (S.curUrl && S.decBase != null && S.kdec != null && S.kdec >= S.decBase) {
        parts.push('核+' + (S.kdec - S.decBase) + '帧');
      }
      if (S.vpuPeak && S.vpuPeak > v.mhz) parts.push('峰' + S.vpuPeak);
      setSub(M, 'VPU 频点', parts.join(' · '));
    }

    function vpuNote() {
      return S.vpuLast ? ' · vpu=' + S.vpuLast + 'MHz' : '';
    }

    /* ---------------- 实时 fps：1s 滑动窗口（rVFC 与 quality 双路径同源） ----------------
       窗口点 { t: ms, f: 累计上屏帧数 }。保留紧邻 t-1000 边界外的 1 个锚点，
       让计算跨度稳定接近 1s；WebKit 批量上报时不会把 dt 压短而虚高。 */
    function resetFps() {
      S.fpsWin = [];
      S.lastFrameAt = 0;
      S.fps = 0;
    }

    function pushFpsSample(t, frames) {
      t = Number(t);
      frames = Number(frames);
      if (!isFinite(t) || !isFinite(frames) || frames < 0) return;
      var win = S.fpsWin;
      var last = win.length ? win[win.length - 1] : null;
      if (last && frames < last.f) { win.length = 0; last = null; }   /* 切流/循环重置：先清空 */
      if (last && frames === last.f) return;   /* 0 增量绝不覆写锚点时间戳 */
      win.push({ t: t, f: frames });
      S.lastFrameAt = t;
      while (win.length > 2 && t - win[1].t >= 1000) win.shift();
    }

    function computeFps(now) {
      var v = D.video;
      if (!v || v.paused || v.ended) return null;
      var win = S.fpsWin;
      if (win.length < 2) return null;
      if (now - S.lastFrameAt > 1200) return 0;    /* 1.2s 无新上屏帧：判定停帧/卡死 */
      var first = win[0], last = win[win.length - 1];
      var dt = (last.t - first.t) / 1000;
      return dt >= 0.25 ? (last.f - first.f) / dt : null;
    }

    /* 播放起点落 0 锚点：WebKit 批量上报时（先 0 帧、后一次性补报）才有完整 1s 跨度 */
    function seedFps() {
      var v = D.video;
      if (!v || v.paused || v.ended || S.fpsWin.length) return;
      pushFpsSample(performance.now(), S.lastPresented || 0);
    }

    /* 主路径：requestVideoFrameCallback 持续链式挂载，每真实上屏一帧给精确帧号 */
    function cancelRvfc(v) {
      S.rvfcGen++;
      if (S.rvfc && v && typeof v.cancelVideoFrameCallback === 'function') {
        try { v.cancelVideoFrameCallback(S.rvfc); } catch (e) { /* 忽略 */ }
      }
      S.rvfc = 0;
    }

    function armRvfc(v) {
      if (!v || typeof v.requestVideoFrameCallback !== 'function') return;
      cancelRvfc(v);
      var gen = ++S.rvfcGen;
      function onFrame(now, meta) {
        if (gen !== S.rvfcGen) return;
        if (S.first === null && S.t0) noteFirst(performance.now() - S.t0);
        if (!v.paused && !v.ended) {
          var pf = (meta && typeof meta.presentedFrames === 'number')
            ? meta.presentedFrames : (S.rvfcPresented + 1);
          S.rvfcMode = true;
          S.rvfcPresented = Math.max(S.rvfcPresented, pf);
          S.lastPresented = pf;
          pushFpsSample(now, pf);
        }
        if (gen === S.rvfcGen && !v.ended) S.rvfc = v.requestVideoFrameCallback(onFrame);
      }
      S.rvfc = v.requestVideoFrameCallback(onFrame);
    }

    function noteFirst(ms) {
      if (S.first !== null) return;
      S.first = ms;
      setM(M, '首帧', Math.round(ms) + 'ms', 'ok');
      logg(ID, '首帧 ' + Math.round(ms) + 'ms' + vpuNote(), 'info');
    }

    /* ---------------- 自签 HTTPS 媒体兜底 ----------------
       <video> 走独立媒体进程，常不继承浏览器对自签证书的临时放行（code=4/2）；
       同页 fetch 继承放行会话，因此改为 fetch → Blob URL 播放。 */
    function abortFetch() {
      if (S.fetchCtrl) {
        try { S.fetchCtrl.abort(); } catch (e) { /* 忽略 */ }
        S.fetchCtrl = null;
      }
    }

    function revokeBlob() {
      if (S.blobUrl) {
        try { URL.revokeObjectURL(S.blobUrl); } catch (e) { /* 忽略 */ }
        S.blobUrl = '';
      }
    }

    function releaseMedia() { abortFetch(); revokeBlob(); }

    function blobFallback(code) {
      if (location.protocol !== 'https:') return false;
      if (code !== 4 && code !== 2) return false;
      if (S.blobTried || !S.curUrl) return false;
      S.blobTried = true;
      abortFetch();
      revokeBlob();
      var url = S.curUrl;
      logg(ID, '自签 HTTPS 媒体直连受限（code=' + code + '），改用 fetch 缓存流加载…', 'warn');
      if (D.hint) D.hint.textContent = '缓存加载中…';
      setState(url, 'run');
      stat(ID, 'running', '缓存加载中…');
      var ctrl = (typeof AbortController !== 'undefined') ? new AbortController() : null;
      S.fetchCtrl = ctrl;
      fetch(url, { cache: 'no-store', signal: ctrl ? ctrl.signal : undefined })
        .then(function (r) {
          if (!r.ok) throw new Error('HTTP ' + r.status);
          return r.blob();
        })
        .then(function (blob) {
          if (S.curUrl !== url || S.fetchCtrl !== ctrl) return;   /* 已切片 / 已停止 */
          S.fetchCtrl = null;
          revokeBlob();
          S.blobUrl = URL.createObjectURL(blob);
          var v = D.video;
          try { v.pause(); } catch (e) { /* 忽略 */ }
          cancelRvfc(v);
          S.rvfcMode = false; S.rvfcPresented = 0; S.lastPresented = 0;
          resetFps();
          v.src = S.blobUrl;
          v.load();
          S.t0 = performance.now();
          armRvfc(v);
          var pr = v.play();
          if (pr && pr.catch) pr.catch(function () { /* 自动播放受限时用户可手动点 */ });
          if (D.hint) D.hint.textContent = '缓存流 · ' + fmtBytes(blob.size);
          stat(ID, 'running', '缓存流 · ' + fmtBytes(blob.size));
          logg(ID, '缓存流就绪 ' + fmtBytes(blob.size) + '（Blob URL，绕过媒体进程证书校验）', 'info');
        })
        .catch(function (e) {
          if (e && e.name === 'AbortError') return;
          logg(ID, '缓存流加载失败: ' + (e && e.message || e), 'err');
          if (D.hint) D.hint.textContent = '缓存流失败';
          if (S.curUrl) setState(S.curUrl, 'err');
          stat(ID, 'fail', '缓存流失败');
        });
      return true;
    }

    function select(i) {
      var o = S.ordered[i];
      if (!o || !o.src) return;
      releaseMedia();                 /* 切片：abort 在途 fetch + 释放旧 Blob */
      S.blobTried = false;
      var src = o.src, tag = o.tag;
      var v = D.video, p = parseSrc(src.name);
      S.cur = i; S.curUrl = src.url; S.curTag = tag;
      S.first = null; S.passed = false; S.fps = 0;
      S.rvfcMode = false; S.rvfcPresented = 0; S.lastPresented = 0;
      resetFps();
      S.vpuPeak = 0; S.decBase = S.kdec;
      cancelRvfc(v);
      markActive(src.url);
      syncDlBtn(src);
      setState(src.url, 'run');
      KEYS.forEach(function (k) { setM(M, k, '—'); });
      setM(M, '片名', p.label + ' · ' + shortName(src.name));
      stat(ID, 'running', tag + ' · ' + p.label);
      logg(ID, '▶ [' + tag + '] ' + shortName(src.name) + ' · ' + p.label + (src.size ? ' · ' + fmtMB(src.size) : ''), 'info');

      v.pause();
      v.muted = false;
      v.src = src.url;
      v.load();
      S.t0 = performance.now();
      armRvfc(v);
      var pr = v.play();
      if (pr && pr.catch) {
        pr.catch(function (e) {
          logg(ID, '自动播放受限(' + e.name + ')，改静音重试', 'warn');
          v.muted = true;
          var p2 = v.play();
          if (p2 && p2.catch) p2.catch(function (e2) { logg(ID, '播放失败: ' + e2.message, 'err'); setState(src.url, 'err'); stat(ID, 'fail', '播放失败'); });
        });
      }
      startTimer();
    }

    function fileExt(n) {
      var m = /\.([a-z0-9]+)$/i.exec(String(n || ''));
      return m ? m[1].toUpperCase() : '';
    }

    function syncDlBtn(src) {
      if (!D.btnDl) return;
      if (!src || !src.url) {
        D.btnDl.disabled = true;
        D.btnDl.textContent = '下载';
        D.btnDl.title = '';
        return;
      }
      var ext = fileExt(src.name);
      D.btnDl.disabled = false;
      D.btnDl.textContent = ext ? ('下载 ' + ext) : '下载';
      D.btnDl.title = '下载 ' + src.name + (src.size ? ' (' + fmtMB(src.size) + ')' : '');
    }

    function downloadCurrent() {
      var o = (S.cur >= 0 && S.cur < S.ordered.length) ? S.ordered[S.cur] : null;
      if (!o || !o.src || !o.src.url) { logg(ID, '先选片源', 'warn'); return; }
      var src = o.src;
      var sep = src.url.indexOf('?') >= 0 ? '&' : '?';
      var a = document.createElement('a');
      a.href = src.url + sep + 'download=1';
      a.download = src.name || 'video.mp4';
      document.body.appendChild(a);
      a.click();
      a.remove();
      logg(ID, '下载 [' + o.tag + '] ' + src.name + (src.size ? ' · ' + fmtMB(src.size) : ''), 'pass');
    }

    function shortName(n) {
      var s = String(n || '');
      return s.length > 26 ? s.slice(0, 24) + '…' : s;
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
      var presented = Math.max(0, total - dropped);   /* total 含掉帧！上屏帧 = total - dropped */
      if (!S.rvfcMode) S.lastPresented = presented;
      if (!S.rvfcMode && !v.paused && !v.ended && q) pushFpsSample(now, presented);
      var curFps = computeFps(now);
      S.fps = curFps != null ? curFps : 0;

      var dur = isFinite(v.duration) ? v.duration : NaN;
      var rate = total > 0 ? (dropped / total) * 100 : 0;
      setM(M, '分辨率', v.videoWidth ? (v.videoWidth + '×' + v.videoHeight) : '—');
      setM(M, '时长', fmtTime(v.currentTime) + ' / ' + fmtTime(dur));
      setM(M, '总帧', total || '—');
      setM(M, '掉帧', dropped || '0', dropped > 0 ? 'warn' : 'ok');
      setM(M, '掉帧率', total > 0 ? rate.toFixed(1) + '%' : '—',
        total > 0 ? (rate > 10 ? 'bad' : (rate > 0 ? 'warn' : 'ok')) : '');
      setM(M, '实时 fps', curFps == null ? '—' : curFps.toFixed(1),
        curFps == null ? '' : (curFps === 0 ? 'warn' : 'ok'));
      if (S.first !== null) setM(M, '首帧', Math.round(S.first) + 'ms', 'ok');

      var shown = S.rvfcMode ? Math.max(presented, S.rvfcPresented) : presented;
      if (!S.passed && shown >= 15 && !v.paused) {
        S.passed = true;
        var res = v.videoWidth ? (v.videoWidth + '×' + v.videoHeight) : '已播';
        var vn = vpuNote();
        if (S.curUrl) setState(S.curUrl, 'ok');
        stat(ID, 'pass', res + ' · 掉帧' + rate.toFixed(1) + '%' + vn);
        logg(ID, 'PASS [' + (S.curTag || '') + '] ' + res + ' · 掉帧' + rate.toFixed(1) + '% · ' + S.fps.toFixed(1) + 'fps' + vn, 'pass');
      }
    }

    function stopAll(quiet) {
      var v = D.video;
      releaseMedia();
      S.blobTried = false;
      stopTimer();
      if (v) {
        try { v.pause(); } catch (e) {}
        cancelRvfc(v);
        try { v.removeAttribute('src'); v.load(); } catch (e) {}
      }
      S.cur = -1; S.curUrl = ''; S.passed = false; S.first = null;
      S.rvfcMode = false; S.rvfcPresented = 0; S.lastPresented = 0;
      resetFps();
      S.decBase = null;
      markActive('');
      syncDlBtn(null);
      KEYS.forEach(function (k) { setM(M, k, '—'); });
      if (!quiet) {
        stat(ID, 'idle', '已停止');
        logg(ID, '■ 停止' + (S.vpuPeak ? ' · VPU 峰' + S.vpuPeak + 'MHz' : ''), 'info');
      }
      S.vpuPeak = 0;
    }

    return {
      id: ID,
      name: '视频硬解',
      icon: '🎬',
      driver: '',
      order: 2,
      mount: function (container) { try { build(container); } catch (e) { logg(ID, '挂载失败: ' + e.message, 'err'); } },
      onShow: function () { if (D.vpu) D.vpu.start(); if (!S.list.length && D.root) loadList(); },
      onHide: function () {
        releaseMedia();
        S.blobTried = false;
        stopTimer();
        if (D.video) {
          try { D.video.pause(); } catch (e) {}
          cancelRvfc(D.video);
        }
        S.rvfcMode = false; S.rvfcPresented = 0; S.lastPresented = 0;
        resetFps();
        if (D.vpu) D.vpu.stop();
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

  var RES_DIM = { '720p': [1280, 720], '1080p': [1920, 1080], '4K': [3840, 2160] };

  var ENC_ROWS = [
    { res: '720p', items: [24, 30, 60, 120] },
    { res: '1080p', items: [24, 30, 60, 120] },
    { res: '4K', items: [24, 30, 60] }
  ];

  var ENC_GROUPS = [
    { codec: 'h264', name: 'H.264', kind: 'wc', rows: ENC_ROWS },
    { codec: 'hevc', name: 'HEVC', kind: 'wc', rows: ENC_ROWS },
    {
      codec: 'mr', name: '视频录制', kind: 'mr', rows: [
        { res: '720p', items: ['mr'] },
        { res: '1080p', items: ['mr'] }
      ]
    }
  ];

  /* 编码组拼装（纯函数）。det = {h264,hevc,vp9,av1} 由 VideoEncoder.isConfigSupported 探测；
     null/缺省 = 尚未探测，保持 3 组基线（H.264 / HEVC / 视频录制），录制永远排在最后一组。 */
  function encGroups(det) {
    var d = det || {};
    var noWC = !!d.noWebCodecs;
    var wcBadge = noWC ? (window.isSecureContext ? '需 WebCodecs' : '需 HTTPS') : '';
    var out = [
      { codec: 'h264', name: 'H.264', kind: 'wc', rows: ENC_ROWS, supported: !noWC, badgeText: wcBadge },
      { codec: 'hevc', name: 'HEVC', kind: 'wc', rows: ENC_ROWS, supported: !noWC && d.hevc !== false, badgeText: wcBadge }
    ];
    if (d.vp9) out.push({ codec: 'vp9', name: 'VP9', kind: 'wc', rows: ENC_ROWS, supported: true });
    if (d.av1) out.push({ codec: 'av1', name: 'AV1', kind: 'wc', rows: ENC_ROWS, supported: true });
    out.push({
      codec: 'mr', name: '视频录制', kind: 'mr', supported: true, rows: [
        { res: '720p', items: ['mr'] },
        { res: '1080p', items: ['mr'] }
      ]
    });
    return out;
  }

  /* 档位 → 展示计划（纯函数）：组头 A/B/C…，组内 1..n 连编，tag 形如 A2 */
  function encPlan(det) {
    var out = [];
    encGroups(det).forEach(function (g, gi) {
      var letter = String.fromCharCode(65 + gi), no = 0;
      var rows = g.rows.map(function (r) {
        var items = r.items.map(function (item) {
          no += 1;
          var isMr = item === 'mr';
          return {
            res: r.res, item: item, isMr: isMr, n: no, tag: letter + no,
            label: isMr ? (no + '. ' + r.res + ' 录制') : (no + '. ' + item + 'fps')
          };
        });
        return { res: r.res, items: items };
      });
      out.push({
        codec: g.codec, kind: g.kind, letter: letter,
        name: letter + '. ' + g.name, count: no, rows: rows,
        supported: g.supported !== false,
        badge: g.supported === false ? (g.badgeText || '不支持') : ''
      });
    });
    return out;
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
      view: 'main', busy: false, opt: { br: 'auto', dur: 3, input: 'canvas', fmt: 'avc' },
      drawing: false, drawRaf: 0, rec: null, recStream: null, recTimer: 0,
      dec: null, pbTimer: 0, abort: false, matrixBusy: false,
      blob: null, blobUrl: null, blobName: '', lastWC: null, pills: {}, runs: {}, chips: [],
      vpuLast: 0, vpuPeak: 0, kenc: null, encBase: null, encErr: 0,
      det: null, detDone: false, detBusy: false
    };
    var D = {}, M = {}, mx = null, mxCtx = null;
    var KEYS = ['编码帧', 'Key 帧', '字节 · 码率', '耗时 · fps', '回放解码', 'VPU 频点'];

    /* ------------------------------------------------------------ 挂载 */

    function build(container) {
      injectStyle();
      if (D.root) { container.appendChild(D.root); return; }
      var root = el('div', 'mv');
      root.innerHTML =
        '<div class="mv-warn" data-r="warn" hidden></div>' +
        '<div class="mv-card" data-v="main">' +
          '<div class="mv-params">' +
            '<div class="mv-pgrp"><span class="mv-plab">码率</span><div class="mv-chips" data-c="br"></div></div>' +
            '<div class="mv-pgrp"><span class="mv-plab">时长</span><div class="mv-chips" data-c="dur"></div></div>' +
            '<button class="mv-btn mv-mx" data-a="adv">⚙ 高级</button>' +
          '</div>' +
          '<div class="mv-adv" data-r="adv" hidden>' +
            '<div class="mv-pgrp"><span class="mv-plab">输入</span><div class="mv-chips" data-c="input"></div></div>' +
            '<div class="mv-pgrp"><span class="mv-plab">封装</span><div class="mv-chips" data-c="fmt"></div></div>' +
            '<button class="mv-btn mv-mx" data-a="matrix">对照矩阵</button>' +
          '</div>' +
        '</div>' +
        '<div class="mv-card" data-v="main">' +
          '<div data-r="grps"></div>' +
        '</div>' +
        '<div class="mv-card" data-v="main">' +
          '<div data-r="metrics" style="margin-bottom:8px"></div>' +
          '<div class="mv-ctrl" style="margin:0 0 0">' +
            '<button class="mv-btn" data-a="replay">重播</button>' +
            '<button class="mv-btn" data-a="stop">停止</button>' +
            '<button class="mv-btn" data-a="download" disabled>下载</button>' +
          '</div>' +
          '<div class="mv-cv-wrap">' +
            '<div class="mv-pane"><div class="mv-h">源画布</div>' +
              '<canvas data-r="cv" width="1280" height="720"></canvas></div>' +
            '<div class="mv-pane"><div class="mv-h" data-r="pbTitle">回放区</div>' +
              '<video data-r="vp" controls playsinline muted style="display:none"></video>' +
              '<canvas data-r="pc" width="1280" height="720" style="display:none"></canvas></div>' +
          '</div>' +
        '</div>' +
        '<div class="mv-card" data-v="matrix" hidden>' +
          '<div class="mv-ctrl" style="margin:0 0 6px">' +
            '<button class="mv-btn" data-a="back">← 档位</button>' +
            '<button class="mv-btn pri" data-a="efgh">跑 E/F/G/H (Fast/HEVC)</button>' +
            '<button class="mv-btn" data-a="abcd">跑 A/B/C/D (Slow/AnnexB/RT)</button>' +
          '</div>' +
          '<table class="mv-tbl"><thead><tr>' +
            '<th>Case</th><th>输入</th><th>编码</th><th>结果</th><th>首帧 ts</th>' +
          '</tr></thead><tbody data-r="tb"></tbody></table>' +
        '</div>';

      D.root = root;
      D.cv = root.querySelector('[data-r="cv"]');
      D.cvCtx = D.cv.getContext('2d');
      D.vp = root.querySelector('[data-r="vp"]');
      D.pc = root.querySelector('[data-r="pc"]');
      D.pcCtx = D.pc.getContext('2d');
      D.pbTitle = root.querySelector('[data-r="pbTitle"]');
      D.grps = root.querySelector('[data-r="grps"]');
      D.warn = root.querySelector('[data-r="warn"]');
      D.adv = root.querySelector('[data-r="adv"]');
      D.btnAdv = root.querySelector('[data-a="adv"]');
      D.tb = root.querySelector('[data-r="tb"]');
      D.btnDl = root.querySelector('[data-a="download"]');
      D.views = {
        main: root.querySelectorAll('[data-v="main"]'),
        matrix: root.querySelector('[data-v="matrix"]')
      };
      M = metricStrip(root.querySelector('[data-r="metrics"]'), KEYS);
      D.vpu = createVpu(updateVpu);
      D.vpu.start();

      root.addEventListener('click', function (ev) {
        var t = ev.target;
        if (!t || !t.closest) return;
        var hit = t.closest('[data-a]');
        if (hit && root.contains(hit)) act(hit.getAttribute('data-a'));
      });
      D.vp.addEventListener('ended', function () { stopPbTimer(); logg(ID, '回放结束', 'info'); });

      buildChips(root);
      buildGroups();
      probeEnc();
      setView('main');
      container.appendChild(root);
    }

    /* --------------------------------------------------- 参数条 / 档位 */

    var CHIP_DEFS = {
      br: [{ v: 'auto', t: '自动' }, { v: 2, t: '2M' }, { v: 6, t: '6M' }, { v: 12, t: '12M' }, { v: 24, t: '24M' }, { v: 40, t: '40M' }],
      dur: [{ v: 2, t: '2s' }, { v: 3, t: '3s' }, { v: 5, t: '5s' }, { v: 10, t: '10s' }],
      input: [{ v: 'canvas', t: 'Canvas' }, { v: 'nv12', t: 'NV12' }],
      fmt: [{ v: 'avc', t: 'AVCC' }, { v: 'annexb', t: 'AnnexB' }]
    };

    function buildChips(root) {
      Object.keys(CHIP_DEFS).forEach(function (key) {
        var host = root.querySelector('[data-c="' + key + '"]');
        CHIP_DEFS[key].forEach(function (o) {
          var b = el('button', 'mv-chip' + (o.v === st.opt[key] ? ' on' : ''), o.t);
          b.addEventListener('click', function () {
            st.opt[key] = o.v;
            refreshChips();
            logg(ID, '参数 ' + key + '=' + o.v, 'info');
          });
          st.chips.push({ key: key, val: o.v, node: b });
          host.appendChild(b);
        });
      });
    }

    function refreshChips() {
      st.chips.forEach(function (c) { c.node.classList.toggle('on', st.opt[c.key] === c.val); });
    }

    function bitrateFor(res, fps) {
      if (st.opt.br !== 'auto') return st.opt.br * 1e6;
      var base = res === '720p' ? 4e6 : (res === '1080p' ? 6e6 : 20e6);
      if (fps >= 60) base *= 1.5;
      return Math.round(base);
    }

    function codecCands(codec, res, fps) {
      if (codec === 'vp9') {
        return res === '4K' ? ['vp09.00.31.08', 'vp09.00.10.08'] : ['vp09.00.10.08', 'vp09.00.31.08'];
      }
      if (codec === 'av1') {
        return res === '4K' ? ['av01.0.08M.08', 'av01.0.04M.08'] : ['av01.0.04M.08', 'av01.0.08M.08'];
      }
      if (codec === 'h264') {
        if (res === '720p') return ['avc1.4d001f', 'avc1.42E01E', 'avc1.64001f'];
        if (res === '1080p') return fps > 60 ? ['avc1.4d0033', 'avc1.640033', 'avc1.4d0028'] : ['avc1.4d0028', 'avc1.640028'];
        return ['avc1.640033', 'avc1.4d0033'];
      }
      return res === '4K' ? ['hvc1.1.6.L150.90', 'hvc1.1.6.L153.90', 'hvc1.1.6.L120.90']
        : ['hvc1.1.6.L120.90', 'hvc1.1.6.L150.90'];
    }

    function pkey(codec, res, fps) { return codec + '|' + res + '|' + fps; }

    function buildGroups() {
      D.grps.innerHTML = '';
      st.pills = {};
      encPlan(st.det).forEach(function (g) {
        var card = el('div', 'mv-grp');
        var head = el('button', 'mv-ghead');
        var open = !g.badge;
        head.setAttribute('aria-expanded', open ? 'true' : 'false');
        var arrow = el('span', 'mv-ga', '▾');
        arrow.textContent = open ? '▾' : '▸';
        head.appendChild(arrow);
        head.appendChild(el('span', 'mv-gn', g.name));
        head.appendChild(el('span', 'mv-gc', '· ' + g.count + '档'));
        if (g.badge) head.appendChild(el('span', 'mv-badge', g.badge));
        head.appendChild(el('span', 'mv-gp', ''));
        var body = el('div', 'mv-gbody');
        if (!open) { body.style.maxHeight = '0px'; body.style.opacity = '0'; }
        g.rows.forEach(function (row) {
          var r = el('div', 'mv-row');
          r.appendChild(el('span', 'mv-rlab', row.res));
          var pills = el('div', 'mv-pills');
          row.items.forEach(function (it) {
            var k = pkey(g.kind + ':' + g.codec, it.res, it.isMr ? 'mr' : it.item);
            var b = el('button', 'mv-pill');
            b.title = it.tag + ' · ' + g.name + ' ' + it.res + ' ' + (it.isMr ? 'MediaRecorder' : it.item + 'fps');
            var pm = el('span', 'mv-pm');
            pm.appendChild(document.createTextNode(it.label));
            var ps = el('span', 'mv-ps', '—');
            var dot = el('i', 'mv-dot');
            b.appendChild(pm); b.appendChild(ps); b.appendChild(dot);
            if (!g.supported) {
              b.classList.add('no');
              b.title += ' · ' + (g.badge || '不可用');
            }
            b.addEventListener('click', function () {
              if (it.isMr) runRec(it.res, k, b, it.tag);
              else runWC(g.codec, it.res, it.item, k, b, it.tag);
            });
            st.pills[k] = { btn: b, sub: ps, dot: dot, tag: it.tag };
            pills.appendChild(b);
          });
          r.appendChild(pills);
          body.appendChild(r);
        });
        if (open) body.style.maxHeight = 'none';
        card.appendChild(head);
        card.appendChild(body);
        head.addEventListener('click', function () {
          var open = head.getAttribute('aria-expanded') !== 'false';
          if (open) {
            body.style.maxHeight = body.scrollHeight + 'px';
            void body.offsetHeight;
            body.style.maxHeight = '0px';
            body.style.opacity = '0';
            head.setAttribute('aria-expanded', 'false');
            arrow.textContent = '▸';
          } else {
            body.style.maxHeight = body.scrollHeight + 'px';
            body.style.opacity = '1';
            head.setAttribute('aria-expanded', 'true');
            arrow.textContent = '▾';
            clearTimeout(card._t);
            card._t = setTimeout(function () { body.style.maxHeight = 'none'; }, 280);
          }
        });
        D.grps.appendChild(card);
      });
    }

    /* --------- 启动探测：VideoEncoder.isConfigSupported 决定 VP9 / AV1 组是否出现 --------- */
    function probeOne(cand, w, h) {
      if (typeof VideoEncoder === 'undefined' || typeof VideoEncoder.isConfigSupported !== 'function') {
        return Promise.resolve(false);
      }
      function ask(hw) {
        try {
          return VideoEncoder.isConfigSupported({
            codec: cand, width: w, height: h, bitrate: 4e6, framerate: 30, hardwareAcceleration: hw
          }).then(function (r) { return !!(r && r.supported); }).catch(function () { return false; });
        } catch (e) { return Promise.resolve(false); }
      }
      return ask('prefer-hardware').then(function (ok) { return ok ? true : ask('no-preference'); });
    }

    function showEncWarn() {
      if (!D.warn) return;
      D.warn.hidden = false;
      D.warn.innerHTML = window.isSecureContext
        ? '<b>当前浏览器不支持 WebCodecs VideoEncoder</b>' +
          '<span>A/B 档（H.264 / HEVC）不可用；C 档「视频录制」仍可正常使用。</span>'
        : '<b>当前为非安全 HTTP，浏览器屏蔽了 WebCodecs（A/B 档）</b>' +
          '<span>请改用 HTTPS（https://' + (location.host || '本机IP:8765') + '/，' +
          '首次可访问 <code>/ca.crt</code> 安装本地 CA 免警告）或 adb reverse tcp:8765 后访问 ' +
          'http://127.0.0.1:8765；C 档「视频录制」不受限，可直接使用。</span>';
      D.warn.style.display = '';
    }

    function probeEnc() {
      if (st.detDone || st.detBusy) return;
      if (typeof VideoEncoder === 'undefined') {
        st.det = { h264: false, hevc: false, vp9: false, av1: false, noWebCodecs: true };
        st.detDone = true;
        buildGroups();
        showEncWarn();
        stat(ID, 'idle', '需 HTTPS');
        logg(ID, 'VideoEncoder 不可用 · ' +
          (window.isSecureContext ? '浏览器不支持' : '非安全 HTTP 屏蔽 WebCodecs') +
          ' · A/B 档禁用，C 档录制可用', 'warn');
        return;
      }
      st.detBusy = true;
      var det = { h264: true, hevc: true, vp9: false, av1: false };
      var jobs = [['hevc', 'hvc1.1.6.L120.90'], ['vp9', 'vp09.00.10.08'], ['av1', 'av01.0.04M.08']];
      Promise.all(jobs.map(function (j) {
        return probeOne(j[1], 1280, 720).then(function (ok) { det[j[0]] = ok; });
      })).then(function () {
        st.det = det;
        st.detDone = true;
        st.detBusy = false;
        buildGroups();
        logg(ID, '编码探测 · H.264✓ HEVC' + (det.hevc ? '✓' : '✗') +
          ' VP9' + (det.vp9 ? '✓' : '✗') + ' AV1' + (det.av1 ? '✓' : '✗'), 'info');
      }).catch(function () { st.detDone = true; st.detBusy = false; });
    }

    function setView(name) {
      st.view = name;
      for (var i = 0; i < D.views.main.length; i++) D.views.main[i].hidden = name !== 'main';
      D.views.matrix.hidden = name !== 'matrix';
    }

    function markPill(k, state, sub) {
      var p = st.pills[k];
      if (!p) return;
      p.dot.className = 'mv-dot ' + state;
      if (sub != null) p.sub.textContent = sub;
      p.btn.classList.toggle('on', state === 'run');
      if (state !== 'run') p.btn.classList.remove('on');
    }

    function act(a) {
      switch (a) {
        case 'adv': toggleAdv(); break;
        case 'matrix': stopAll(true); setView('matrix'); break;
        case 'back': stopAll(true); setView('main'); break;
        case 'replay': replay(); break;
        case 'stop': stopAll(false); break;
        case 'download': download(); break;
        case 'efgh': runMatrix('efgh'); break;
        case 'abcd': runMatrix('abcd'); break;
      }
    }

    function toggleAdv() {
      var open = D.adv.hidden;
      D.adv.hidden = !open;
      D.btnAdv.classList.toggle('on', open);
    }

    /* ------------------------------------------------ 公共绘制 / 定时器 */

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

    function resetMetrics() {
      KEYS.forEach(function (k) { setM(M, k, '—'); });
    }

    function updateVpu(t) {
      var v = vpuOf(t);
      var vp = (t && t.connected) ? (t.vpu || null) : null;
      if (vp && vp.enc_frames != null && isFinite(Number(vp.enc_frames))) {
        st.kenc = Number(vp.enc_frames);
        if (st.encBase == null) st.encBase = st.kenc;      /* 开测基线 */
      } else {
        st.kenc = null;                                   /* DETAIL 掩码关闭：干净隐藏增量 */
        st.encBase = null;
      }
      if (vp && vp.enc_err != null && isFinite(Number(vp.enc_err))) st.encErr = Number(vp.enc_err);
      else st.encErr = 0;
      if (!v) {
        setM(M, 'VPU 频点', '--');
        setSub(M, 'VPU 频点', '');
        return;
      }
      st.vpuLast = v.mhz;
      if (st.busy && v.mhz > st.vpuPeak) st.vpuPeak = v.mhz;
      setM(M, 'VPU 频点', v.mhz + ' MHz', st.encErr > 0 ? 'warn' : 'ok');
      var parts = [];
      if (v.sub) parts.push(v.sub);
      if (st.encBase != null && st.kenc != null && st.kenc >= st.encBase) parts.push('核+' + (st.kenc - st.encBase) + '帧');
      if (st.encErr > 0) parts.push('err' + st.encErr);
      if (st.vpuPeak && st.vpuPeak > v.mhz) parts.push('峰' + st.vpuPeak);
      setSub(M, 'VPU 频点', parts.join(' · '), st.encErr > 0 ? 'bad' : '');
    }

    function vpuNote() {
      if (!st.vpuLast) return '';
      var s = ' · vpu=' + st.vpuLast + 'MHz';
      if (st.vpuPeak && st.vpuPeak > st.vpuLast) s += ' · 峰' + st.vpuPeak + 'MHz';
      return s;
    }

    /* ------------------------------------------------------- MediaRecorder */

    function runRec(res, k, btn, tag) {
      if (st.busy) { logg(ID, '正在测试中', 'warn'); return; }
      if (typeof MediaRecorder === 'undefined') {
        logg(ID, 'MediaRecorder 不可用', 'err');
        markPill(k, 'err', 'x'); stat(ID, 'fail', '无 MediaRecorder');
        return;
      }
      var dim = RES_DIM[res];
      if (!dim) { logg(ID, 'MR 仅支持 720p/1080p', 'warn'); return; }
      stopAll(true);
      st.abort = false;
      resetMetrics();
      D.vp.style.display = 'block';
      D.pc.style.display = 'none';
      D.pbTitle.textContent = '回放区 · MediaRecorder';
      D.cv.width = dim[0]; D.cv.height = dim[1];
      st.busy = true;
      st.vpuPeak = 0; st.encBase = st.kenc;
      markPill(k, 'run', '…');
      btn.classList.add('on');

      var durMs = st.opt.dur * 1000;
      var bits = bitrateFor(res, 30);
      var can = typeof MediaRecorder.isTypeSupported === 'function'
        ? function (t) { return MediaRecorder.isTypeSupported(t); }
        : function () { return false; };
      var chosen = pickMrMime(res, can, mrTypesFromCaps());
      var mime0 = chosen || '浏览器默认';
      var ext0 = chosen ? mrExt(chosen) : 'webm';
      logg(ID, '● [' + tag + '] MR ' + res + ' · ' + (bits / 1e6) + 'Mbps · ' + st.opt.dur + 's · ' + mime0 + ' → .' + ext0, 'info');

      var chunks = [], total = 0, frames = 0, t0 = performance.now();
      var open = true;
      (function loop() {
        if (!open) return;
        drawSrc(D.cvCtx, dim[0], dim[1], frames);
        if (++frames % 15 === 0) setM(M, '编码帧', String(frames));
        st.drawRaf = requestAnimationFrame(loop);
      })();

      var stream;
      try { stream = D.cv.captureStream(30); }
      catch (e) { open = false; stopDraw(); st.busy = false; markPill(k, 'err', 'x'); logg(ID, 'captureStream 失败: ' + e.message, 'err'); stat(ID, 'fail', 'captureStream 失败'); return; }
      st.recStream = stream;
      var opts = { videoBitsPerSecond: bits };
      if (chosen) opts.mimeType = chosen;
      var rec;
      try { rec = new MediaRecorder(stream, opts); }
      catch (e) { open = false; stopDraw(); st.busy = false; markPill(k, 'err', 'x'); logg(ID, 'MediaRecorder 创建失败: ' + e.message, 'err'); stat(ID, 'fail', '创建失败'); return; }
      st.rec = rec;
      rec.ondataavailable = function (e) {
        if (e.data && e.data.size > 0) {
          chunks.push(e.data); total += e.data.size;
          setM(M, '字节 · 码率', fmtM(total));
        }
      };
      rec.onerror = function (e) {
        logg(ID, '录制异常: ' + (e && e.error ? e.error.message : e), 'err');
        markPill(k, 'err', 'x'); st.busy = false; stat(ID, 'fail', '录制异常');
      };
      rec.onstop = function () {
        if (st.rec !== rec) return;
        open = false; stopDraw(); cleanupStream();
        var ms = performance.now() - t0;
        var mtype = chosen || (rec && rec.mimeType) || 'video/webm';
        var ext = mrExt(mtype);
        var blob = new Blob(chunks, { type: mtype });
        var fps = ms > 0 ? frames / (ms / 1000) : 0;
        setM(M, '编码帧', String(frames), 'ok');
        setM(M, 'Key 帧', '—');
        setM(M, '字节 · 码率', fmtBytes(blob.size) + ' · ' + mbps(blob.size, ms) + 'Mbps', 'ok');
        setM(M, '耗时 · fps', Math.round(ms) + 'ms · ' + fps.toFixed(1), 'ok');
        st.busy = false;
        if (blob.size > 0) {
          if (st.blobUrl) { URL.revokeObjectURL(st.blobUrl); st.blobUrl = null; }
          st.blob = blob; st.blobUrl = URL.createObjectURL(blob);
          st.blobName = 'dagu-mr-' + res + '-' + st.opt.dur + 's.' + ext;
          D.btnDl.disabled = false;
          D.btnDl.textContent = '下载 ' + ext.toUpperCase();
          st.lastWC = null;
          D.vp.src = st.blobUrl; D.vp.loop = false; D.vp.load();
          var p = D.vp.play();
          if (p && p.catch) p.catch(function (e) { logg(ID, '回放播放受限: ' + e.message, 'warn'); });
          startPbTimer();
          markPill(k, 'ok', fmtM(blob.size));
          stat(ID, 'pass', '[' + tag + '] MR ' + res + ' · .' + ext + ' · ' + fmtMB(blob.size));
          logg(ID, 'PASS [' + tag + '] MR ' + res + ' · ' + mtype + ' · ' + frames + ' 帧 · ' + fmtBytes(blob.size) + vpuNote(), 'pass');
        } else {
          markPill(k, 'err', 'x');
          logg(ID, '产物为空', 'err'); stat(ID, 'fail', '产物为空');
        }
      };
      rec.start(1000);
      st.recTimer = setTimeout(function () { if (rec.state !== 'inactive') { try { rec.stop(); } catch (e) {} } }, durMs);
      stat(ID, 'running', '[' + tag + '] MR ' + res + ' ' + st.opt.dur + 's');
    }

    function cleanupStream() {
      if (st.recStream) {
        try { st.recStream.getTracks().forEach(function (t) { try { t.stop(); } catch (e) {} }); } catch (e) {}
        st.recStream = null;
      }
      if (st.recTimer) { clearTimeout(st.recTimer); st.recTimer = 0; }
    }

    /* ---------------------------------------------------------- WebCodecs */

    /* (codec,w,h,fps,fmt) → 已确认可用的 codec profile，避免重复异步探测；码率按当次重建 */
    var codecCache = {};

    function mkcfg(cdc, dim, fps, bits, fmt, codec, hw) {
      var cfg = {
        codec: cdc, width: dim[0], height: dim[1],
        bitrate: bits, framerate: fps, hardwareAcceleration: hw || 'prefer-hardware'
      };
      if (codec === 'h264') cfg.avc = { format: fmt === 'annexb' ? 'annexb' : 'avc' };
      return cfg;
    }

    /* 探测用极简配置：hw 未指定则不写死硬件偏好（Android 部分机型只认 no-preference） */
    function probeSupport(cfg) {
      if (typeof VideoEncoder === 'undefined' || typeof VideoEncoder.isConfigSupported !== 'function') {
        return Promise.resolve(false);
      }
      try {
        return VideoEncoder.isConfigSupported(cfg).then(function (r) { return !!(r && r.supported); })
          .catch(function () { return false; });
      } catch (e) { return Promise.resolve(false); }
    }

    async function resolveCodec(codec, res, fps, dim, bits) {
      var fmt0 = codec === 'h264' ? (st.opt.fmt === 'annexb' ? 'annexb' : 'avc') : '';
      var key = codec + '|' + dim[0] + 'x' + dim[1] + '|' + fps + '|' + fmt0;
      var hit = codecCache[key];
      if (hit) {
        logg(ID, 'codec 缓存 ' + hit.codec + ' fmt=' + hit.fmt + ' hw=' + hit.hw + ' ' + dim[0] + 'x' + dim[1] + '@' + fps, 'info');
        return {
          cfg: mkcfg(hit.codec, dim, fps, bits, hit.fmt, codec, hit.hw),
          codec: hit.codec, fmt: hit.fmt, hw: hit.hw, cached: true
        };
      }
      var cands = codecCands(codec, res, fps);
      var fmts = codec !== 'h264' ? ['']
        : (fmt0 === 'annexb' ? ['annexb', 'avc'] : ['avc', 'annexb']);
      var hwModes = ['prefer-hardware', 'no-preference'];
      for (var h = 0; h < hwModes.length; h++) {
        for (var fi = 0; fi < fmts.length; fi++) {
          for (var i = 0; i < cands.length; i++) {
            var cfg = mkcfg(cands[i], dim, fps, bits, fmts[fi], codec, hwModes[h]);
            var sup = await probeSupport(cfg);
            if (!sup) continue;
            if (h === 1) logg(ID, 'prefer-hardware 全档被拒 · 退回 hw=no-preference（可能软编）', 'warn');
            else if (fi === 1) logg(ID, 'AnnexB 不支持，回退 avc', 'warn');
            logg(ID, 'codec=' + cands[i] + ' fmt=' + fmts[fi] + ' hw=' + hwModes[h] + ' ' + dim[0] + 'x' + dim[1] + '@' + fps, 'info');
            codecCache[key] = { codec: cands[i], fmt: fmts[fi], hw: hwModes[h] };
            return { cfg: cfg, codec: cands[i], fmt: fmts[fi], hw: hwModes[h] };
          }
        }
      }
      return null;
    }

    async function runWC(codec, res, fps, k, btn, tag) {
      if (st.busy) { logg(ID, '正在测试中', 'warn'); return; }
      if (typeof VideoEncoder === 'undefined') {
        logg(ID, '无 VideoEncoder', 'err');
        markPill(k, 'err', 'x'); stat(ID, 'fail', '无 VideoEncoder');
        return;
      }
      var dim = RES_DIM[res];
      var bits = bitrateFor(res, fps);
      var count = Math.min(Math.round(fps * st.opt.dur), 600);
      stopAll(true);
      st.abort = false;
      resetMetrics();
      st.busy = true;
      st.vpuPeak = 0; st.encBase = st.kenc;
      markPill(k, 'run', '…');
      btn.classList.add('on');
      D.cv.width = dim[0]; D.cv.height = dim[1];
      D.pc.style.display = 'none';
      D.pbTitle.textContent = '回放区 · VideoDecoder';

      var pick = await resolveCodec(codec, res, fps, dim, bits);
      if (!pick) {
        st.busy = false; markPill(k, 'err', 'x');
        logg(ID, '不支持 ' + codec + ' ' + res + '@' + fps, 'err');
        stat(ID, 'fail', '不支持 ' + codec + ' ' + res);
        return;
      }
      if (st.abort) { st.busy = false; return; }

      logg(ID, '● [' + tag + '] ' + pick.codec + ' ' + res + '@' + fps + ' · hw=' + (pick.hw || 'prefer-hardware') +
        ' · ' + count + ' 帧 · ' + (bits / 1e6) + 'Mbps', 'info');
      var chunks = [], keys = 0, bytes = 0, decCfg = null, errs = 0;
      var enc;
      try {
        enc = new VideoEncoder({
          output: function (chunk, meta) {
            chunks.push(chunk);
            bytes += chunk.byteLength;
            if (chunk.type === 'key') keys++;
            if (!decCfg) {
              /* Android Chrome 的 VP9/AV1（及 Annex-B H.264）不带 description：不是缺失，直接配置解码 */
              var d = (meta && meta.decoderConfig) || null;
              var desc = d && d.description ? new Uint8Array(d.description) : null;
              decCfg = {
                codec: (d && d.codec) || pick.codec,
                codedWidth: (d && d.codedWidth) || dim[0],
                codedHeight: (d && d.codedHeight) || dim[1],
                hardwareAcceleration: pick.hw || 'prefer-hardware'
              };
              if (desc && desc.byteLength) decCfg.description = desc;
            }
            if (chunks.length % 15 === 0) {
              setM(M, '编码帧', chunks.length + '/' + count);
              setM(M, '字节 · 码率', fmtM(bytes));
            }
          },
          error: function (e) { errs++; logg(ID, '编码器异常: ' + e, 'err'); }
        });
        enc.configure(pick.cfg);
      } catch (e) {
        st.busy = false; markPill(k, 'err', 'x');
        logg(ID, '编码器初始化失败: ' + e.message, 'err');
        stat(ID, 'fail', '初始化失败');
        return;
      }

      var useNv12 = st.opt.input === 'nv12';
      var ts = Math.round(1e6 / fps);
      var t0 = performance.now();
      for (var i = 0; i < count; i++) {
        if (st.abort) break;
        var vf;
        try {
          vf = useNv12 ? makeNv12Frame(dim[0], dim[1], i)
            : (drawSrc(D.cvCtx, dim[0], dim[1], i), new VideoFrame(D.cv, { timestamp: i * ts, duration: ts }));
        } catch (e) {
          if (useNv12) {
            useNv12 = false;
            logg(ID, 'NV12 建帧失败，回退 Canvas: ' + e.message, 'warn');
            i--; continue;
          }
          logg(ID, '建帧失败 #' + i + ': ' + e.message, 'err');
          break;
        }
        try { enc.encode(vf, { keyFrame: (i % fps === 0) }); }
        catch (e) { logg(ID, 'encode 异常 #' + i + ': ' + e.message, 'err'); vf.close(); break; }
        vf.close();
        setM(M, '编码帧', (i + 1) + '/' + count);
        if (enc.encodeQueueSize > 6) await sleep(8);
      }
      try { await enc.flush(); } catch (e) { logg(ID, 'flush 异常: ' + e.message, 'warn'); }
      var ms = performance.now() - t0;
      try { if (enc.state !== 'closed') enc.close(); } catch (e) {}
      st.busy = false;

      var mfps = ms > 0 ? chunks.length / (ms / 1000) : 0;
      setM(M, '编码帧', chunks.length + '/' + count, chunks.length >= count ? 'ok' : 'warn');
      setM(M, 'Key 帧', String(keys), keys > 0 ? 'ok' : '');
      setM(M, '字节 · 码率', fmtBytes(bytes) + ' · ' + mbps(bytes, ms) + 'Mbps', 'ok');
      setM(M, '耗时 · fps', Math.round(ms) + 'ms · ' + mfps.toFixed(1), 'ok');

      var short = codec === 'h264' ? 'H264' : (codec === 'hevc' ? 'HEVC' : (codec === 'vp9' ? 'VP9' : 'AV1'));
      var label = '[' + tag + '] ' + short + ' ' + res + (fps ? fps : '') + ' · ' + chunks.length + '/' + count + ' · ' + mfps.toFixed(1) + 'fps';
      if (!chunks.length || errs) {
        markPill(k, 'err', 'x');
        logg(ID, '编码失败 chunks=' + chunks.length + ' errs=' + errs, 'err');
        stat(ID, 'fail', label);
        return;
      }
      markPill(k, 'ok', mfps.toFixed(1) + 'fps');
      logg(ID, 'PASS ' + label + ' · codec=' + pick.codec + ' hw=' + (pick.hw || 'prefer-hardware') + vpuNote(), 'pass');
      st.lastWC = decCfg ? { cfg: decCfg, chunks: chunks, label: label } : null;
      if (!decCfg) { stat(ID, 'pass', label); logg(ID, '无 decoderConfig，跳过回放', 'warn'); return; }
      await playWC(decCfg, chunks, label);
    }

    /* 单遍回放：喂满 → flush → close，绝不倒跳时间戳防 Jetsam OOM */
    async function playWC(cfgRaw, chunks, label) {
      stopPlayback();
      if (typeof VideoDecoder === 'undefined') {
        logg(ID, '无 VideoDecoder，跳过回放', 'warn');
        stat(ID, 'pass', label);
        return;
      }
      var built = buildDecCfg(cfgRaw, '', null, cfgRaw.hardwareAcceleration);
      var cfg = built.cfg;
      if (!built.hasDesc) logg(ID, '无 description · 直接配置 ' + cfg.codec, 'info');
      var sup = await decSupported(cfg);
      if (!sup) {
        cfg.hardwareAcceleration = 'no-preference';
        sup = await decSupported(cfg);
        if (sup) logg(ID, '回放 hw=no-preference', 'warn');
      }
      if (!sup) {
        logg(ID, '回放解码不支持 ' + cfg.codec, 'warn');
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
      var feed = cloneChunks(chunks);
      var total = feed.length;
      for (var i = 0; i < total; i++) {
        if (st.abort || dec.state !== 'configured') break;
        try { dec.decode(feed[i]); }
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
        var enc = null, step = 0;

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
            if (enc.state === 'configured') enc.flush().then(finish, function () { fatal = 'flush 异常'; finish(); });
            else finish();
            return;
          }
          var vf;
          try {
            vf = c.nv12 ? makeNv12Frame(1920, 1080, step) : makeCanvasFrame(mxCtx, cvx, 1920, 1080, step);
          } catch (e) { fatal = c.nv12 ? 'NV12 不支持' : '建帧失败'; finish(); return; }
          try { enc.encode(vf, { keyFrame: (step % 30 === 0) }); }
          catch (e) { vf.close(); fatal = 'encode 抛错'; finish(); return; }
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
        } catch (e) { fatal = '初始化失败'; finish(); return; }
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
      setView('matrix');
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
      if (!st.blob || !st.blobUrl) { logg(ID, '暂无可下载产物', 'warn'); return; }
      var a = document.createElement('a');
      a.href = st.blobUrl;
      a.download = st.blobName || ('dagu-rec.' + mrExt(st.blob.type));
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
      st.busy = false;
      if (!quiet) { stat(ID, 'idle', '已停止'); logg(ID, '■ 停止', 'info'); }
    }

    return {
      id: ID,
      name: '视频硬编',
      icon: '🎥',
      driver: '',
      order: 3,
      mount: function (container) { try { build(container); } catch (e) { logg(ID, '挂载失败: ' + e.message, 'err'); } },
      onShow: function () { if (D.vpu) D.vpu.start(); if (D.root) setView(st.view); probeEnc(); },
      onHide: function () { stopAll(true); if (D.vpu) D.vpu.stop(); }
    };
  }

  /* --------------------------------------------------- 离线自检用导出 */

  if (typeof window !== 'undefined') {
    window.__daguVideoPure = {
      parseSrc: parseSrc, buildGroups: buildGroups, decPlan: decPlan, encPlan: encPlan,
      vpuOf: vpuOf, createVpu: createVpu,
      pickMrMime: pickMrMime, mrTypesFromCaps: mrTypesFromCaps,
      mrExt: mrExt, mrPreferList: mrPreferList, MR_PREF: MR_PREF,
      srcMime: srcMime, playHint: playHint, canPlayFn: canPlayFn,
      encGroups: encGroups, buildDecCfg: buildDecCfg, cloneChunks: cloneChunks,
      CODEC_GROUPS: CODEC_GROUPS, RES_ORDER: RES_ORDER, ENC_GROUPS: ENC_GROUPS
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
