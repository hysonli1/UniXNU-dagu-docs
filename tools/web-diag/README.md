# dagu Hardware Lab

iPadOS 硬件测试台 · 零依赖（Python 3 标准库 + 原生 JS）。

```
web-diag/
├── server.py      HTTP 服务 + USB CDC 遥测 + 测速 + 日志收集
├── index.html     主壳（侧栏 / 顶栏 / 总览 / 日志抽屉）
├── css/app.css    深色 UI（横屏 210px 侧栏 / 竖屏顶部胶囊栏）
└── js/
    ├── app.js          DaguLab 全局 API + 路由 + 遥测 + 能力矩阵
    ├── mod-video.js    视频硬解 / 硬编（独立子代理）
    └── mod-hardware.js GPU / 音频 / 触摸 / 传感器 / Wi-Fi（独立子代理）
```

## 启动

```bash
cd _work/tools/web-diag
python3 server.py                      # 0.0.0.0:8765
python3 server.py --port 8765 --cdc /dev/cu.usbmodemDAGUDBG011
# Android USB 对比测试（免装证书即有 Secure Context）：
adb reverse tcp:8765 tcp:8765   # 然后 Android Chrome 打开 http://127.0.0.1:8765/
```

参数：`--host` `--port` `--videos` `--cdc` `--log-file`（均有默认值）。

## 路由

| 路由 | 说明 |
|---|---|
| `/` `/css/*` `/js/*` | 静态文件，`Cache-Control: no-cache` |
| `/api/videos` | `[{name,size,url}]`，扫 `--videos` 下 mp4/mov/webm/mkv |
| `/videos/<f>`、`/<f>.mp4` | 视频流，完整 Range → `206` + `Accept-Ranges` + `Content-Range` |
| `/encode-test.html`、`/diag-h264.html` | `302 → /#encode` |
| `POST /__log` | 追加 `[HH:MM:SS.mmm] <ip> <body>` 到 `--log-file`，204 |
| `/api/ping` | `{"ok":true,"ts":ms}` |
| `/api/speed/down?mb=16` | 流式下发 1..64 MiB，256 KiB 块，Content-Length 精确 |
| `POST /api/speed/up` | 丢弃 Content-Length 字节，返回 `{"bytes":N,"ms":elapsed}` |
| `/api/telemetry` | 直接返回内存快照（**~1–2ms**）；采集在后台线程；设备不在时 `{"connected":false}` |

**分层采集（`TelemetryPoller`，独立 daemon 线程）**

| 层 | 周期 | 命令 | 内容 |
|---|---|---|---|
| 快 | 1.5s | `stats` + `video.status`（`video.opp` 空闲时半频） | 三簇实时 MHz、GPU、DPU、RAM、VPU 会话/帧 |
| 慢 | 首次 + 每 10s | `cpu.freq` + `chg.status` | 各簇 min/max 与 mode、板温/充电档 |

HTTP 线程**从不碰串口**：只读快照（首次冷启动最多等 1.2s）。15s 无前端访问 → 后台自动停发串口命令（零串口负载），
新请求立即唤醒。输出 schema 不变，另加 `stale_ms` 表示快照年龄；`?force=1` 已无必要（保留兼容）。

`vpu` 含实时频点（来自 `[vid] opp=N` 实测档位，读不到时回落 `null`）：

```json
{"mhz": 240, "rcg_mhz": 720, "opp": 0, "opp_name": "LOW_SVS", "opp_mode": "auto",
 "active": "0/6", "dec_frames": 5039, "enc_frames": 717}
```

档位表：`opp0 LOW_SVS 240MHz` / `opp1 SVS 338` / `opp2 SVS_L1 366` / `opp3 NOM 444`。

## 前端模块接口

`js/app.js` 执行完即挂在 `window.DaguLab`，后续脚本可直接注册：

```html
<script src="/js/app.js"></script>
<script src="/js/mod-video.js"></script>
<script src="/js/mod-hardware.js"></script>
```

```js
DaguLab.registerModule({
  id: 'decode',            // 同时是 hash 路由 #decode
  name: '视频硬解',
  icon: '🎬',
  driver: 'AppleD5500 · IRIS2',
  order: 3,                // 侧栏/卡片排序
  card: true,              // false = 不进主页卡片（caps 用）
  mount(root, api) {},     // init 时调用一次，root 为 .mod-body
  onShow(root, api) {},
  onHide(root, api) {}
});

DaguLab.log('decode', '帧 2136', 'pass');    // info | pass | ok | warn | err | error
DaguLab.setStatus('decode', 'pass', '4K60 · 2136 帧'); // idle|running|pass|fail
DaguLab.navigate('encode');
DaguLab.getTelemetry();   // 最新 /api/telemetry 对象
var off = DaguLab.onTelemetry(function (t) { /* 每次刷新回调；t=null 表示断开 */ });
off();                    // 取消订阅
DaguLab.getCapabilities();  // 统一能力底座（未就绪返回 null）
DaguLab.onCapabilities(function (caps) { /* 探测完成回调；已完成则微任务补推 */ });
DaguLab.toast('已复制');   // 附加工具
DaguLab.openSheet(title, html, [{label, fn, pri, close}]);
```

已注册路由：`#home` `#caps` `#decode` `#encode` `#gpu` `#audio` `#touch` `#sensors` `#wifi`。
未知 hash 回落 `#home`；`caps` 内置在 `app.js`（WebGL2 / WebCodecs / MediaRecorder / 能力表）。

能力底座 `capabilities`（全局只探测一次，single-flight）字段：
`env` `webgl`(=gl) `codecs[]` `webcodecs{名称:{codec,dec,enc}}` `mediaRecorder[]`(=mr)
`audio` `gum` `motion` `webgpu` `offscreen` `wc` `rafHz` `probedAt`。

**前端零空转**：遥测开启时用 `/api/telemetry` 成败驱动顶栏在线点（不再轮询 `/api/ping`，仅关闭遥测时 10s 一次）；
页面切后台自动停轮询并给当前模块 `onHide()`，回前台恢复并 `onShow()`；遥测单元格按 key 脏检查（值不变不写 DOM）；
`mem.free_mb < 400` 时内存格与面板标题转橙提示（Jetsam 预警）。

## 状态与日志

- 状态胶囊：`未测` / `运行中` / `PASS` / `FAIL`，卡片与模块页头同步。
- 日志抽屉：默认 1 行，`展开(N)` / `复制` / `清空`；`复制`、`📋 导出日志` 支持复制与下载全文（含 UA 与遥测快照）。
- 每条日志自动 `POST /__log` 落盘（批量 300ms 或 24 条，页面隐藏时 `sendBeacon` 补发）。

## 注意

- **WebCodecs 需要安全上下文**：`http://127.0.0.1` 可用；iPad 经局域网 `http://<ip>:8765` 访问时
  `VideoEncoder/VideoDecoder` 不可用（能力矩阵会显示 `—`），需要 HTTPS 或改用 `<video>` 路径。
- `/api/telemetry` 串行独占串口：并发请求会排队，前端按 2s 轮询并命中缓存，勿同时开多个页面高频 force。
- 端口 8765 若被旧 `video_test_server.py` 占用，先停旧进程再启动。
