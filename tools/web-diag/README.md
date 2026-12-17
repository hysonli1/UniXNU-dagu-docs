# dagu Hardware Lab

iPadOS / Android 硬件测试台 · 零依赖（Python 3 标准库 + 原生 JS）。

硬件信息与系统日志**全部本地采集**：浏览器直接请求板内本机代理 `http://127.0.0.1:8766`
（dagu iPadOS 的 `dagu-diagd`，或 Android 上可选的同协议采集脚本）。远端网页服务器只负责
页面 / 视频流 / 测速 / 客户端日志落盘，**不打开任何串口**。

> **2026-12-17 现状同步（D-036 / D-037）**：板内代理 `dagu-diagd` 源码在 **`package/core/Common/hwmonitor/diagd/`**
> （`diagd_core.c` + `dagu_diagd.mm`），手工编译/签名脚本已下沉 **`scripts/dagu/userland/dagu-diag-userland.py`**
> （产物 `build/dagu-diag/dagu-diagd`）；安装路径与 launchd 作业由
> **`package/core/SysHook/hooks/ipados-17.7.11-21H461/diagd.toml`** 声明，经 `scripts/dagu/compose-hooks.py` 单趟编排
> （SysHook Phase 3 瘦身完成，本工具不再自带 `addon.bin` / `launchd` 合并逻辑）。
> 内核侧观测走 `package/core/Common/hwmonitor/`（HWMonitor v3 SeqLock + `kern.hw_mon_*`）与 `package/core/Common/debug/`；
> 存储已是 Wave 2 单 47 GiB APFS 容器。对外协议（板内本机代理 8766 + 静态/流服务 8765）不变。

```
web-diag/
├── server.py      HTTP 静态服务 + 视频流(Range 206) + 测速 + /__log（零串口）
├── index.html     主壳（侧栏 / 顶栏 / 总览 / 日志抽屉）
├── css/app.css    深色 UI（横屏 210px 侧栏 / 竖屏顶部胶囊栏）
└── js/
    ├── hw-store.js      HwStore：一次 /api/nodes → 标准硬件域（最底层分割，所有模块复用）
    ├── app.js           DaguLab API + 路由 + 能力矩阵（遥测/派发全部交给 HwStore）
    ├── mod-video.js     视频硬解 / 硬编
    ├── mod-hardware.js  GPU / 音频 / 触摸 / 传感器 / Wi-Fi
    └── mod-logs.js      系统日志（KLOG / Crash / 全部节点）
```

## 启动

```bash
cd _work/tools/web-diag
python3 server.py                      # 0.0.0.0:8765 纯 HTTP（无串口依赖）
python3 server.py --https              # 8765 单端口同口双协议（TLS + 明文跳转）
# Android 对比测试（免证书即有 Secure Context）：
adb reverse tcp:8765 tcp:8765          # http://127.0.0.1:8765/
adb reverse tcp:8766 tcp:8766          # 板内/桌面本机代理给 Android 浏览器用
```

### 单端口 HTTPS（推荐给 Android 局域网）

`--https` 在 **同一个 `--port`（默认 8765）** 上按首字节分流：TLS ClientHello → 正常 HTTPS；
明文 HTTP → 302 跳 `https://<Host><path>`，唯一例外是 `/ca.crt`（直接下发本地 Root CA）。

```bash
python3 server.py --https --port 8765
# 1) 首次：下载并安装本地 CA（iPadOS: 描述文件→设置→通用→关于→证书信任设置；Android: 设置→安全→安装证书）
curl -O http://<本机IP>:8765/ca.crt     # 或浏览器打开 http://<本机IP>:8765/ca.crt
# 2) 打开 https://<本机IP>:8765/ → 安全上下文，解锁 VideoEncoder / getUserMedia
```

证书目录 `--cert-dir`（默认 `/tmp/dagu-webdiag-cert`）：`ca.key`+`ca.crt` 持久复用（不重签），
`server.key`+`server.crt` 由该 CA 签发（`SAN=IP:<本机局域网IP>,IP:127.0.0.1,DNS:localhost`、
`extendedKeyUsage=serverAuth`、`basicConstraints=CA:FALSE`），仅在 LAN IP 变化时重签。

参数：`--host` `--port` `--https` `--cert-dir` `--videos` `--log-file`；`--cdc` 仅兼容保留，**已忽略**。

## 本机代理协议（`{agent}` 默认 `http://127.0.0.1:8766`）

覆盖优先级：`?agent=http://...`（并写入 `localStorage['dagu.agent']`）→ `localStorage`
→ 默认 `http://127.0.0.1:8766`。便于 Mac/ADB 调试：`http://<pc>:8765/?agent=http://127.0.0.1:18766`。

| 接口 | 说明 |
|---|---|
| `GET /api/nodes` | 1.5s 超时、`credentials: omit`；返回 `{ok,ts,platform,nodes:[{path,group,unit,value,num}],map}` |
| `GET /api/logs/kernel?source=klog&cursor=<tail 或 next 或 token>&max=16384` | 内核日志 |
| `GET /api/logs/crashes?limit=30` | `.ips` 文件列表 |
| `GET /api/logs/crashes/<name>` | 单个崩溃报告全文 |
| `GET /api/mask` · `POST /api/mask` | 模块掩码（`{module, mask}`，`1/2/4 = 基础/详尽/调试`） |
| `GET /api/list` | 全量节点 + `perms`（`ro`/`rw`） |
| `POST /api/node` | RW 节点写入（`{path, value}`，JSON body，需 CORS 预检） |
| `POST /api/stop` | 手动停止 `dagu-diagd` |

本机代理是跨源请求（页面来自 `<pc>:8765`），因此 `dagu-diagd` 的所有响应必须带
`Access-Control-Allow-Origin: *`（GET 为简单请求，无需预检；`POST /api/stop` 无 body 亦为简单请求）。

**核心原则**

- 硬件信息**绝不回落到**远端 `/api/telemetry`；读不到就显示 `--`。
- 连续 3 次不可达 → **15s 退避**；主页遥测栏收起为一行
  `本机硬件节点：未开启 [展开] [重连]`，不刷红字、不报错。
- 各测试页的 VPU/GPU 实时格优雅显示 `--`，DPU 目标帧率回落 60Hz 默认参考。
- 内核以后注册任意新节点（`wifi.*` / `sensor.*` / `audio.*` / `npu.*` / `temp.*`）无需改前端：
  主页「全部节点」弹窗与日志页「全部节点」页签直接列出全量 `nodes`。

## 硬件信息源层（`DaguLab.getHardwareProfile()`）

两条**互相独立**的路径，节点优先、浏览器补空，掉线自动回落，没有就留空——
**不显示任何写死的硬件型号**。

| 路径 | 来源 | 字段 |
|---|---|---|
| A 本机节点 | `{agent}/api/nodes` | `sys.board/soc/os`、`cpu.model/count`、`gpu.model`、`vpu.model`、`disp.model`、`audio/touch/sensor/wifi.model` |
| B 浏览器探测 | UA-CH `getHighEntropyValues` + WebGL `UNMASKED_RENDERER` + `hardwareConcurrency` + `deviceMemory` + 屏幕/DPR + rAF | 机型、GPU 型号、核数、内存、平台版本 |

节点字段兼容内核 v2.1 新树与简名：`cpu.N.freq_mhz`（兼容 `cpu.N.mhz`）、`gpu.freq_mhz`/`gpu.errors`、
`vpu.freq_mhz`/`vpu.errors`、`disp.panel.hz`、`disp.bl.level|max`（兼容 `bl.*`）、`mem.free_kb/wired_kb`。

模块副标题（侧栏 / 主页卡片 / 页头）随之动态更新：`decode/encode ← vpu.model`、
`gpu ← gpu.model [· disp.model]`、`audio/touch/sensors/wifi ← *.model`（缺失即留空）。
Android 无本机代理时，主页逐核频点无法读取（浏览器沙箱无法直读 `/sys`），单行条会说明原因；
UI 用浏览器探测值兜底，宁可留空也不显示错误型号。

## 硬件信息分割层 `HwStore`（`js/hw-store.js`）

一次 `/api/nodes` 拉取（2s 轮询，页面隐藏即停）在**最底层**一次性分割成标准硬件域，
所有模块复用同一份对象，不再各自扫节点。`index.html` 必须先加载它：

```html
<script src="/js/hw-store.js"></script>
<script src="/js/app.js"></script>
```

```js
HwStore.ingest(raw, { agent });   // raw = /api/nodes 返回；返回并记录标准对象
HwStore.setOffline(agent);        // 断开 → 同形离线态（connected:false）
HwStore.get();                    // 当前标准对象（= DaguLab.getHw()）
HwStore.getDomain('power');       // 单域；DaguLab.getHwDomain(name)
var off = HwStore.on('sensor', fn);  // 订阅单域，返回取消函数（= DaguLab.onHw）
```

标准域（字段读不到即 `null`，绝不硬编码板名/驱动名）：

```js
hw.connected ok platform agent ts uptime_s nodes map
hw.sys     // {board, soc, os, uptime_s}
hw.cpu     // [{core, mhz, domain}]  ← 兼容老 tele.cpu 消费者
hw.cpuInfo // {model, count}
hw.mem     // {free_mb, wired_mb, active_mb}
hw.gpu     // {model, active, mhz, fences, errs, irq_count, busy_ticks}
hw.vpu     // {model, active, mhz, opp, opp_name, dec_frames, enc_frames, enc_err}
hw.disp    // {model, hz, bl_level, bl_max, bl_pct}
hw.power   // {battery:{soc,voltage_mv,current_ma,temp_c,temp_deci_c,fcc_mah,rm_mah},
           //  pmic:{usbin,charging}, charging:{icl_ma,fcc_ma,active}}   temp_c = temp_deci_c/10
hw.sensor  // {hall:{lid,tablet,wcover3,wcover4}, motion:{orient,reports},
           //  hub:{alsLux,magVec,tempSocMc,proxNear,baroPa},
           //  tsens:{cpuMc,gpuMc,ddrMc,wlanMc}, adc:{skinMc,quietMc,pmicDieMc,chgTempMc}}
hw.groups  // {group: [node,...]} 按内核 nd.group 自动归组：新增组零改动即可 on('组名')
```

某域全缺 → 该域为 `null`（`sys` 恒为对象）。`app.js` 的 `S.tele` 直接指向 `HwStore.get()`；
`DaguLab.getTelemetry()/onTelemetry()` 保留给 `mod-video.js` 零破坏复用，
新代码用 `DaguLab.getHw()/getHwDomain(name)/onHw(domain, fn)`。
派发做序列化脏检查：同域内容不变不回调，无后台空转。

示例节点：`sys.board/soc/os/uptime_ms` `cpu.model/count/N.freq_mhz` `gpu.model/active/freq_mhz/fences/errors`
`vpu.model/active/freq_mhz/opp/dec_frames/enc_frames` `disp.panel.hz/bl.level/bl.max`
`mem.free_kb/wired_kb/active_kb` `power.battery.*/power.pmic.*/power.charging.*`
`sensor.hall.{lid,tablet,wcover3,wcover4}` `sensor.motion.{orient,reports}` `sensor.als.lux` `sensor.mag.vec`
`sensor.temp.soc` `sensor.prox.near` `sensor.baro.pa` `sensor.tsens.{cpu,gpu,ddr,wlan}` `sensor.adc.{skin,quiet,pmic_die,chg_temp}`。

`mod-video.js` 消费 `tele.vpu.*`（频点 / OPP / 帧增量），`mod-hardware.js` 消费
`tele.gpu.*`（频点 / Fence 增量）与 `tele.disp.hz`（DPU 目标线），并额外订阅
`onHw('gpu')` / `onHw('sensor')` 直读本机硬件域。

## 传感器页（`#sensors`）· S1-A/S2 `sensor.*` 全量节点

`sensor` 组共 **19 个** `HWMonitor` 节点（BASIC 2 + DETAIL 17），页面按功能分三块展示：

| 区块 | 节点 | 展示规则 |
|---|---|---|
| 物理温感 | `sensor.tsens.{cpu,gpu,ddr,wlan}`（TSENS0/1）、`sensor.adc.{skin,quiet,pmic_die,chg_temp}`（PMIC ADC5）、`sensor.temp.soc` | m°C → `41.3 °C`，副值保留 `41300 m°C`；缺数据 `—` 并提示点「开启 DETAIL (0x3)」 |
| 霍尔与姿态 | `sensor.hall.{lid,tablet,wcover3,wcover4}`、`sensor.motion.{orient,reports}` | lid 显示 `1 合 / 0 开`；WEST `wcover3/wcover4` 标注 GPIO136/138「仅配件、不参与熄屏」 |
| 环境 | `sensor.als.lux`、`sensor.mag.vec`、`sensor.prox.near`、`sensor.baro.pa` | lux 原值；`mag.vec` 的 nT 串 `"x,y,z"` 转 `10.0, 25.0, -40.0 µT`；prox 显示 `近/远`；`Pa → 1013.25 hPa` |

### 一键验收动作

| 动作 | 实现 | 说明 |
|---|---|---|
| 开启 DETAIL (0x3) / 还原 BASIC (0x1) | `POST /api/mask {group:"sensor",mask}` | `dagu-diagd` 内部直写 `kern.hw_mon_mask` sysctl，**与内核控制台 `hwmon.mask sensor 3` 等价**，真执行；写入后立即 `reconnectTelemetry()` 重拉节点 |
| 刷新 `sensor.status all` | `GET /api/mask` + `GET /api/nodes` | 页面用两接口合成**本地快照**（等宽文本框，标注「非内核命令回显」），按钮文案随掩码变 `DETAIL 已开 (0x3)` |
| 源热切换 `sensor.src <ch> <auto\|hw\|sim\|off>` | 通道选择 + 4 个模式按钮 | 生成命令并复制（见下「命令通道」） |
| 参数注入 `sensor.temp/mag/als/prox/baro` | 通道相关输入框 + 「生成并复制 →」 | 只收整数，前端校验 `prox` 的 `0/1`，并显示「预期 `sensor.*` 节点值」；另有 `模拟 41°C` / `切回真实硬件` / `模拟地磁` 等快捷按钮 |

### 命令通道（重要）

本机代理的冻结协议只有 `/api/nodes` `/api/list` `/api/mask` `/api/node` `/api/logs/*` `/api/stop`，
**没有命令执行接口**；`sensor.*` 属内核控制台命令（USB CDC 串口，见 `_work/tools/forensics/dagu-cdc.py`），
而本工具的既定原则是**网页侧不打开串口**。因此：

- `hwmon.mask`（DETAIL/BASIC）走 `/api/mask`，是**真执行**；
- 其余 `sensor.src` / `sensor.temp` / `sensor.mag` / `sensor.als` / `sensor.prox` / `sensor.baro`
  一律「生成 + 复制到剪贴板」，粘到 USB CDC 控制台执行；页面 2s 轮询会把注入效果直接画回上面的面板 ——
  即点即复制、即注入、即看结果，但**不假装命令已执行**；
- 未来 `dagu-diagd` 若在 `/api/health` 里显式声明命令通道路径（`cmd` / `console` / `caps.cmd` 为字符串），
  页面会自动改为 POST 直执行并回显其输出，无需改前端。

## 系统日志模块（`#logs`）

| 页签 | 能力 |
|---|---|
| 内核日志 KLOG | 拉取最新 / 增量追加 / 自动跟流(2s) / 关键字过滤 / 清空 / 下载 `.log` |
| 崩溃日志 `.ips` | 列表 + 点击预览 + 下载 |
| 全部节点 | 全量节点表 + 搜索（零额外接口） |

性能约束：文本区**最多保留 800 行**；`onHide()`（切页 / 页面隐藏）停止跟流定时器并
`abort` 所有未完成请求；服务不可达时页签顶部显示一行提示与「重试 / 停止服务」。

## 路由

| 路由 | 说明 |
|---|---|
| `/` `/css/*` `/js/*` | 静态文件，`Cache-Control: no-cache` |
| `/api/videos` | `[{name,size,url}]`，扫 `--videos` 下 mp4/mov/webm/mkv |
| `/videos/<f>`、`/<f>.mp4` | 视频流，完整 Range → `206` + `Accept-Ranges` + `Content-Range` |
| `/encode-test.html`、`/diag-h264.html` | `302 → /#encode` |
| `POST /__log` | 追加 `[HH:MM:SS.mmm] <ip> <body>` 到 `--log-file`，204 |
| `/api/ping` | `{"ok":true,"ts":ms}` |
| `/api/speed/down?mb=16` | 流式下发 1..64 MiB，256 KiB 块 |
| `POST /api/speed/up` | 丢弃 Content-Length 字节，返回 `{"bytes":N,"ms":elapsed}` |
| `/api/telemetry` | 恒为 `{"connected":false,"reason":"use local 127.0.0.1:8766"}`（远端已不持有串口） |
| `/ca.crt` | 本地 Root CA（`application/x-x509-ca-cert`），HTTP/HTTPS 双通 |

前端模块接口不变：

```html
<script src="/js/hw-store.js"></script>
<script src="/js/app.js"></script>
<script src="/js/mod-video.js"></script>
<script src="/js/mod-hardware.js"></script>
<script src="/js/mod-logs.js"></script>
```

```js
DaguLab.registerModule({ id, name, icon, driver, order, card, mount, onShow, onHide });
DaguLab.log('decode', '帧 2136', 'pass');          // info|pass|ok|warn|err|error
DaguLab.setStatus('decode', 'pass', '4K60');
DaguLab.navigate('encode');
DaguLab.getTelemetry();                            // 最新 tele（离线时 connected:false）
DaguLab.getHw();                                   // HwStore 标准硬件对象
DaguLab.onHw('power', function (p) { ... });       // 单域订阅（脏检查，返回取消函数）
var off = DaguLab.onTelemetry(function (t) {});    // 推模式，零轮询；off() 取消
DaguLab.getHardwareProfile();                      // 合并后的硬件档案
DaguLab.onHardwareProfile(function (h) {});        // 档案变化回调
DaguLab.nodesPanel(hostEl);                        // 节点/掩码/写入面板（可复用）
DaguLab.getAgentUrl();                             // 当前本机代理 URL
DaguLab.agentFetch('/api/nodes', {timeout:1500, ctrl});   // 统一超时/无 credentials
DaguLab.reconnectTelemetry();                      // 立即重连（清退避）
DaguLab.openNodes();                               // 全部节点表
DaguLab.download('a.log', text);
DaguLab.getCapabilities(); DaguLab.onCapabilities(fn);
DaguLab.toast('已复制'); DaguLab.openSheet(title, html, [{label, fn, pri, close}]);
```

已注册路由：`#home` `#decode` `#encode` `#gpu` `#audio` `#touch` `#sensors` `#logs` `#wifi` `#caps`。
未知 hash 回落 `#home`；`caps` 内置在 `app.js`（WebGL2 / WebCodecs / MediaRecorder / 能力表）。

**前端零空转**：遥测走 `onTelemetry` 推模式并做脏检查（值不变不写 DOM）；页面切后台停止轮询与跟流
并调用当前模块 `onHide()`；`mem.free_mb < 400` 时内存格与面板标题转橙（Jetsam 预警）。

## 注意

- **WebCodecs 需要安全上下文**：`http://127.0.0.1` 可用；iPad 经局域网 `http://<ip>:8765`
  访问时 `VideoEncoder/VideoDecoder` 不可用（能力矩阵显示 `—`），需要 HTTPS 或改用 `<video>` 路径。
- 若 `127.0.0.1:8766` 无进程，页面会安静降级（单行提示 + `--`），这是默认预期行为；
  Android 浏览器本身没有本机采集进程时即处于该状态。
- 端口 8765 若被旧 `video_test_server.py` 占用，先停旧进程再启动。
