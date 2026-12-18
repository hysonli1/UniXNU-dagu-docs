/* Dagu Hardware Lab — 底层驱动测试模块
 * 模块: gpu / audio / touch / sensors / wifi
 * 依赖冻结接口: window.DaguLab.registerModule / log / setStatus
 * 说明: 所有采样循环、音频、麦克风、事件监听均在 onHide() 中干净停止。
 */
(function () {
  'use strict';

  var STYLE_ID = 'hw-style';

  /* ---------------- 共享工具 ---------------- */

  function log(id, msg, level) {
    try {
      if (window.DaguLab && typeof window.DaguLab.log === 'function') {
        window.DaguLab.log(id, msg, level || 'info');
      }
    } catch (e) { /* 忽略 */ }
  }

  function setStatus(id, state, summary) {
    try {
      if (window.DaguLab && typeof window.DaguLab.setStatus === 'function') {
        window.DaguLab.setStatus(id, state, summary || '');
      }
    } catch (e) { /* 忽略 */ }
  }

  function el(tag, cls, txt) {
    var n = document.createElement(tag);
    if (cls) n.className = cls;
    if (txt != null) n.textContent = txt;
    return n;
  }

  function add(parent) {
    for (var i = 1; i < arguments.length; i++) {
      if (arguments[i]) parent.appendChild(arguments[i]);
    }
    return parent;
  }

  function mean(a) {
    if (!a || !a.length) return 0;
    var s = 0;
    for (var i = 0; i < a.length; i++) s += a[i];
    return s / a.length;
  }

  function p95(a) {
    if (!a || !a.length) return 0;
    var b = a.slice().sort(function (x, y) { return x - y; });
    var idx = Math.ceil(b.length * 0.95) - 1;
    if (idx < 0) idx = 0;
    if (idx > b.length - 1) idx = b.length - 1;
    return b[idx];
  }

  function maxOf(a) {
    var m = 0;
    for (var i = 0; i < a.length; i++) if (a[i] > m) m = a[i];
    return m;
  }

  function num(v) {
    return (typeof v === 'number' && isFinite(v)) ? v : 0;
  }

  /* 只在值变化时写 textContent，避免无意义的重排/重绘 */
  function setTxt(node, val) {
    if (!node) return;
    var s = String(val);
    if (node.textContent !== s) node.textContent = s;
  }

  /* 统一能力底座：兼容 DaguLab.getCapabilities()/onCapabilities()，缺失或字段不全时平滑回退 */
  function capsInfo(c) {
    if (!c || typeof c !== 'object') return null;
    var gl = c.gl || c.webgl || null;
    var a = c.audio;
    var out = {
      renderer: (gl && (gl.renderer || gl.unmaskedRenderer)) || c.renderer || '',
      vendor: (gl && (gl.vendor || gl.unmaskedVendor)) || c.vendor || '',
      glOk: gl ? (gl.ok !== false) : (typeof c.webgl === 'boolean' ? c.webgl : null),
      audioOk: (a && typeof a === 'object') ? (a.ok !== false) : (typeof a === 'boolean' ? a : null),
      sampleRate: (a && a.sr) || c.sampleRate || 0,
      mic: c.gum !== undefined ? !!c.gum : (c.mic !== undefined ? !!c.mic : null),
      motion: c.motion !== undefined ? !!c.motion : null
    };
    if (!out.renderer && !out.vendor && out.glOk === null && out.audioOk === null &&
        out.mic === null && out.motion === null) return null;
    return out;
  }

  var CAPS_CACHE = null, CAPS_PENDING = null;

  function watchCaps(cb) {
    var D = window.DaguLab;
    if (!D || typeof cb !== 'function') return function () {};
    var offs = [], stopped = false;
    function emit(c) {
      if (stopped) return;
      var info = capsInfo(c);
      if (info) {
        CAPS_CACHE = info;
        try { cb(info); } catch (e) { /* 忽略 */ }
      }
    }
    if (CAPS_CACHE) {
      try { cb(CAPS_CACHE); } catch (e) { /* 忽略 */ }
    }
    if (typeof D.onCapabilities === 'function') {
      try {
        var off = D.onCapabilities(emit);
        if (typeof off === 'function') offs.push(off);
      } catch (e) { /* 忽略 */ }
    }
    // 硬件能力基本静态：全模块共享一次探测结果（异步则共享同一 Promise）
    if (!CAPS_CACHE && typeof D.getCapabilities === 'function') {
      try {
        var r = CAPS_PENDING || D.getCapabilities();
        if (r && typeof r.then === 'function') {
          CAPS_PENDING = r;
          r.then(function (v) { CAPS_PENDING = null; emit(v); }, function () { CAPS_PENDING = null; });
        } else {
          emit(r);
        }
      } catch (e) { /* 忽略 */ }
    }
    return function () {
      stopped = true;
      for (var i = 0; i < offs.length; i++) { try { offs[i](); } catch (e) { /* 忽略 */ } }
      offs = [];
    };
  }

  /* 以 CSS 尺寸 + DPR 适配画布，返回逻辑坐标系 */
  function ctx2d(cv) {
    var dpr = Math.min(2, window.devicePixelRatio || 1);
    var w = Math.round(cv.clientWidth);
    var h = Math.round(cv.clientHeight);
    if (w < 2) w = cv.parentElement ? Math.round(cv.parentElement.clientWidth) - 2 : 320;
    if (w < 2) w = 320;
    if (h < 2) h = 140;
    var pw = Math.round(w * dpr), ph = Math.round(h * dpr);
    if (cv.width !== pw || cv.height !== ph) { cv.width = pw; cv.height = ph; }
    var c = cv.getContext('2d');
    c.setTransform(dpr, 0, 0, dpr, 0, 0);
    return { c: c, w: w, h: h };
  }

  function css() {
    if (document.getElementById(STYLE_ID)) return;
    var s = document.createElement('style');
    s.id = STYLE_ID;
    s.textContent = [
      '.hw{display:flex;flex-direction:column;gap:10px;padding:2px 0 14px;color:#e6eef7;font-family:system-ui,-apple-system,"PingFang SC",sans-serif}',
      '.hw-drv{font-size:11px;letter-spacing:.08em;color:#74839a;text-transform:uppercase}',
      '.hw-title{font-size:12px;font-weight:600;color:#8194ab;letter-spacing:.06em;padding-top:2px}',
      '.hw-hint{font-size:11px;color:#66788f;line-height:1.5}',
      '.hw-metric{display:grid;grid-template-columns:repeat(auto-fit,minmax(92px,1fr));gap:8px}',
      '.hw-kv{background:#0d131b;border:1px solid #1e2937;border-radius:10px;padding:8px 10px;min-width:0}',
      '.hw-kv b{display:block;font-size:10px;font-weight:600;color:#70839b;letter-spacing:.05em;margin-bottom:4px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
      '.hw-kv span{display:block;font-size:16px;font-weight:700;color:#eaf3ff;font-variant-numeric:tabular-nums;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
      '.hw-kv i{display:block;font-style:normal;font-size:10px;color:#5f7288;margin-top:3px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
      '.hw-row{display:flex;flex-wrap:wrap;gap:8px;align-items:center}',
      '.hw-btn{min-height:42px;min-width:42px;padding:0 14px;border-radius:10px;border:1px solid #2b3a4d;background:#18222e;color:#e9f1fb;font-size:13px;font-weight:600;line-height:1;cursor:pointer;-webkit-tap-highlight-color:transparent;transition:background .12s,border-color .12s}',
      '.hw-btn:active{background:#24344a;transform:translateY(1px)}',
      '.hw-btn.on{background:#123b29;border-color:#31a06a;color:#b6ffd8}',
      '.hw-btn.danger{background:#2a1618;border-color:#63303a;color:#ffd9de}',
      '.hw-btn.pri{background:#123a5c;border-color:#2f7fb8;color:#d6efff}',
      '.hw-btn:disabled{opacity:.45;pointer-events:none}',
      '.hw-canvas{display:block;width:100%;background:#070b10;border:1px solid #1b2634;border-radius:10px}',
      '.hw-pad{touch-action:none;overscroll-behavior:none}',
      '.hw-input{width:100%;min-height:52px;padding:8px 14px;border-radius:10px;border:1px solid #2b3a4d;background:#0c1219;color:#f2f8ff;font-size:24px;font-weight:600;letter-spacing:.06em;outline:none}',
      '.hw-input:focus{border-color:#3d8fd0;box-shadow:0 0 0 2px rgba(61,143,208,.22)}',
      '.hw-tbl{width:100%;border-collapse:collapse;font-size:12px;font-family:ui-monospace,SFMono-Regular,Menlo,monospace}',
      '.hw-tbl th{text-align:left;padding:3px 6px;color:#70839b;font-weight:600;border-bottom:1px solid #1e2937}',
      '.hw-tbl td{text-align:left;padding:4px 6px;color:#c9d8ea;border-bottom:1px solid #151f2b;white-space:nowrap;overflow:hidden;max-width:92px;text-overflow:ellipsis}',
      '.hw-bar{height:9px;border-radius:5px;background:#131d28;overflow:hidden;border:1px solid #1e2937}',
      '.hw-bar>i{display:block;height:100%;width:0;background:linear-gradient(90deg,#2f9e63,#7ee2a8);transition:width .08s linear}',
      '.hw-cal{position:fixed;inset:0;z-index:2147483000;background:#000;cursor:pointer;touch-action:none}',
      '.hw-cal-cv{display:block;position:absolute;inset:0;width:100%;height:100%}',
      '.hw-cal-hint{position:absolute;left:50%;bottom:16px;transform:translateX(-50%);font:12px ui-monospace,monospace;color:#fff;opacity:.5;pointer-events:none}',
      '.hw-sl{flex:1;min-width:120px;height:42px;accent-color:#3d8fd0}',
      /* 传感器页：顶栏 / 分区标题 / 宽卡片 / 小按钮 / 折叠区 */
      '.hw-head{display:flex;justify-content:space-between;align-items:center;gap:8px}',
      '.hw-sub{font-size:11px;color:#7488a1;letter-spacing:.05em;padding-top:4px}',
      '.hw-kv.wide{grid-column:span 2}',
      '.hw-btn.sm{min-height:34px;padding:0 12px;font-size:12px}',
      '.hw-fold{border:1px solid #1b2634;border-radius:10px;padding:8px 10px;background:#0a0f16}',
      '.hw-fold>summary{cursor:pointer;font-size:12px;font-weight:600;color:#7e92aa;list-style:none;user-select:none}',
      '.hw-fold>summary::-webkit-details-marker{display:none}',
      '.hw-fold[open]>summary{margin-bottom:10px;color:#b8cbe0}'
    ].join('\n');
    document.head.appendChild(s);
  }

  /* 二次确认 DaguLab 就绪后注册，容错 app.js 的加载顺序 */
  var MODULES = [];

  /* =========================================================
   * 1) GPU & 显示
   * ========================================================= */
  var gpu = {
    id: 'gpu',
    name: 'GPU & 显示',
    icon: '🖥️',
    driver: '',
    order: 4,

    mount: function (box) {
      css();
      var self = this;

      var raf = 0, lastT = 0, ivs = [], lastTick = 0, fpsVal = 0;
      var gl2 = null, prog = null, vao = null, count = 256, glT0 = 0, fbo = null, marked = false;
      var uT = null, uAspect = null, uRes = null;
      var cal = null, calKey = null, glFailLogged = false;
      var dispHz = 60, targetMs = 1000 / 60, dpuLive = false;
      var teleOff = null, hwOff = null, capsOff = null, capsLogged = false;
      var fencesPrev = null, fenceT = 0, fenceRate = 0, fenceBase = null;

      var root = el('div', 'hw');

      var grid = el('div', 'hw-metric');
      function kv(label, withSub) {
        var k = el('div', 'hw-kv');
        add(k, el('b', null, label));
        var v = el('span', null, '—');
        add(k, v);
        var sub = null;
        if (withSub) { sub = el('i', null, '--'); add(k, sub); }
        add(grid, k);
        return withSub ? { v: v, s: sub } : v;
      }
      var vFps = kv('FPS'), vMean = kv('均值 ms'), vP95 = kv('P95 ms'), vJit = kv('抖动 ms');
      var kvFreq = kv('GPU 频点', true), kvFence = kv('GPU Fence', true), kvDpu = kv('DPU 参考', true);
      add(root, grid);

      var fcv = el('canvas', 'hw-canvas');
      fcv.style.height = '140px';
      add(root, fcv);
      var graphHint = el('div', 'hw-hint', '帧间隔波形 · 默认 60Hz 目标 16.7ms');
      add(root, graphHint);

      var glHead = el('div', 'hw-row');
      add(glHead, el('div', 'hw-title', 'WebGL2 压测'));
      var levelBtns = {};
      [['轻', 64], ['中', 256], ['重', 1024]].forEach(function (pair, i) {
        var b = el('button', 'hw-btn' + (i === 1 ? ' on' : ''), pair[0]);
        b.onclick = function () {
          count = pair[1];
          Object.keys(levelBtns).forEach(function (k) { levelBtns[k].classList.toggle('on', +k === pair[1]); });
          log('gpu', '压力档位 ' + pair[0] + ' · ' + pair[1] + ' 实例', 'info');
        };
        levelBtns[pair[1]] = b;
        add(glHead, b);
      });
      add(root, glHead);

      var glcv = el('canvas', 'hw-canvas');
      glcv.style.height = '240px';
      add(root, glcv);

      /* WebGL2 上下文丢失/恢复：一律不抛异常、不阻断 onShow；
         VSYNC 测帧、显示校准彩条、hw.gpu 遥测都走 2D/CPU 路径，照常工作。 */
      glcv.addEventListener('webglcontextlost', function (ev) {
        if (ev && ev.preventDefault) ev.preventDefault();
        glDown('上下文丢失');
      }, false);
      glcv.addEventListener('webglcontextrestored', function () {
        log('gpu', 'WebGL2 上下文恢复 · 重建资源', 'info');
        glFailLogged = false;
        initGL();
      }, false);

      var vrow = el('div', 'hw-row');
      var vbtn = el('button', 'hw-btn', '验色 readPixels');
      var glInfo = el('span', 'hw-hint', '');
      add(vrow, vbtn, glInfo);
      add(root, vrow);

      add(root, el('div', 'hw-title', '显示校准'));
      var calRow = el('div', 'hw-row');
      [['彩条', 'bars'], ['红', 'red'], ['绿', 'green'], ['蓝', 'blue'], ['白', 'white'], ['黑', 'black'], ['灰阶', 'gray'], ['棋盘格', 'checker']].forEach(function (pair) {
        var b = el('button', 'hw-btn', pair[0]);
        b.onclick = function () { openCal(pair[1]); };
        add(calRow, b);
      });
      add(root, calRow);
      add(box, root);

      /* ---- WebGL2 ---- */

      /* 优雅降级：丢掉 GL 句柄，只留 2D/CPU 能力；永不把 null 传给 WebGL API */
      function glDown(reason) {
        gl2 = null;
        prog = null;
        vao = null;
        fbo = null;
        if (glInfo) glInfo.textContent = 'WebGL2 已降级 · ' + reason;
        log('gpu', 'WebGL2 降级 · ' + reason + '（VSYNC / 彩条 / 遥测继续）', 'warn');
      }

      function shader(type, src) {
        if (!gl2 || (typeof gl2.isContextLost === 'function' && gl2.isContextLost())) return null;
        var g = gl2;
        var s = null;
        try { s = g.createShader(type); } catch (e) { s = null; }
        if (!s) {
          var nm = type === g.VERTEX_SHADER ? 'vertex' : 'fragment';
          log('gpu', 'createShader 返回空（' + nm + '）· 不再调用 shaderSource(null)', 'err');
          glDown('createShader 失败(' + nm + ')');
          return null;
        }
        g.shaderSource(s, src);
        g.compileShader(s);
        if (!g.getShaderParameter(s, g.COMPILE_STATUS)) {
          log('gpu', 'shader 编译失败: ' + g.getShaderInfoLog(s), 'err');
          g.deleteShader(s);
          return null;
        }
        return s;
      }

      function initGL() {
        if (gl2) return true;
        var c;
        try {
          c = glcv.getContext('webgl2', {
            antialias: false, alpha: false, depth: false, stencil: false,
            preserveDrawingBuffer: false, powerPreference: 'high-performance'
          });
        } catch (e) { c = null; }
        if (!c) {
          if (!glFailLogged) {
            glFailLogged = true;
            log('gpu', 'WebGL2 不可用 · 仅 VSYNC 测帧 / 彩条 / 遥测', 'warn');
          }
          glInfo.textContent = 'WebGL2 不可用 · VSYNC / 彩条 / 遥测照常';
          return false;
        }
        gl2 = c;

        var vsSrc = [
          '#version 300 es',
          'in vec2 a_pos;',
          'in vec3 a_inst;',
          'uniform float u_t;',
          'uniform float u_aspect;',
          'out vec3 v_c;',
          'void main(){',
          '  float ang = u_t*0.8 + a_inst.z*6.28318;',
          '  float sc = 0.5 + 0.5*sin(u_t*1.3 + a_inst.z*3.14159);',
          '  mat2 R = mat2(cos(ang), -sin(ang), sin(ang), cos(ang));',
          '  vec2 p = R * (a_pos * (0.045 + 0.075*sc));',
          '  vec2 orb = vec2(cos(u_t*0.9 + a_inst.z*6.28318), sin(u_t*1.15 + a_inst.z*6.28318)) * 0.5;',
          '  p += a_inst.xy + orb;',
          '  p.x /= max(u_aspect, 0.0001);',
          '  gl_Position = vec4(p, 0.0, 1.0);',
          '  v_c = vec3(0.5+0.5*sin(u_t*2.0 + a_inst.z*6.28318),',
          '             0.5+0.5*sin(u_t*2.3 + a_inst.z*6.28318 + 2.1),',
          '             0.5+0.5*sin(u_t*2.7 + a_inst.z*6.28318 + 4.2));',
          '}'
        ].join('\n');

        var fsSrc = [
          '#version 300 es',
          'precision mediump float;',
          'in vec3 v_c;',
          'uniform vec2 u_res;',
          'out vec4 outColor;',
          'void main(){',
          '  vec2 uv = gl_FragCoord.xy / max(u_res, vec2(1.0));',
          '  vec3 g = mix(v_c, vec3(uv.x*0.85, uv.y*0.6, 1.0-uv.x*0.8), 0.35);',
          '  outColor = vec4(g, 1.0);',
          '}'
        ].join('\n');

        var ps = shader(gl2.VERTEX_SHADER, vsSrc);
        var fss = shader(gl2.FRAGMENT_SHADER, fsSrc);
        if (!ps || !fss) { glDown('shader 编译失败'); return false; }

        prog = gl2.createProgram();
        if (!prog) { glDown('createProgram 返回空'); return false; }
        gl2.attachShader(prog, ps);
        gl2.attachShader(prog, fss);
        gl2.linkProgram(prog);
        if (!gl2.getProgramParameter(prog, gl2.LINK_STATUS)) {
          log('gpu', 'program link 失败: ' + gl2.getProgramInfoLog(prog), 'err');
          glDown('program link 失败');
          return false;
        }
        gl2.deleteShader(ps);
        gl2.deleteShader(fss);

        uT = gl2.getUniformLocation(prog, 'u_t');
        uAspect = gl2.getUniformLocation(prog, 'u_aspect');
        uRes = gl2.getUniformLocation(prog, 'u_res');
        var aPos = gl2.getAttribLocation(prog, 'a_pos');
        var aInst = gl2.getAttribLocation(prog, 'a_inst');

        vao = gl2.createVertexArray();
        gl2.bindVertexArray(vao);

        var qb = gl2.createBuffer();
        gl2.bindBuffer(gl2.ARRAY_BUFFER, qb);
        gl2.bufferData(gl2.ARRAY_BUFFER, new Float32Array([-0.5, -0.5, 0.5, -0.5, 0.0, 0.58]), gl2.STATIC_DRAW);
        gl2.enableVertexAttribArray(aPos);
        gl2.vertexAttribPointer(aPos, 2, gl2.FLOAT, false, 0, 0);

        var inst = new Float32Array(1024 * 3);
        for (var i = 0; i < 1024; i++) {
          var ang = Math.random() * Math.PI * 2;
          var r = Math.sqrt(Math.random()) * 0.82;
          inst[i * 3] = Math.cos(ang) * r;
          inst[i * 3 + 1] = Math.sin(ang) * r * 0.55;
          inst[i * 3 + 2] = Math.random();
        }
        var ib = gl2.createBuffer();
        gl2.bindBuffer(gl2.ARRAY_BUFFER, ib);
        gl2.bufferData(gl2.ARRAY_BUFFER, inst, gl2.STATIC_DRAW);
        gl2.enableVertexAttribArray(aInst);
        gl2.vertexAttribPointer(aInst, 3, gl2.FLOAT, false, 0, 0);
        gl2.vertexAttribDivisor(aInst, 1);
        gl2.bindVertexArray(null);

        var tex = gl2.createTexture();
        gl2.bindTexture(gl2.TEXTURE_2D, tex);
        gl2.texImage2D(gl2.TEXTURE_2D, 0, gl2.RGBA8, 64, 64, 0, gl2.RGBA, gl2.UNSIGNED_BYTE, null);
        gl2.texParameteri(gl2.TEXTURE_2D, gl2.TEXTURE_MIN_FILTER, gl2.LINEAR);
        gl2.texParameteri(gl2.TEXTURE_2D, gl2.TEXTURE_MAG_FILTER, gl2.LINEAR);
        fbo = gl2.createFramebuffer();
        gl2.bindFramebuffer(gl2.FRAMEBUFFER, fbo);
        gl2.framebufferTexture2D(gl2.FRAMEBUFFER, gl2.COLOR_ATTACHMENT0, gl2.TEXTURE_2D, tex, 0);
        var fboOk = gl2.checkFramebufferStatus(gl2.FRAMEBUFFER) === gl2.FRAMEBUFFER_COMPLETE;
        gl2.bindFramebuffer(gl2.FRAMEBUFFER, null);
        if (!fboOk) log('gpu', 'FBO 不完整，readPixels 校验可能失败', 'warn');

        var ext = gl2.getExtension('WEBGL_debug_renderer_info');
        var renderer = ext ? gl2.getParameter(ext.UNMASKED_RENDERER_WEBGL) : gl2.getParameter(gl2.RENDERER);
        var vendor = ext ? gl2.getParameter(ext.UNMASKED_VENDOR_WEBGL) : gl2.getParameter(gl2.VENDOR);
        var rs = String(renderer || '?'), vs = String(vendor || '?');
        glInfo.textContent = rs.length > 34 ? rs.slice(0, 34) + '…' : rs;
        glInfo.title = rs + ' / ' + vs;
        log('gpu', 'WebGL2 OK · ' + rs + ' · ' + vs, 'pass');
        glT0 = performance.now();
        return true;
      }

      function renderGL(t) {
        if (!gl2 || !prog || (typeof gl2.isContextLost === 'function' && gl2.isContextLost())) return;
        var dpr = Math.min(2, window.devicePixelRatio || 1);
        var w = Math.round(glcv.clientWidth * dpr);
        var h = Math.round(glcv.clientHeight * dpr);
        if (w > 0 && h > 0 && (glcv.width !== w || glcv.height !== h)) {
          glcv.width = w;
          glcv.height = h;
        }
        if (!glcv.width) return;
        gl2.viewport(0, 0, glcv.width, glcv.height);
        gl2.clearColor(0.02, 0.03, 0.05, 1);
        gl2.clear(gl2.COLOR_BUFFER_BIT);
        gl2.useProgram(prog);
        gl2.uniform1f(uT, (t - glT0) * 0.001);
        gl2.uniform1f(uAspect, glcv.width / Math.max(1, glcv.height));
        gl2.uniform2f(uRes, glcv.width, glcv.height);
        gl2.bindVertexArray(vao);
        gl2.drawArraysInstanced(gl2.TRIANGLES, 0, 3, count);
        gl2.bindVertexArray(null);
      }

      function verify() {
        if (!initGL() || !gl2 || !prog) return;
        var px = new Uint8Array(4);
        var checks = [
          { name: 'R', col: [255, 0, 0], ok: function (p) { return p[0] > 200 && p[1] < 60 && p[2] < 60; } },
          { name: 'G', col: [0, 255, 0], ok: function (p) { return p[1] > 200 && p[0] < 60 && p[2] < 60; } },
          { name: 'B', col: [0, 0, 255], ok: function (p) { return p[2] > 200 && p[0] < 60 && p[1] < 60; } }
        ];
        var detail = [];
        var all = true;
        gl2.bindFramebuffer(gl2.FRAMEBUFFER, fbo);
        gl2.viewport(0, 0, 64, 64);
        for (var i = 0; i < checks.length; i++) {
          var ck = checks[i];
          gl2.clearColor(ck.col[0] / 255, ck.col[1] / 255, ck.col[2] / 255, 1);
          gl2.clear(gl2.COLOR_BUFFER_BIT);
          gl2.readPixels(32, 32, 1, 1, gl2.RGBA, gl2.UNSIGNED_BYTE, px);
          var ok = ck.ok(px);
          all = all && ok;
          detail.push(ck.name + ':' + px[0] + ',' + px[1] + ',' + px[2] + (ok ? '✓' : '✗'));
        }
        var glerr = gl2.getError();
        gl2.bindFramebuffer(gl2.FRAMEBUFFER, null);
        var msg = 'readPixels ' + detail.join(' | ') + (glerr ? ' · GLERR ' + glerr : '');
        log('gpu', msg, (all && !glerr) ? 'pass' : 'err');
        glInfo.textContent = all ? '验色 OK · 无通道翻转' : '验色失败';
        // 通过时保持规定的 "<fps> fps · WebGL2 OK" 摘要
        var sum = all ? (fpsVal > 0 ? fpsVal.toFixed(0) + ' fps · WebGL2 OK' : 'readPixels 通道 OK') : 'readPixels 异常';
        setStatus('gpu', (all && !glerr) ? 'pass' : 'fail', sum);
      }

      function barColor(dt) {
        // 阈值跟随 DPU 实况：60Hz→16.7ms，120Hz→8.3ms，不再写死
        if (dt <= targetMs * 1.12) return '#7ee2a8';
        if (dt <= targetMs * 1.45) return '#5bc0eb';
        if (dt <= targetMs * 2.0) return '#ffd166';
        return '#ff6b6b';
      }

      function drawGraph() {
        var g = ctx2d(fcv);
        var c = g.c, w = g.w, h = g.h;
        c.fillStyle = '#070b10';
        c.fillRect(0, 0, w, h);
        var n = ivs.length;
        var maxMs = n ? Math.max(targetMs * 2.4, maxOf(ivs) * 1.15) : Math.max(40, targetMs * 2.4);
        function yOf(ms) { return h - (ms / maxMs) * (h - 6) - 3; }

        if (targetMs <= maxMs) {
          c.strokeStyle = dpuLive ? 'rgba(126,226,168,.45)' : 'rgba(120,160,200,.28)';
          c.setLineDash([3, 3]);
          c.beginPath();
          c.moveTo(0, yOf(targetMs));
          c.lineTo(w, yOf(targetMs));
          c.stroke();
          c.setLineDash([]);
          c.fillStyle = dpuLive ? 'rgba(150,235,190,.85)' : 'rgba(150,180,210,.7)';
          c.font = '10px ui-monospace,monospace';
          c.fillText((dpuLive ? '' : '默认 ') + targetMs.toFixed(1) + 'ms / ' + dispHz + 'Hz', 4, yOf(targetMs) - 2);
        }

        if (!n) {
          c.fillStyle = '#4a5a6e';
          c.font = '12px ui-monospace,monospace';
          c.fillText('等待帧…', 8, h / 2);
          return;
        }
        var bw = w / n;
        for (var i = 0; i < n; i++) {
          var dt = ivs[i];
          var bh = Math.max(1, (dt / maxMs) * (h - 6));
          c.fillStyle = barColor(dt);
          c.fillRect(i * bw, h - bh, Math.max(1, bw - 0.6), bh);
        }
      }

      function updateMetrics() {
        if (ivs.length < 3) return;
        var m = mean(ivs), p = p95(ivs), mx = maxOf(ivs);
        fpsVal = 1000 / m;
        setTxt(vFps, fpsVal.toFixed(0));
        setTxt(vMean, m.toFixed(2));
        setTxt(vP95, p.toFixed(2));
        setTxt(vJit, Math.max(0, mx - m).toFixed(2));
        if (gl2 && !marked && ivs.length >= 40) {
          marked = true;
          setStatus('gpu', 'pass', fpsVal.toFixed(0) + ' fps · WebGL2 OK');
          log('gpu', 'VSYNC ≈ ' + fpsVal.toFixed(1) + ' fps · 均值 ' + m.toFixed(2) + 'ms · P95 ' + p.toFixed(2) +
            'ms · 目标 ' + dispHz + 'Hz/' + targetMs.toFixed(1) + 'ms' + (dpuLive ? ' (DPU)' : ' (默认)'), 'pass');
        }
      }

      function loop(t) {
        raf = requestAnimationFrame(loop);
        var dt = lastT ? t - lastT : 0;
        lastT = t;
        if (dt > 0 && dt < 500) {
          ivs.push(dt);
          if (ivs.length > 180) ivs.shift();
        }
        if (gl2) {
          try { renderGL(t); } catch (e) { glDown('render 异常 ' + (e && e.message || e)); }
        }
        // 文本数值与柱状图统一 250ms 刷新：显著减少 DOM 写入/重排，测量更贴近真实硬件
        if (t - lastTick >= 250) {
          lastTick = t;
          drawGraph();
          updateMetrics();
        }
      }

      /* ---- 显示校准 ---- */

      function exitFs() {
        try {
          if (document.fullscreenElement && document.exitFullscreen) {
            var p = document.exitFullscreen();
            if (p && p.catch) p.catch(function () {});
          } else if (document.webkitFullscreenElement && document.webkitExitFullscreen) {
            document.webkitExitFullscreen();
          }
        } catch (e) { /* 忽略 */ }
      }

      function closeCal() {
        if (calKey) { document.removeEventListener('keydown', calKey); calKey = null; }
        if (cal) {
          var o = cal;
          cal = null;
          if (document.fullscreenElement === o && document.exitFullscreen) {
            try {
              var p = document.exitFullscreen();
              if (p && p.catch) p.catch(function () {});
            } catch (e) { /* 忽略 */ }
          }
          if (o.parentNode) o.parentNode.removeChild(o);
        }
      }

      function paintCal(c, w, h, kind) {
        if (kind === 'red' || kind === 'green' || kind === 'blue' || kind === 'white' || kind === 'black') {
          c.fillStyle = { red: '#ff0000', green: '#00ff00', blue: '#0000ff', white: '#ffffff', black: '#000000' }[kind];
          c.fillRect(0, 0, w, h);
          return;
        }
        if (kind === 'bars') {
          var top = ['#ffffff', '#ffff00', '#00ffff', '#00ff00', '#ff00ff', '#ff0000', '#0000ff'];
          var bot = ['#0000ff', '#000000', '#ff00ff', '#000000', '#00ffff', '#000000', '#ffffff'];
          var bw = w / 7, mid = Math.round(h * 0.72);
          for (var i = 0; i < 7; i++) {
            c.fillStyle = top[i];
            c.fillRect(Math.floor(i * bw), 0, Math.ceil(bw) + 1, mid);
            c.fillStyle = bot[i];
            c.fillRect(Math.floor(i * bw), mid, Math.ceil(bw) + 1, h - mid);
          }
          return;
        }
        if (kind === 'gray') {
          var steps = 16;
          for (var s = 0; s < steps; s++) {
            var gv = Math.round(s * 255 / (steps - 1));
            c.fillStyle = 'rgb(' + gv + ',' + gv + ',' + gv + ')';
            c.fillRect(Math.floor(w * s / steps), 0, Math.ceil(w / steps) + 1, h);
          }
          return;
        }
        if (kind === 'checker') {
          var cell = Math.max(12, Math.round(Math.min(w, h) / 24));
          for (var y = 0; y < h; y += cell) {
            for (var x = 0; x < w; x += cell) {
              var on = (((x / cell) | 0) + ((y / cell) | 0)) % 2 === 0;
              c.fillStyle = on ? '#ffffff' : '#000000';
              c.fillRect(x, y, cell, cell);
            }
          }
        }
      }

      function openCal(kind) {
        closeCal();
        var ov = el('div', 'hw-cal');
        var cv = el('canvas', 'hw-cal-cv');
        var hint = el('div', 'hw-cal-hint', '点击退出');
        add(ov, cv, hint);
        document.body.appendChild(ov);
        cal = ov;

        var w = Math.max(1, window.innerWidth);
        var h = Math.max(1, window.innerHeight);
        var dpr = Math.min(2, window.devicePixelRatio || 1);
        cv.width = Math.round(w * dpr);
        cv.height = Math.round(h * dpr);
        var c = cv.getContext('2d');
        c.setTransform(dpr, 0, 0, dpr, 0, 0);
        paintCal(c, w, h, kind);

        ov.addEventListener('pointerdown', function (e) {
          if (e && e.preventDefault) e.preventDefault();
          closeCal();
        });
        calKey = function (e) { if (e.key === 'Escape') closeCal(); };
        document.addEventListener('keydown', calKey);

        if (ov.requestFullscreen) {
          try {
            var p = ov.requestFullscreen();
            if (p && p.catch) p.catch(function () {});
          } catch (e) { /* 忽略 */ }
        }
        log('gpu', '校准图 · ' + kind, 'info');
      }

      /* ---- 内核遥测（本机节点 127.0.0.1:8766）---- */

      function teleReset() {
        dpuLive = false;
        dispHz = 60;
        targetMs = 1000 / 60;
        fencesPrev = null;
        fenceT = 0;
        fenceRate = 0;
        fenceBase = null;
        setTxt(kvFreq.v, '--');
        setTxt(kvFreq.s, '离线');
        setTxt(kvFence.v, '--');
        setTxt(kvFence.s, '离线');
        setTxt(kvDpu.v, '60 Hz');
        setTxt(kvDpu.s, '默认参考');
        setTxt(graphHint, '帧间隔波形 · 默认 60Hz 目标 16.7ms');
      }

      /* 本机 GPU 遥测：HwStore 脏检查派发（无变化不回调、页面不可见时无采集） */
      function onGpuHw(g) {
        if (!g) {
          setTxt(kvFreq.v, '--');
          setTxt(kvFreq.s, '离线');
          setTxt(kvFence.v, '--');
          setTxt(kvFence.s, '离线');
          fencesPrev = null; fenceT = 0; fenceRate = 0; fenceBase = null;
          return;
        }
        var now = performance.now();
        var mhz = num(g.mhz);
        var gOn = g.active === 1 || g.active === true;
        setTxt(kvFreq.v, mhz > 0 ? mhz + ' MHz' : '--');
        setTxt(kvFreq.s, (g.active == null ? '--' : (gOn ? 'ON' : 'OFF')) +
          ' · err:' + (g.errs == null ? '--' : num(g.errs)));
        if (g.model) kvFreq.v.title = String(g.model);

        var f = (typeof g.fences === 'number' && isFinite(g.fences)) ? g.fences : null;
        if (f != null) {
          if (fencesPrev != null && f >= fencesPrev && now > fenceT) {
            fenceRate = (f - fencesPrev) / ((now - fenceT) / 1000);
          }
          if (fenceBase == null || (fencesPrev != null && f < fencesPrev)) fenceBase = f;
          fencesPrev = f;
          fenceT = now;
          setTxt(kvFence.v, fenceRate > 0 ? '+' + Math.round(fenceRate) + '/s' : '--');
          setTxt(kvFence.s, 'Σ +' + Math.max(0, f - fenceBase));
        } else {
          setTxt(kvFence.v, '--');
          setTxt(kvFence.s, '需开启 gpu 详尽掩码');
        }
      }

      function onDispHw(d) {
        var hz = d ? num(d.hz) : 0;
        if (hz > 0) {
          dispHz = hz;
          targetMs = 1000 / hz;
          dpuLive = true;
          setTxt(kvDpu.v, hz + ' Hz');
          setTxt(kvDpu.s, targetMs.toFixed(1) + ' ms 目标');
          setTxt(graphHint, '帧间隔波形 · 目标 ' + targetMs.toFixed(1) + 'ms (' + hz + 'Hz)');
        } else {
          dpuLive = false;
          dispHz = 60;
          targetMs = 1000 / 60;
          setTxt(kvDpu.v, '60 Hz');
          setTxt(kvDpu.s, '默认参考');
          setTxt(graphHint, '帧间隔波形 · 默认 60Hz 目标 16.7ms');
        }
      }

      function applyCaps(info) {
        if (!info) return;
        if (info.glOk === false) {
          if (!capsLogged) { capsLogged = true; log('gpu', '能力矩阵 · WebGL2 不可用', 'warn'); }
          return;
        }
        if (info.renderer && !capsLogged) {
          capsLogged = true;
          var rs = String(info.renderer);
          if (!glInfo.textContent) {
            glInfo.textContent = rs.length > 34 ? rs.slice(0, 34) + '…' : rs;
            glInfo.title = rs + (info.vendor ? ' / ' + info.vendor : '');
          }
          log('gpu', '能力矩阵 · WebGL2 ' + rs, 'info');
        }
      }

      vbtn.onclick = verify;

      self._start = function () {
        if (raf) return;
        ivs = [];
        lastT = 0;
        lastTick = 0;
        marked = false;
        initGL();
        if (!capsOff) capsOff = watchCaps(applyCaps);
        if (!teleOff && window.DaguLab && typeof window.DaguLab.onHw === 'function') {
          try { teleOff = window.DaguLab.onHw('disp', onDispHw); } catch (e) { teleOff = null; }
        }
        if (!hwOff && window.DaguLab && typeof window.DaguLab.onHw === 'function') {
          try { hwOff = window.DaguLab.onHw('gpu', onGpuHw); } catch (e) { hwOff = null; }
        }
        setStatus('gpu', 'running', '测量中…');
        log('gpu', '开始 VSYNC / rAF 帧率采集', 'info');
        raf = requestAnimationFrame(loop);
      };
      self._stop = function () {
        if (raf) { cancelAnimationFrame(raf); raf = 0; }
        if (teleOff) { try { teleOff(); } catch (e) { /* 忽略 */ } teleOff = null; }
        if (hwOff) { try { hwOff(); } catch (e) { /* 忽略 */ } hwOff = null; }
        if (capsOff) { try { capsOff(); } catch (e) { /* 忽略 */ } capsOff = null; }
        teleReset();
        lastT = 0;
        closeCal();
        exitFs();
      };
    },

    onShow: function () { if (this._start) this._start(); },
    onHide: function () { if (this._stop) this._stop(); }
  };

  /* =========================================================
   * 2) 音频双工
   * ========================================================= */
  var audio = {
    id: 'audio',
    name: '音频双工',
    icon: '🔊',
    driver: '',
    order: 5,

    mount: function (box) {
      css();
      var self = this;

      var ctx = null, master = null, vol = 0.25, tones = [];
      var raf = 0, analyser = null, micStream = null, micSrc = null;
      var rec = null, chunks = [], recTimer = 0, recStart = 0;
      var blobURL = null, audioEl = null, micOnly = false, buf = null, lastMicDraw = 0, panWarned = false;
      var capsOff = null, capsLogged = false, lastLevelAt = 0;

      var root = el('div', 'hw');

      var grid = el('div', 'hw-metric');
      function kv(label) {
        var k = el('div', 'hw-kv');
        add(k, el('b', null, label));
        var v = el('span', null, '—');
        add(k, v);
        add(grid, k);
        return v;
      }
      var vOut = kv('输出'), vLvl = kv('电平 dBFS'), vRec = kv('录音'), vVol = kv('音量');
      add(root, grid);

      add(root, el('div', 'hw-title', '扬声器'));
      var toneRow = el('div', 'hw-row');
      [['left', '左声道 440Hz'], ['right', '右声道 880Hz'], ['both', '双声道 1kHz'], ['sweep', '扫频 200→4kHz']].forEach(function (pair) {
        var b = el('button', 'hw-btn', pair[1]);
        b.onclick = function () { playTone(pair[0]); };
        add(toneRow, b);
      });
      var stopBtn = el('button', 'hw-btn danger', '停止');
      stopBtn.onclick = function () { stopTones(); log('audio', '已停止输出', 'info'); };
      add(toneRow, stopBtn);
      add(root, toneRow);

      var vrow = el('div', 'hw-row');
      var sl = el('input');
      sl.type = 'range';
      sl.className = 'hw-sl';
      sl.min = '0';
      sl.max = '50';
      sl.step = '1';
      sl.value = '25';
      sl.setAttribute('aria-label', '音量');
      var slv = el('span', 'hw-hint', '25%');
      sl.oninput = function () {
        vol = Math.min(0.5, Math.max(0, (+sl.value) / 100));
        if (master) master.gain.value = vol;
        slv.textContent = sl.value + '%';
        vVol.textContent = sl.value + '%';
      };
      add(vrow, el('span', 'hw-hint', '音量'), sl, slv);
      add(root, vrow);

      add(root, el('div', 'hw-title', '麦克风 · 回环'));
      var micRow = el('div', 'hw-row');
      var micBtn = el('button', 'hw-btn pri', '开始录音 (5s)');
      add(micRow, micBtn);
      add(root, micRow);

      var mcv = el('canvas', 'hw-canvas');
      mcv.style.height = '100px';
      add(root, mcv);

      var barWrap = el('div', 'hw-bar');
      var barFill = el('i');
      barWrap.appendChild(barFill);
      add(root, barWrap);

      var audioHost = el('div');
      add(root, audioHost);
      var noteEl = el('div', 'hw-hint', '');
      add(root, noteEl);
      add(box, root);

      function note(msg) { noteEl.textContent = msg || ''; }

      function ac() {
        if (!ctx) {
          var C = window.AudioContext || window.webkitAudioContext;
          if (!C) { log('audio', '无 Web Audio API', 'err'); return null; }
          try { ctx = new C(); } catch (e) { log('audio', 'AudioContext 创建失败: ' + e.message, 'err'); return null; }
        }
        if (ctx.state === 'suspended') { ctx.resume().catch(function () {}); }
        return ctx;
      }

      function ensureMaster(a) {
        if (!master) {
          master = a.createGain();
          master.gain.value = vol;
          master.connect(a.destination);
        }
        return master;
      }

      function stopTones() {
        tones.forEach(function (t) {
          try { t.osc.stop(); } catch (e) { /* 忽略 */ }
          try { t.osc.disconnect(); } catch (e) { /* 忽略 */ }
          try { t.g.disconnect(); } catch (e) { /* 忽略 */ }
          if (t.pan) { try { t.pan.disconnect(); } catch (e) { /* 忽略 */ } }
        });
        tones = [];
        vOut.textContent = '—';
      }

      function playTone(kind) {
        var a = ac();
        if (!a) return;
        var dest = ensureMaster(a);
        stopTones();

        var osc = a.createOscillator();
        osc.type = 'sine';
        var g = a.createGain();
        g.gain.setValueAtTime(0.0001, a.currentTime);
        var pan = null, label = '', freq = 0;

        if (kind === 'left' || kind === 'right') {
          freq = kind === 'left' ? 440 : 880;
          osc.frequency.value = freq;
          if (typeof a.createStereoPanner === 'function') {
            pan = a.createStereoPanner();
            pan.pan.value = kind === 'left' ? -1 : 1;
            g.connect(pan);
            pan.connect(dest);
          } else {
            if (!panWarned) { log('audio', '无 StereoPanner，左右声道不可分离', 'warn'); panWarned = true; }
            g.connect(dest);
          }
          label = (kind === 'left' ? '左' : '右') + ' ' + freq + 'Hz';
        } else if (kind === 'both') {
          freq = 1000;
          osc.frequency.value = freq;
          g.connect(dest);
          label = '双声道 1kHz';
        } else {
          freq = 200;
          osc.frequency.setValueAtTime(200, a.currentTime);
          osc.frequency.exponentialRampToValueAtTime(4000, a.currentTime + 3);
          g.connect(dest);
          label = '扫频 200→4kHz';
        }

        g.gain.linearRampToValueAtTime(vol, a.currentTime + 0.03);
        osc.connect(g);
        osc.start();
        if (kind === 'sweep') osc.stop(a.currentTime + 3.2);

        tones.push({ osc: osc, g: g, pan: pan, label: label });
        vOut.textContent = label;
        vVol.textContent = Math.round(vol * 100) + '%';
        setStatus('audio', 'pass', label + ' 输出');
        log('audio', '播放 ' + label + ' @' + Math.round(vol * 100) + '%', 'pass');
      }

      function pickMime() {
        if (typeof window.MediaRecorder === 'undefined') return '';
        /* Android Chrome 无 audio/mp4 录制能力 → 优先 WebM/Opus；iOS Safari 优先 MP4 */
        var ua = (typeof navigator !== 'undefined' && navigator.userAgent) || '';
        var list = /Android/i.test(ua)
          ? ['audio/webm;codecs=opus', 'audio/webm', 'audio/mp4', 'audio/ogg;codecs=opus', 'audio/ogg']
          : ['audio/mp4', 'audio/webm;codecs=opus', 'audio/webm', 'audio/ogg;codecs=opus', 'audio/ogg'];
        for (var i = 0; i < list.length; i++) {
          try { if (MediaRecorder.isTypeSupported(list[i])) return list[i]; } catch (e) { /* 忽略 */ }
        }
        return '';
      }

      function stopMic() {
        if (micSrc) { try { micSrc.disconnect(); } catch (e) { /* 忽略 */ } micSrc = null; }
        if (micStream) {
          micStream.getTracks().forEach(function (t) { try { t.stop(); } catch (e) { /* 忽略 */ } });
          micStream = null;
        }
        analyser = null;
      }

      function cleanupMic() {
        if (raf) { cancelAnimationFrame(raf); raf = 0; }
        stopMic();
        rec = null;
        micOnly = false;
        micBtn.textContent = '开始录音 (5s)';
        barFill.style.width = '0%';
      }

      function onRecStop() {
        if (recTimer) { clearTimeout(recTimer); recTimer = 0; }
        var secs = Math.max(0.1, (performance.now() - recStart) / 1000);
        var type = (rec && rec.mimeType) || 'audio/webm';
        var size = 0;
        for (var i = 0; i < chunks.length; i++) size += chunks[i].size;
        var blob;
        try { blob = new Blob(chunks, { type: type }); } catch (e) { blob = new Blob(chunks); }
        chunks = [];
        if (blobURL) { try { URL.revokeObjectURL(blobURL); } catch (e) { /* 忽略 */ } }
        blobURL = URL.createObjectURL(blob);
        if (!audioEl) {
          audioEl = document.createElement('audio');
          audioEl.controls = true;
          audioEl.style.width = '100%';
          audioEl.style.marginTop = '6px';
          audioHost.appendChild(audioEl);
        }
        audioEl.src = blobURL;
        cleanupMic();
        vRec.textContent = secs.toFixed(1) + 's';
        var kbs = (size / 1024).toFixed(0);
        note('回放就绪 · ' + secs.toFixed(1) + 's · ' + kbs + ' KB · ' + type);
        log('audio', '录音完成 · ' + secs.toFixed(1) + 's · ' + kbs + ' KB · ' + type, 'pass');
        setStatus('audio', 'pass', secs.toFixed(1) + 's 录音 · ' + kbs + ' KB');
      }

      function stopRec() {
        if (recTimer) { clearTimeout(recTimer); recTimer = 0; }
        if (rec) {
          try {
            if (rec.state !== 'inactive') { rec.stop(); }
            else { cleanupMic(); }
          } catch (e) { cleanupMic(); }
          return;
        }
        cleanupMic();
      }

      function drawMic() {
        if (!analyser) { raf = 0; return; }
        raf = requestAnimationFrame(drawMic);
        var now = performance.now();
        if (now - lastMicDraw < 33) return;
        lastMicDraw = now;
        var g = ctx2d(mcv);
        var c = g.c, w = g.w, h = g.h;
        if (w < 2 || h < 2) return;
        if (!buf || buf.length !== analyser.fftSize) buf = new Uint8Array(analyser.fftSize);
        analyser.getByteTimeDomainData(buf);

        c.fillStyle = '#070b10';
        c.fillRect(0, 0, w, h);
        c.strokeStyle = '#1b2634';
        c.lineWidth = 1;
        c.beginPath();
        c.moveTo(0, h / 2);
        c.lineTo(w, h / 2);
        c.stroke();

        c.strokeStyle = '#4cc9f0';
        c.lineWidth = 1.6;
        c.beginPath();
        var n = buf.length;
        for (var i = 0; i < n; i++) {
          var x = (i / (n - 1)) * w;
          var y = ((buf[i] - 128) / 128) * (h / 2 - 3) + h / 2;
          if (i) c.lineTo(x, y); else c.moveTo(x, y);
        }
        c.stroke();

        var sum = 0;
        for (var k = 0; k < n; k++) { var d = (buf[k] - 128) / 128; sum += d * d; }
        var rms = Math.sqrt(sum / n);
        var db = rms > 1e-6 ? Math.max(-90, 20 * Math.log10(rms)) : -90;
        // 电平文本/进度条 150ms 节流，波形本身仍 30fps
        if (now - lastLevelAt > 150) {
          lastLevelAt = now;
          barFill.style.width = Math.max(0, Math.min(100, (db + 90) / 90 * 100)).toFixed(0) + '%';
          setTxt(vLvl, db.toFixed(1));
        }
      }

      function startRec() {
        if (rec || micOnly) return;
        if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
          var noMic = (!window.isSecureContext)
            ? '明文 HTTP 禁用麦克风，请用 https:// 访问'
            : '不支持麦克风采集';
          note(noMic);
          log('audio', '无 getUserMedia · ' + noMic, 'err');
          return;
        }
        note('请求麦克风…');
        navigator.mediaDevices.getUserMedia({
          audio: { echoCancellation: false, noiseSuppression: false, autoGainControl: false }
        }).then(function (stream) {
          micStream = stream;
          var a = ac();
          if (!a) { note('无 AudioContext'); stopMic(); return; }
          try {
            micSrc = a.createMediaStreamSource(stream);
            analyser = a.createAnalyser();
            analyser.fftSize = 2048;
            analyser.smoothingTimeConstant = 0.5;
            micSrc.connect(analyser);
          } catch (e) {
            note('分析器创建失败');
            log('audio', 'Analyser 失败 · ' + (e.message || e), 'err');
            stopMic();
            return;
          }
          buf = new Uint8Array(analyser.fftSize);
          lastMicDraw = 0;
          raf = requestAnimationFrame(drawMic);

          if (typeof window.MediaRecorder === 'undefined') {
            micOnly = true;
            micBtn.textContent = '停止麦克风';
            note('无 MediaRecorder · 仅实时波形');
            log('audio', '无 MediaRecorder，仅实时波形', 'warn');
            return;
          }
          var mime = pickMime();
          try {
            rec = mime ? new MediaRecorder(stream, { mimeType: mime }) : new MediaRecorder(stream);
          } catch (e) {
            try { rec = new MediaRecorder(stream); }
            catch (e2) {
              rec = null;
              micOnly = true;
              micBtn.textContent = '停止麦克风';
              note('MediaRecorder 不可用 · 仅波形');
              log('audio', 'MediaRecorder 创建失败', 'err');
              return;
            }
          }
          chunks = [];
          rec.ondataavailable = function (e) { if (e.data && e.data.size) chunks.push(e.data); };
          rec.onstop = onRecStop;
          try { rec.start(); }
          catch (e) {
            rec = null;
            micOnly = true;
            micBtn.textContent = '停止麦克风';
            note('录音启动失败 · 仅波形');
            log('audio', 'MediaRecorder start 失败', 'err');
            return;
          }
          recStart = performance.now();
          vRec.textContent = '录音中';
          micBtn.textContent = '停止录音';
          note('录音中 · 5s 自动停止');
          log('audio', '录音开始 · ' + (rec.mimeType || 'default'), 'info');
          setStatus('audio', 'running', '录音中');
          recTimer = setTimeout(function () { if (rec) stopRec(); }, 5000);
        }).catch(function (err) {
          var hint = (!window.isSecureContext)
            ? '明文 HTTP 禁用麦克风，请用 https:// 访问（' + ((err && err.name) || '权限被拒') + '）'
            : ((err && err.name) || '权限被拒');
          note('麦克风不可用 · ' + hint);
          log('audio', '麦克风失败 · ' + hint, 'err');
          setStatus('audio', 'fail', '麦克风不可用');
        });
      }

      micBtn.onclick = function () {
        if (rec || micOnly) stopRec(); else startRec();
      };

      function applyCaps(info) {
        if (!info) return;
        if (info.audioOk === false) {
          if (!capsLogged) { capsLogged = true; log('audio', '能力矩阵 · WebAudio 不可用', 'warn'); }
          note('能力矩阵: 无 WebAudio');
          return;
        }
        if (!capsLogged) {
          capsLogged = true;
          if (info.sampleRate) log('audio', '能力矩阵 · 音频 ' + (info.sampleRate / 1000).toFixed(1) + ' kHz', 'info');
          if (info.mic === false) { note('能力矩阵: 无麦克风接口'); log('audio', '能力矩阵 · 无 getUserMedia', 'warn'); }
          else if (info.mic === true) log('audio', '能力矩阵 · 麦克风可用', 'info');
        }
      }

      self._start = function () {
        if (!capsOff) capsOff = watchCaps(applyCaps);
        log('audio', '就绪 · 音量 ' + Math.round(vol * 100) + '%（安全上限 50%）', 'info');
      };
      self._stop = function () {
        stopTones();
        if (rec) stopRec(); else cleanupMic();
        if (audioEl && !audioEl.paused) { try { audioEl.pause(); } catch (e) { /* 忽略 */ } }
        if (ctx) {
          try {
            if (typeof ctx.close === 'function') {
              var p = ctx.close();
              if (p && p.catch) p.catch(function () {});
            }
          } catch (e) { /* 忽略 */ }
          ctx = null;
          master = null;
        }
        if (capsOff) { try { capsOff(); } catch (e) { /* 忽略 */ } capsOff = null; }
        note('');
      };
    },

    onShow: function () { if (this._start) this._start(); },
    onHide: function () { if (this._stop) this._stop(); }
  };

  /* =========================================================
   * 3) 触控 & 键盘
   * ========================================================= */
  var touch = {
    id: 'touch',
    name: '触控键盘',
    icon: '👆',
    driver: '',
    order: 6,

    mount: function (box) {
      css();
      var self = this;

      var COLORS = ['#ff6b6b', '#ffd166', '#7ee2a8', '#4cc9f0', '#b388ff',
        '#ff8fab', '#f9c74f', '#90be6d', '#43aa8b', '#577590'];
      var pts = {}, moves = [], peak = 0, dirty = true, raf = 0, lastXY = '—';
      var hzVal = 0, lastMove = 0, lastHud = 0, lastPaint = 0;

      var root = el('div', 'hw');

      var grid = el('div', 'hw-metric');
      function kv(label) {
        var k = el('div', 'hw-kv');
        add(k, el('b', null, label));
        var v = el('span', null, '—');
        add(k, v);
        add(grid, k);
        return v;
      }
      var vCur = kv('当前触点'), vPeak = kv('峰值触点'), vHz = kv('报点率 Hz'), vLast = kv('最后坐标');
      add(root, grid);

      var cv = el('canvas', 'hw-canvas hw-pad');
      cv.style.height = '320px';
      add(root, cv);

      var row = el('div', 'hw-row');
      var clearBtn = el('button', 'hw-btn', '清空画板');
      add(row, clearBtn, el('span', 'hw-hint', '最多 10 点 · 12px 边缘参考'));
      add(root, row);

      add(root, el('div', 'hw-title', '软键盘事件'));
      var inp = el('input', 'hw-input');
      inp.type = 'text';
      inp.placeholder = '软键盘输入…';
      inp.autocomplete = 'off';
      inp.spellcheck = false;
      inp.setAttribute('autocapitalize', 'off');
      inp.setAttribute('autocorrect', 'off');
      add(root, inp);

      var tbl = el('table', 'hw-tbl');
      var thead = el('thead');
      var htr = el('tr');
      ['类型', 'key', 'code', 'keyCode', 'value'].forEach(function (t) { add(htr, el('th', null, t)); });
      add(thead, htr);
      var tbody = el('tbody');
      add(tbl, thead, tbody);
      add(root, tbl);
      add(box, root);

      function syncHud() {
        setTxt(vCur, Object.keys(pts).length);
        setTxt(vPeak, peak);
        setTxt(vLast, lastXY);
      }

      function ensureLoop() {
        if (!raf) raf = requestAnimationFrame(tick);
      }

      function rateNow() {
        var now = performance.now(), n = 0;
        for (var i = 0; i < moves.length; i++) if (now - moves[i] < 1000) n++;
        return n;
      }

      function pos(e) {
        var r = cv.getBoundingClientRect();
        return { x: e.clientX - r.left, y: e.clientY - r.top };
      }

      function markPass() {
        if (peak < 1 && !tbody.children.length) return;
        setStatus('touch', 'pass', '峰值' + peak + '点 · ' + rateNow() + ' Hz');
      }

      function onDown(e) {
        if (e.pointerType === 'mouse' && e.button !== 0) return;
        if (e.preventDefault) e.preventDefault();
        var p = pos(e);
        var n = Object.keys(pts).length;
        pts[e.pointerId] = {
          color: COLORS[n % COLORS.length],
          trail: [{ x: p.x, y: p.y }],
          x: p.x,
          y: p.y,
          id: e.pointerId
        };
        if (Object.keys(pts).length > peak) peak = Object.keys(pts).length;
        lastXY = Math.round(p.x) + ',' + Math.round(p.y);
        dirty = true;
        lastMove = performance.now();
        ensureLoop();
        syncHud();
        try { cv.setPointerCapture(e.pointerId); } catch (err) { /* 忽略 */ }
        if (Object.keys(pts).length >= 2) {
          log('touch', '多点触控 ' + Object.keys(pts).length + ' 点', 'pass');
        }
        markPass();
      }

      function onMove(e) {
        var recPt = pts[e.pointerId];
        if (!recPt) return;
        if (e.preventDefault) e.preventDefault();
        var p = pos(e);
        recPt.x = p.x;
        recPt.y = p.y;
        recPt.trail.push({ x: p.x, y: p.y });
        if (recPt.trail.length > 50) recPt.trail.shift();
        lastXY = Math.round(p.x) + ',' + Math.round(p.y);
        var now = performance.now();
        lastMove = now;
        moves.push(now);
        if (moves.length > 600) moves.shift();
        dirty = true;
      }

      function onUp(e) {
        if (pts[e.pointerId]) {
          delete pts[e.pointerId];
          dirty = true;
          lastMove = performance.now();
          syncHud();
          markPass();
        }
      }

      function tick() {
        raf = requestAnimationFrame(tick);
        var now = performance.now();
        var keep = [];
        for (var i = 0; i < moves.length; i++) if (now - moves[i] < 1000) keep.push(moves[i]);
        moves = keep;
        hzVal = keep.length;

        // 数值文本 150ms 节流；画布事件驱动 + 40ms 上限
        if (now - lastHud > 150) {
          lastHud = now;
          setTxt(vHz, hzVal);
          setTxt(vLast, lastXY);
        }
        if (dirty && now - lastPaint > 40) {
          lastPaint = now;
          dirty = false;
          paintPad();
        }
        // 空闲自停：无触点且 1.2s 无报点 → 收尾后停掉 rAF，零后台空转
        if (!Object.keys(pts).length && now - lastMove > 1200) {
          hzVal = 0;
          setTxt(vHz, '0');
          cancelAnimationFrame(raf);
          raf = 0;
        }
      }

      function paintPad() {
        var g = ctx2d(cv);
        var c = g.c, w = g.w, h = g.h;
        if (w < 2 || h < 2) return;

        c.fillStyle = '#070b10';
        c.fillRect(0, 0, w, h);

        c.strokeStyle = 'rgba(120,180,255,.32)';
        c.lineWidth = 12;
        c.strokeRect(6, 6, Math.max(1, w - 12), Math.max(1, h - 12));
        c.strokeStyle = 'rgba(120,180,255,.10)';
        c.lineWidth = 1;
        c.strokeRect(0.5, 0.5, w - 1, h - 1);

        Object.keys(pts).forEach(function (id) {
          var p = pts[id];
          var tr = p.trail;
          if (tr.length > 1) {
            c.strokeStyle = p.color;
            c.globalAlpha = 0.55;
            c.lineWidth = 2;
            c.beginPath();
            for (var i2 = 0; i2 < tr.length; i2++) {
              if (i2) c.lineTo(tr[i2].x, tr[i2].y); else c.moveTo(tr[i2].x, tr[i2].y);
            }
            c.stroke();
            c.globalAlpha = 1;
          }
          c.strokeStyle = p.color;
          c.lineWidth = 2;
          c.beginPath();
          c.arc(p.x, p.y, 32, 0, 6.28318);
          c.stroke();
          c.fillStyle = p.color;
          c.globalAlpha = 0.16;
          c.beginPath();
          c.arc(p.x, p.y, 32, 0, 6.28318);
          c.fill();
          c.globalAlpha = 1;
          c.fillStyle = p.color;
          c.font = '11px ui-monospace,monospace';
          c.fillText('#' + p.id + ' ' + Math.round(p.x) + ',' + Math.round(p.y), p.x + 36, p.y + 4);
        });
      }

      function pushRow(type, ev) {
        var tr = el('tr');
        var keyTxt = (ev.key === ' ') ? '␣' : (ev.key != null ? String(ev.key) : '');
        var vals = [type, keyTxt, ev.code || '', ev.keyCode != null ? String(ev.keyCode) : '', inp.value];
        vals.forEach(function (v) { add(tr, el('td', null, String(v).slice(0, 24))); });
        if (tbody.firstChild) tbody.insertBefore(tr, tbody.firstChild);
        else tbody.appendChild(tr);
        while (tbody.children.length > 12) tbody.removeChild(tbody.lastChild);
      }

      function onKeyDown(e) {
        pushRow('keydown', e);
        markPass();
      }
      function onInput(e) { pushRow('input', e); }
      function onComp(e) { pushRow('compositionend', e); }

      clearBtn.onclick = function () {
        pts = {};
        moves = [];
        peak = 0;
        lastXY = '—';
        dirty = true;
        lastMove = 0;
        hzVal = 0;
        ensureLoop();
        syncHud();
        setStatus('touch', 'idle', '已清空');
        log('touch', '清空画板', 'info');
      };

      self._start = function () {
        if (raf) return;
        dirty = true;
        cv.addEventListener('pointerdown', onDown, { passive: false });
        cv.addEventListener('pointermove', onMove, { passive: false });
        cv.addEventListener('pointerup', onUp);
        cv.addEventListener('pointercancel', onUp);
        cv.addEventListener('pointerleave', onUp);
        inp.addEventListener('keydown', onKeyDown);
        inp.addEventListener('input', onInput);
        inp.addEventListener('compositionend', onComp);
        syncHud();
        lastHud = 0;
        lastPaint = 0;
        lastMove = 0;
        dirty = true;
        ensureLoop();
      };
      self._stop = function () {
        cv.removeEventListener('pointerdown', onDown);
        cv.removeEventListener('pointermove', onMove);
        cv.removeEventListener('pointerup', onUp);
        cv.removeEventListener('pointercancel', onUp);
        cv.removeEventListener('pointerleave', onUp);
        inp.removeEventListener('keydown', onKeyDown);
        inp.removeEventListener('input', onInput);
        inp.removeEventListener('compositionend', onComp);
        if (raf) { cancelAnimationFrame(raf); raf = 0; }
        pts = {};
        moves = [];
        hzVal = 0;
        lastMove = 0;
        lastHud = 0;
        lastPaint = 0;
        dirty = true;
        syncHud();
        setTxt(vHz, '0');
      };
    },

    onShow: function () { if (this._start) this._start(); },
    onHide: function () { if (this._stop) this._stop(); }
  };

  /* =========================================================
   * 4) 传感器 & 方向
   * ========================================================= */
  var sensors = {
    id: 'sensors',
    name: '传感器',
    icon: '🧭',
    driver: '',
    order: 7,

    mount: function (box) {
      css();
      var self = this;

      var running = false, raf = 0, samples = [];
      var ax = 0, ay = 0, az = 0, ga = 0, gb = 0, gg = 0;
      var oa = 0, ob = 0, og = 0, orientSeen = false;
      var cnt = 0, hz = 0, hzT = 0, noData = 0, got = false;
      var hudDirty = false, lastHud = 0, lastChart = 0, capsOff = null, capsLogged = false;
      var hwOff = null, hwSig = '', hwLive = false, detailOn = false, maskKnown = null;

      var root = el('div', 'hw');

      /* 顶栏：一行状态 + 一个「详细数据」开关，聚焦纯数据展示 */
      var head = el('div', 'hw-head');
      var hwHint = el('div', 'hw-hint', '等待本机数据…');
      var detailBtn = el('button', 'hw-btn sm', '详细数据：关');
      add(head, hwHint, detailBtn);
      add(root, head);

      function card(grid, label, wide) {
        var k = el('div', wide ? 'hw-kv wide' : 'hw-kv');
        add(k, el('b', null, label));
        var v = el('span', null, '—');
        add(k, v);
        add(grid, k);
        return v;
      }

      function fmtTemp(mc) {
        return mc == null ? '—' : (mc / 1000).toFixed(1) + ' °C';
      }

      function fmtMag(vec) {
        if (vec == null) return '—';
        var p = String(vec).split(',');
        if (p.length < 3) return String(vec);
        var out = [];
        for (var i = 0; i < 3; i++) {
          var n = Number(p[i]);
          out.push(isFinite(n) ? (n / 1000).toFixed(1) : '—');
        }
        return out.join(', ') + ' µT';
      }

      /* 内核向量统一 "x,y,z" 文本；单位 milli-g（加速度）/ milli-rad/s（角速度） */
      function fmtVec3(raw, scale, digits, unit) {
        if (raw == null) return '—';
        var p = String(raw).split(',');
        if (p.length < 3) return '—';
        var out = [];
        for (var i = 0; i < 3; i++) {
          var n = Number(p[i]);
          if (!isFinite(n)) return '—';
          out.push((n / scale).toFixed(digits));
        }
        return out.join(', ') + ' ' + unit;
      }

      function fmtAccel(raw) { return fmtVec3(raw, 1000, 2, 'g'); }

      function fmtGyro(raw) { return fmtVec3(raw, 1000, 3, 'rad/s'); }

      function hhmmss() {
        var d = new Date();
        function p2(n) { return n < 10 ? '0' + n : '' + n; }
        return p2(d.getHours()) + ':' + p2(d.getMinutes()) + ':' + p2(d.getSeconds());
      }

      function anyVal(list) {
        for (var i = 0; i < list.length; i++) {
          if (list[i] !== null && list[i] !== undefined) return true;
        }
        return false;
      }

      /* 1) 温度（TSENS + PMIC ADC5 + Hub） */
      add(root, el('div', 'hw-sub', '温度'));
      var tempGrid = el('div', 'hw-metric');
      var cCpu = card(tempGrid, 'CPU');
      var cGpu = card(tempGrid, 'GPU');
      var cDdr = card(tempGrid, 'DDR');
      var cWlan = card(tempGrid, 'WLAN');
      var cSkin = card(tempGrid, '壳温 Skin');
      var cQuiet = card(tempGrid, '主板 Quiet');
      var cPmic = card(tempGrid, 'PMIC');
      var cChg = card(tempGrid, '充电 IC');
      var cHubT = card(tempGrid, 'Hub 有效');
      add(root, tempGrid);

      /* 2) 霍尔与姿态 */
      add(root, el('div', 'hw-sub', '霍尔与姿态'));
      var hallGrid = el('div', 'hw-metric');
      var cLid = card(hallGrid, '盖子');
      var cTab = card(hallGrid, '平板态');
      var cWc3 = card(hallGrid, '无线盖 1');
      var cWc4 = card(hallGrid, '无线盖 2');
      var cOrient = card(hallGrid, '方向');
      var cRep = card(hallGrid, '报告数');
      var cAccel = card(hallGrid, '加速度');
      var cGyro = card(hallGrid, '陀螺仪');
      add(root, hallGrid);

      /* 3) 环境 */
      add(root, el('div', 'hw-sub', '环境'));
      var envGrid = el('div', 'hw-metric');
      var cAls = card(envGrid, '环境光');
      var cRearAls = card(envGrid, '后置光感');
      var cMag = card(envGrid, '磁力计', true);
      var cProx = card(envGrid, '接近');
      var cBaro = card(envGrid, '气压');
      add(root, envGrid);

      function agent() {
        var D = window.DaguLab;
        return (D && typeof D.agentFetch === 'function') ? D : null;
      }

      function syncMaskUI() {
        detailBtn.classList.toggle('on', detailOn);
        setTxt(detailBtn, detailOn ? '详细数据：开' : '详细数据：关');
      }

      function pullMask() {
        var D = agent();
        if (!D) return;
        D.agentFetch('/api/mask', { timeout: 2500 }).then(function (r) {
          var m = r && ((r.masks && r.masks.sensor != null) ? r.masks.sensor : (r.groups && r.groups.sensor));
          if (typeof m === 'number' && isFinite(m)) {
            maskKnown = m;
            detailOn = (m & 2) !== 0;
            syncMaskUI();
          }
        }, function () { /* 离线静默 */ });
      }

      detailBtn.onclick = function () {
        var D = agent();
        if (!D) return;
        var next = detailOn ? 1 : 3;
        detailBtn.disabled = true;
        D.agentFetch('/api/mask', {
          method: 'POST', timeout: 3000,
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ group: 'sensor', mask: next })
        }).then(function () {
          maskKnown = next;
          detailOn = next === 3;
          syncMaskUI();
          if (typeof D.reconnectTelemetry === 'function') D.reconnectTelemetry();
          log('sensors', 'sensor 组掩码 → 0x' + next.toString(16), 'ok');
        }, function (err) {
          log('sensors', '切换详细数据失败 · ' + ((err && err.message) || err), 'warn');
        }).then(function () {
          detailBtn.disabled = false;
        });
      };

      function applySensorUI(s) {
        var hall = (s && s.hall) || {};
        var mo = (s && s.motion) || {};
        var hub = (s && s.hub) || {};
        var ts = (s && s.tsens) || {};
        var adc = (s && s.adc) || {};

        setTxt(cCpu, fmtTemp(ts.cpuMc));
        setTxt(cGpu, fmtTemp(ts.gpuMc));
        setTxt(cDdr, fmtTemp(ts.ddrMc));
        setTxt(cWlan, fmtTemp(ts.wlanMc));
        setTxt(cSkin, fmtTemp(adc.skinMc));
        setTxt(cQuiet, fmtTemp(adc.quietMc));
        setTxt(cPmic, fmtTemp(adc.pmicDieMc));
        setTxt(cChg, fmtTemp(adc.chgTempMc));
        setTxt(cHubT, fmtTemp(hub.tempSocMc));

        setTxt(cLid, hall.lid == null ? '—' : (hall.lid ? '合盖' : '开盖'));
        setTxt(cTab, hall.tablet == null ? '—' : (hall.tablet ? '是' : '否'));
        setTxt(cWc3, hall.wcover3 == null ? '—' : String(hall.wcover3));
        setTxt(cWc4, hall.wcover4 == null ? '—' : String(hall.wcover4));
        setTxt(cOrient, mo.orient == null ? '—' : String(mo.orient));
        setTxt(cRep, mo.reports == null ? '—' : String(mo.reports));
        setTxt(cAccel, fmtAccel(mo.accelVec));
        setTxt(cGyro, fmtGyro(mo.gyroVec));

        setTxt(cAls, hub.alsLux == null ? '—' : (String(hub.alsLux) + ' lx'));
        setTxt(cRearAls, hub.rearAlsLux == null ? '—' : (String(hub.rearAlsLux) + ' lx'));
        setTxt(cMag, fmtMag(hub.magVec));
        setTxt(cProx, hub.proxNear == null ? '—' : (hub.proxNear ? '近' : '远'));
        setTxt(cBaro, hub.baroPa == null ? '—' : ((hub.baroPa / 100).toFixed(1) + ' hPa'));

        var detailVals = [
          ts.cpuMc, ts.gpuMc, ts.ddrMc, ts.wlanMc,
          adc.skinMc, adc.quietMc, adc.pmicDieMc, adc.chgTempMc,
          hub.tempSocMc, hub.alsLux, hub.rearAlsLux, hub.magVec, hub.proxNear, hub.baroPa,
          hall.wcover3, hall.wcover4, mo.orient, mo.reports, mo.accelVec, mo.gyroVec
        ];
        var vals = [hall.lid, hall.tablet].concat(detailVals);
        var live = anyVal(vals);
        hwLive = live;
        if (maskKnown == null && anyVal(detailVals)) {
          detailOn = true;
          syncMaskUI();
        }

        setTxt(hwHint, live
          ? ((maskKnown == null ? '' : 'mask 0x' + maskKnown.toString(16) + ' · ') + '更新 ' + hhmmss())
          : '等待本机数据…');

        var sig = vals.join('|');
        if (sig === hwSig) return;
        hwSig = sig;
        if (!live || running) return;
        var parts = [];
        if (ts.cpuMc != null) parts.push('CPU ' + (ts.cpuMc / 1000).toFixed(1) + '°C');
        if (adc.skinMc != null) parts.push('Skin ' + (adc.skinMc / 1000).toFixed(1) + '°C');
        if (hall.lid != null) parts.push(hall.lid ? '合盖' : '开盖');
        setStatus('sensors', 'pass', parts.join(' · ') || '在线');
      }

      syncMaskUI();

      /* 折叠区：浏览器运动 API（默认收起，不干扰主数据视图） */
      var fold = el('details', 'hw-fold');
      add(fold, el('summary', null, '▸ 浏览器运动 API（Safari DeviceMotion）'));

      var foldBody = el('div', 'hw');
      var grid = el('div', 'hw-metric');
      var vAx = card(grid, 'AX m/s²'), vAy = card(grid, 'AY m/s²'), vAz = card(grid, 'AZ m/s²');
      var vGa = card(grid, 'Gα °/s'), vGb = card(grid, 'Gβ °/s'), vGg = card(grid, 'Gγ °/s');
      var vAtt = card(grid, '姿态 β/γ'), vHz = card(grid, 'Hz'), vScr = card(grid, '屏幕角度');
      add(foldBody, grid);

      var row = el('div', 'hw-row');
      var startBtn = el('button', 'hw-btn sm pri', '开启');
      var stopBtn = el('button', 'hw-btn sm', '停止');
      add(row, startBtn, stopBtn);
      add(foldBody, row);

      var scv = el('canvas', 'hw-canvas');
      scv.style.height = '130px';
      add(foldBody, scv);
      var noteEl = el('div', 'hw-hint', '');
      add(foldBody, noteEl);
      add(fold, foldBody);
      add(root, fold);
      add(box, root);

      function note(msg) { noteEl.textContent = msg || ''; }

      function onSensorHw(s) { applySensorUI(s); }

      function screenAngle() {
        try {
          if (window.screen && screen.orientation && typeof screen.orientation.angle === 'number') {
            return screen.orientation.angle;
          }
          if (typeof window.orientation === 'number') return (window.orientation + 360) % 360;
        } catch (e) { /* 忽略 */ }
        return 0;
      }

      function drawChart() {
        var g = ctx2d(scv);
        var c = g.c, w = g.w, h = g.h;
        if (w < 2 || h < 2) return;
        c.fillStyle = '#070b10';
        c.fillRect(0, 0, w, h);

        var mx = 5;
        for (var i = 0; i < samples.length; i++) {
          var s = samples[i];
          mx = Math.max(mx, Math.abs(s.x), Math.abs(s.y), Math.abs(s.z));
        }
        var sc = Math.max(10, mx * 1.15);
        function yOf(v) { return h / 2 - (v / sc) * (h / 2 - 4); }

        c.strokeStyle = '#1b2634';
        c.lineWidth = 1;
        c.beginPath();
        c.moveTo(0, yOf(0));
        c.lineTo(w, yOf(0));
        c.stroke();

        var axes = [[0, '#ff6b6b'], [1, '#7ee2a8'], [2, '#5bc0eb']];
        for (var a = 0; a < axes.length; a++) {
          var idx = axes[a][0];
          c.strokeStyle = axes[a][1];
          c.lineWidth = 1.5;
          c.beginPath();
          for (var k = 0; k < samples.length; k++) {
            var sv = samples[k];
            var val = idx === 0 ? sv.x : idx === 1 ? sv.y : sv.z;
            var x = samples.length > 1 ? (k / (samples.length - 1)) * w : 0;
            if (k) c.lineTo(x, yOf(val)); else c.moveTo(x, yOf(val));
          }
          c.stroke();
        }

        c.fillStyle = '#5d7189';
        c.font = '10px ui-monospace,monospace';
        c.fillText('±' + sc.toFixed(0), 4, 12);
        if (!samples.length) {
          c.fillStyle = '#4a5a6e';
          c.font = '12px ui-monospace,monospace';
          c.fillText('等待数据…', 10, h / 2 + 20);
        }
      }

      function onMotion(ev) {
        if (!running) return;
        got = true;
        if (noData) { clearTimeout(noData); noData = 0; }
        cnt++;

        var a = ev.acceleration || ev.accelerationIncludingGravity;
        if (a && (a.x != null || a.y != null || a.z != null)) {
          ax = num(a.x); ay = num(a.y); az = num(a.z);
          samples.push({ x: ax, y: ay, z: az });
          if (samples.length > 240) samples.shift();
          hudDirty = true;
        }

        var r = ev.rotationRate;
        if (r) {
          ga = num(r.alpha); gb = num(r.beta); gg = num(r.gamma);
          hudDirty = true;
        }
      }

      function onOrient(ev) {
        if (!running) return;
        if (typeof ev.alpha === 'number') oa = ev.alpha;
        if (typeof ev.beta === 'number') ob = ev.beta;
        if (typeof ev.gamma === 'number') og = ev.gamma;
        if (typeof ev.beta === 'number' || typeof ev.gamma === 'number') {
          orientSeen = true;
          hudDirty = true;
        }
      }

      function loop() {
        raf = requestAnimationFrame(loop);
        var now = performance.now();
        if (now - hzT >= 1000) {
          var sec = (now - hzT) / 1000;
          hz = cnt / Math.max(0.2, sec);
          cnt = 0;
          hzT = now;
          var ang = screenAngle();
          setTxt(vHz, hz.toFixed(0));
          setTxt(vScr, ang + '°');
          if (running && got) {
            setStatus('sensors', 'pass', hz.toFixed(0) + ' Hz · ' + ang + '°');
          }
        }
        if (hudDirty && now - lastHud > 150) {
          lastHud = now;
          hudDirty = false;
          setTxt(vAx, ax.toFixed(2));
          setTxt(vAy, ay.toFixed(2));
          setTxt(vAz, az.toFixed(2));
          setTxt(vGa, ga.toFixed(1));
          setTxt(vGb, gb.toFixed(1));
          setTxt(vGg, gg.toFixed(1));
          if (orientSeen) setTxt(vAtt, ob.toFixed(0) + '°/' + og.toFixed(0) + '°');
        }
        if (now - lastChart > 100 && samples.length) {
          lastChart = now;
          drawChart();
        }
      }

      function start() {
        if (running) return;
        note('');
        if (typeof window.DeviceMotionEvent === 'undefined') {
          note(!window.isSecureContext ? '请改用 https:// 访问再试' : '不支持运动传感器');
          return;
        }
        var needPerm = typeof DeviceMotionEvent.requestPermission === 'function';
        var p = Promise.resolve('granted');
        try {
          if (needPerm) p = DeviceMotionEvent.requestPermission();
        } catch (e) { p = Promise.reject(e); }

        p.then(function (perm) {
          if (perm !== 'granted') {
            note(!window.isSecureContext ? '明文 HTTP 下 Safari 会拒绝授权，请改用 https://' : '未授权');
            return;
          }
          try {
            if (typeof DeviceOrientationEvent !== 'undefined' &&
                typeof DeviceOrientationEvent.requestPermission === 'function') {
              DeviceOrientationEvent.requestPermission().catch(function () {});
            }
          } catch (e) { /* 忽略 */ }

          window.addEventListener('devicemotion', onMotion, { passive: true });
          window.addEventListener('deviceorientation', onOrient, { passive: true });
          running = true;
          got = false;
          orientSeen = false;
          cnt = 0;
          hzT = performance.now();
          lastChart = 0;
          lastHud = 0;
          hudDirty = true;
          raf = requestAnimationFrame(loop);
          drawChart();
          setTxt(vScr, screenAngle() + '°');
          noData = setTimeout(function () {
            if (!got && running) {
              note(hwLive ? '未收到浏览器 IMU 事件（上方硬件数据正常）' : '未收到运动数据');
            }
          }, 4000);
        }).catch(function (err) {
          note(!window.isSecureContext
            ? '明文 HTTP 下 Safari 会拒绝授权，请改用 https://'
            : '授权失败 · ' + ((err && err.message) || err));
        });
      }

      function stop() {
        if (noData) { clearTimeout(noData); noData = 0; }
        if (!running) return;
        running = false;
        window.removeEventListener('devicemotion', onMotion);
        window.removeEventListener('deviceorientation', onOrient);
        if (raf) { cancelAnimationFrame(raf); raf = 0; }
      }

      startBtn.onclick = start;
      stopBtn.onclick = stop;

      function applyCaps(info) {
        if (!info || capsLogged) return;
        if (info.motion === false) {
          capsLogged = true;
          note('能力矩阵：无运动传感器');
        } else if (info.motion === true) {
          capsLogged = true;
        }
      }

      self._start = function () {
        setTxt(vScr, screenAngle() + '°');
        if (!capsOff) capsOff = watchCaps(applyCaps);
        if (!hwOff && window.DaguLab && typeof window.DaguLab.onHw === 'function') {
          try { hwOff = window.DaguLab.onHw('sensor', onSensorHw); } catch (e) { hwOff = null; }
        }
        pullMask();
      };
      self._stop = function () {
        stop();
        if (hwOff) { try { hwOff(); } catch (e) { /* 忽略 */ } hwOff = null; }
        hwSig = '';
        if (capsOff) { try { capsOff(); } catch (e) { /* 忽略 */ } capsOff = null; }
      };
    },

    onShow: function () { if (this._start) this._start(); },
    onHide: function () { if (this._stop) this._stop(); }
  };

  /* =========================================================
   * 5) Wi-Fi 内网测速
   * ========================================================= */
  var wifi = {
    id: 'wifi',
    name: 'Wi-Fi 测速',
    icon: '📶',
    driver: '',
    order: 8,

    mount: function (box) {
      css();
      var self = this;

      var pings = [], fails = 0, downRate = 0, upRate = 0;
      var ctl = null, busy = false, upBuf = null;

      var root = el('div', 'hw');

      var grid = el('div', 'hw-metric');
      function kv(label) {
        var k = el('div', 'hw-kv');
        add(k, el('b', null, label));
        var v = el('span', null, '—');
        add(k, v);
        add(grid, k);
        return v;
      }
      var vP = kv('Ping 均值'), vP95 = kv('Ping P95'), vPmax = kv('Ping 最大');
      var vDMB = kv('下行 MB/s'), vDMb = kv('下行 Mbps');
      var vUMB = kv('上行 MB/s'), vUMb = kv('上行 Mbps');
      var vFail = kv('失败次数');
      add(root, grid);

      var row = el('div', 'hw-row');
      var btnPing = el('button', 'hw-btn', 'Ping (20次)');
      var btnD16 = el('button', 'hw-btn', '下行 16MB');
      var btnD64 = el('button', 'hw-btn', '下行 64MB');
      var btnU8 = el('button', 'hw-btn', '上行 8MB');
      var btnFull = el('button', 'hw-btn pri', '完整跑一遍');
      add(row, btnPing, btnD16, btnD64, btnU8, btnFull);
      add(root, row);

      var pcv = el('canvas', 'hw-canvas');
      pcv.style.height = '90px';
      add(root, pcv);

      var noteEl = el('div', 'hw-hint', '');
      add(root, noteEl);
      add(box, root);

      function note(msg) { noteEl.textContent = msg || ''; }

      function setBusy(b) {
        busy = b;
        [btnPing, btnD16, btnD64, btnU8, btnFull].forEach(function (x) { x.disabled = b; });
      }

      function stats() {
        if (!pings.length) {
          vP.textContent = '—';
          vP95.textContent = '—';
          vPmax.textContent = '—';
          return;
        }
        vP.textContent = mean(pings).toFixed(1);
        vP95.textContent = p95(pings).toFixed(1);
        vPmax.textContent = maxOf(pings).toFixed(1);
      }

      function drawPing() {
        var g = ctx2d(pcv);
        var c = g.c, w = g.w, h = g.h;
        if (w < 2 || h < 2) return;
        c.fillStyle = '#070b10';
        c.fillRect(0, 0, w, h);
        c.strokeStyle = '#1b2634';
        c.lineWidth = 1;
        c.beginPath();
        c.moveTo(0, h - 3);
        c.lineTo(w, h - 3);
        c.stroke();
        if (!pings.length) {
          c.fillStyle = '#4a5a6e';
          c.font = '11px ui-monospace,monospace';
          c.fillText('无数据', 8, h / 2 + 4);
          return;
        }
        var mx = Math.max(40, maxOf(pings) * 1.15);
        var n = pings.length, bw = w / n;
        for (var i = 0; i < n; i++) {
          var v = pings[i];
          var bh = Math.max(1, (v / mx) * (h - 6));
          c.fillStyle = v < 30 ? '#7ee2a8' : v < 80 ? '#5bc0eb' : v < 150 ? '#ffd166' : '#ff6b6b';
          c.fillRect(i * bw, h - bh, Math.max(1, bw - 1), bh);
        }
        c.fillStyle = '#5d7189';
        c.font = '10px ui-monospace,monospace';
        c.fillText(mx.toFixed(0) + 'ms', 4, 11);
      }

      function pingInner(n) {
        var c = new AbortController();
        ctl = c;
        pings = [];
        fails = 0;
        vFail.textContent = '0';
        var seq = 0;

        function one() {
          if (seq >= n) return Promise.resolve();
          var i = seq++;
          var t0 = performance.now();
          return fetch('/api/ping?_=' + Date.now() + '_' + i, { cache: 'no-store', signal: c.signal })
            .then(function (r) {
              if (!r.ok) throw new Error('HTTP ' + r.status);
              return r.json();
            })
            .then(function () {
              pings.push(performance.now() - t0);
            })
            .catch(function (err) {
              if (err && err.name === 'AbortError') throw err;
              fails++;
              vFail.textContent = String(fails);
            })
            .then(function () {
              stats();
              drawPing();
              note('Ping ' + seq + '/' + n);
              return one();
            });
        }

        return one().then(function () {
          if (!pings.length) throw new Error('全部失败');
          var m = mean(pings), p = p95(pings), mx = maxOf(pings);
          log('wifi', 'Ping ' + n + ' 次 · 均值 ' + m.toFixed(1) + 'ms · P95 ' + p.toFixed(1) +
            'ms · 最大 ' + mx.toFixed(1) + 'ms · 失败 ' + fails, fails ? 'warn' : 'pass');
          note('Ping 均值 ' + m.toFixed(1) + 'ms · P95 ' + p.toFixed(1) + 'ms');
          setStatus('wifi', 'pass', m.toFixed(0) + ' ms · 丢包 ' + fails);
        });
      }

      function downInner(mb) {
        var c = new AbortController();
        ctl = c;
        var t0 = performance.now();
        var bytes = 0, lastNote = 0;
        note('↓ 0.0/' + mb + ' MB');

        return fetch('/api/speed/down?mb=' + mb + '&_=' + Date.now(), { cache: 'no-store', signal: c.signal })
          .then(function (r) {
            if (!r.ok) throw new Error('HTTP ' + r.status);
            if (r.body && r.body.getReader) {
              var rd = r.body.getReader();
              function pump() {
                return rd.read().then(function (res) {
                  if (res.done) return;
                  bytes += res.value ? res.value.byteLength : 0;
                  if (bytes - lastNote > 1048576) {
                    lastNote = bytes;
                    note('↓ ' + (bytes / 1048576).toFixed(1) + '/' + mb + ' MB');
                  }
                  return pump();
                });
              }
              return pump();
            }
            return r.arrayBuffer().then(function (b) { bytes += b.byteLength; });
          })
          .then(function () {
            var sec = Math.max(0.001, (performance.now() - t0) / 1000);
            downRate = (bytes / 1048576) / sec;
            var downMbps = (bytes * 8 / sec) / 1e6;
            vDMB.textContent = downRate.toFixed(2);
            vDMb.textContent = downMbps.toFixed(1);
            var msg = '下行 ' + mb + 'MB · ' + downRate.toFixed(2) + ' MB/s · ' +
              downMbps.toFixed(1) + ' Mbps · ' + sec.toFixed(2) + 's';
            note(msg);
            log('wifi', msg, 'pass');
            setStatus('wifi', 'pass', '↓' + downRate.toFixed(2) + ' MB/s · ' +
              (pings.length ? mean(pings).toFixed(0) : '—') + ' ms');
            ctl = null;
          });
      }

      function upBody(mb) {
        var need = Math.round(mb * 1048576);
        if (!upBuf || upBuf.byteLength !== need) {
          upBuf = new Uint8Array(need);
          upBuf.fill(0x5a);
        }
        return upBuf;
      }

      function upInner(mb) {
        var c = new AbortController();
        ctl = c;
        var body = upBody(mb);
        note('↑ 发送 ' + mb + ' MB…');
        var t0 = performance.now();
        return fetch('/api/speed/up', {
          method: 'POST',
          body: body,
          headers: { 'Content-Type': 'application/octet-stream' },
          signal: c.signal
        }).then(function (r) {
          var localMs = performance.now() - t0;
          if (!r.ok) throw new Error('HTTP ' + r.status);
          return r.json().then(function (js) {
            var bytes = (js && typeof js.bytes === 'number') ? js.bytes : body.byteLength;
            var ms = (js && typeof js.ms === 'number' && js.ms > 5) ? js.ms : localMs;
            var upSec = Math.max(0.001, ms / 1000);
            upRate = (bytes / 1048576) / upSec;
            var upMbps = (bytes * 8 / upSec) / 1e6;
            vUMB.textContent = upRate.toFixed(2);
            vUMb.textContent = upMbps.toFixed(1);
            var msg = '上行 ' + mb + 'MB · ' + upRate.toFixed(2) + ' MB/s · ' +
              upMbps.toFixed(1) + ' Mbps · ' + upSec.toFixed(2) + 's';
            note(msg);
            log('wifi', msg, 'pass');
            setStatus('wifi', 'pass', '↑' + upRate.toFixed(2) + ' MB/s · ' +
              (pings.length ? mean(pings).toFixed(0) : '—') + ' ms');
            ctl = null;
          });
        });
      }

      function run(fn, label) {
        if (busy) return;
        setBusy(true);
        setStatus('wifi', 'running', label + '中…');
        fn().catch(function (err) {
          if (err && err.name === 'AbortError') {
            note('已中止');
            return;
          }
          fails++;
          vFail.textContent = String(fails);
          note(label + ' 失败 · ' + ((err && err.message) || err));
          log('wifi', label + ' 失败 · ' + ((err && err.message) || err), 'err');
          setStatus('wifi', 'fail', label + ' 失败');
        }).then(function () {
          ctl = null;
          setBusy(false);
        });
      }

      function fullRun() {
        if (busy) return;
        setBusy(true);
        setStatus('wifi', 'running', '完整测速中…');
        log('wifi', '完整跑一遍 · Ping→16MB↓→8MB↑', 'info');
        pingInner(20)
          .then(function () { return downInner(16); })
          .then(function () { return upInner(8); })
          .then(function () {
            var s = '↓' + downRate.toFixed(2) + ' / ↑' + upRate.toFixed(2) + ' MB/s · ' +
              (pings.length ? mean(pings).toFixed(0) : '?') + ' ms';
            note(s);
            log('wifi', '全部完成 · ' + s, 'pass');
            setStatus('wifi', 'pass', s);
          })
          .catch(function (err) {
            if (err && err.name === 'AbortError') {
              note('已中止');
            } else {
              fails++;
              vFail.textContent = String(fails);
              log('wifi', '完整跑一遍中断 · ' + ((err && err.message) || err), 'err');
              setStatus('wifi', 'fail', '测速中断');
              note('中断 · ' + ((err && err.message) || err));
            }
          })
          .then(function () {
            ctl = null;
            setBusy(false);
          });
      }

      btnPing.onclick = function () { run(function () { return pingInner(20); }, 'Ping'); };
      btnD16.onclick = function () { run(function () { return downInner(16); }, '下行 16MB'); };
      btnD64.onclick = function () { run(function () { return downInner(64); }, '下行 64MB'); };
      btnU8.onclick = function () { run(function () { return upInner(8); }, '上行 8MB'); };
      btnFull.onclick = fullRun;

      self._start = function () {
        stats();
        drawPing();
        log('wifi', '就绪 · /api/ping 与 speed 接口', 'info');
      };
      self._stop = function () {
        if (ctl) {
          try { ctl.abort(); } catch (e) { /* 忽略 */ }
          ctl = null;
        }
        setBusy(false);
      };
    },

    onShow: function () { if (this._start) this._start(); },
    onHide: function () { if (this._stop) this._stop(); }
  };

  /* ---------------- 注册 ---------------- */

  MODULES = [gpu, audio, touch, sensors, wifi];

  (function boot() {
    var attempts = 0;
    function tryRegister() {
      var D = window.DaguLab;
      if (!D || typeof D.registerModule !== 'function') return false;
      MODULES.forEach(function (m) {
        try { D.registerModule(m); }
        catch (e) { console.error('[hw] registerModule ' + m.id + ' 失败', e); }
      });
      return true;
    }
    if (tryRegister()) return;
    var iv = setInterval(function () {
      attempts++;
      if (tryRegister() || attempts > 120) {
        clearInterval(iv);
        if (attempts > 120 && !window.DaguLab) {
          console.error('[hw] DaguLab 未就绪，硬件模块未注册');
        }
      }
    }, 50);
  })();
})();
