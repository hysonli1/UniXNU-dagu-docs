# DaguDiag — JSON 配置驱动的 dagu 诊断 App

一套 SwiftUI 源码，同时编译为 **macOS 14+** 与 **iPadOS / iOS 17+** 原生 App。零第三方依赖，只用系统
SwiftUI + Foundation（折线图用 `Canvas` 手绘，不依赖 Swift Charts）。

App 通过 `dagu-diagd`（默认 `http://127.0.0.1:8766`）读取 HWMonitor 节点，所有 JSON 配置来自
`dagu.app/1` schema；默认配置开箱即用覆盖 GPU、CPU 三簇频点/负载、壳温与传感器、电池/充电、背光、
HWMonitor 掩码、diagd 停止、klog 与全部节点浏览器。

## 目录结构

```
dagu-diag-app/
├── Sources/
│   ├── Core/
│   │   ├── Schema.swift        dagu.app/1 配置模型、校验、MetricSpec、JSONValue、POST 白名单常量
│   │   ├── HwStore.swift       /api/nodes + /api/list + /api/mask 轮询/解析、历史环形队列、格式化、
│   │   │                       POST 网关、日志增量状态机 KernelLogState
│   │   └── ConfigLoader.swift  配置优先级、CLI --config、mtime 热重载、粘贴/设置覆盖
│   └── App/
│       ├── DaguDiagApp.swift   @main、NavigationSplitView / TabView、状态栏、设置 Sheet
│       └── WidgetViews.swift   8 类组件视图（card/chart/segmented/slider/toggle/action/log/grid）
├── Resources/
│   ├── default-config.json     内置默认配置（Bundle 兜底）
│   └── DaguDiag.entitlements   iOS 签名用：仅 com.apple.private.security.no-container
├── Tests/CoreTests.swift       host 单测（无网络、无 UI）
├── build.py                    纯 CLI 双端构建 + 4K 签名 + 打包 + 单测
├── README.md
└── build/                      生成物（不手工编辑）
    ├── tests/CoreTests
    ├── macos/DaguDiag.app + manifest.json
    └── ios/DaguDiag.app + DaguDiag.ipa + manifest.json
```

## 构建与验证（纯命令行）

在 `dagu-diag-app/` 目录下：

```bash
python3 build.py --test            # 编译并运行 Tests/CoreTests.swift（会先 ad-hoc 签名可执行文件）
python3 build.py --target macos    # macOS SDK → build/macos/DaguDiag.app（ad-hoc 签名）
python3 build.py --target ios      # iPhoneOS SDK → 4K 签名 .app + .ipa + manifest.json
python3 build.py --target all      # 双端一起编
python3 build.py --test --target all
```

环境：Xcode 16.4 / Swift 6.1.2 / macOS 15.5 SDK / iPhoneOS 18.5 SDK（Intel x86_64 已验证；
脚本自动取 host 架构，macOS 目标为 `<arch>-apple-macos14.0`，iOS 目标固定
`arm64-apple-ios17.0`）。脚本只在 `dagu-diag-app/build/` 内写入，不执行 git / fastboot / 设备命令。

### iOS 4K 签名与 manifest

`--target ios` 依次执行：

- `swiftc -swift-version 5 -parse-as-library -O -target arm64-apple-ios17.0`（iPhoneOS SDK），
  链接 `SwiftUI / UIKit / Foundation / Combine / UniformTypeIdentifiers`；
- 组装 `DaguDiag.app`：`DaguDiag`（0755）、`Info.plist`（`plutil -convert binary1`，0644）、
  `default-config.json`（0644）；`UIDeviceFamily = [1, 2]`（iPhone + iPad），`MinimumOSVersion=17.0`；
- `codesign --force --sign - --pagesize 4096 --identifier org.unixnu.dagudiag --entitlements
  Resources/DaguDiag.entitlements build/ios/DaguDiag.app`；
- 强校验：`codesign --verify --strict`，`codesign --display --verbose=4` 必须打印
  `Page size=4096` 与 `Format=app bundle with Mach-O thin (arm64)`；从 Mach-O 的 CodeDirectory
  自行计算 CDHash，与 `codesign` 打印的 `CDHash` 及 identifier 交叉比对；回读签名后的
  entitlements；
- 回读 bundle CDHash 写入 `build/ios/manifest.json`（包含 `cdhash`、`cdhash_full`、`page_size`、
  `entitlements`、`files[]` 的 sha256、`ipa_info` 等）；`cdhash` 即 trust cache / 安装侧要用的值；
- 打包 `build/ios/DaguDiag.ipa`（`Payload/DaguDiag.app/...`，保留可执行位），并校验 IPA 内
  可执行文件字节与已签名 bundle 一致。

`com.apple.private.security.no-container` 与 `dagu-diagd` / DaguLab 相同，用于在设备上读取
`/var/mobile/Media/diag/app-config.json`。脚本本身不安装 App，也不改 trust cache。

### macOS

`--target macos` 用 macOS SDK 编出 `build/macos/DaguDiag.app/Contents/MacOS/DaguDiag`，资源放到
`Contents/Resources/default-config.json`，`codesign --force --sign - --identifier org.unixnu.dagudiag`
ad-hoc 签名并验证；CDHash 写入 `build/macos/manifest.json`。可直接
`open build/macos/DaguDiag.app` 运行，或用 `--args --config <path>` 指定配置。

## 配置优先级与热重载

从高到低：

1. macOS CLI：`--config <path>` 或 `--config=<path>`（仅 macOS；iOS 忽略）；
2. 外部覆盖文件（不存在则跳过）：
   - iOS/iPadOS：`/var/mobile/Media/diag/app-config.json` → `<App Documents>/app-config.json`
   - macOS：`~/.dagu-diag-app/config.json`
3. App Bundle 内置 `default-config.json`（macOS 在 `Contents/Resources/`，iOS 在 bundle 根）。

某来源存在但 JSON 非法时不会“炸掉”App：记录 warning 并回退到下一来源，错误显示在顶部状态栏。
所有来源都不存在或都不可解析时，用内置兜底配置打开并显示错误。

热重载：

- 顶部状态栏：绿/红连接点、设备端点、当前配置来源、错误/会话覆盖提示、一键 **Reload Config**
  （圆形箭头，丢弃会话覆盖并重新按优先级解析）、**设置**（齿轮）。
- **mtime 自动刷新**：`ConfigStore` 每秒计算 CLI + 覆盖文件的 mtime/size 指纹；文件新增/修改后
  自动重新 resolve，刷新标签页和组件（`generation` 作为视图重建键），状态栏显示新来源/警告。
  通过 CLI 指定的文件变化也会触发。写入内置 bundle 资源不会触发热重载。
- 设置 Sheet 可改 `agent.base` URL、`pollMs`、`offlineBackoffMs`（本次会话生效；在 macOS 上
  base 会同时写入 `base` 与 `macBase`，保证 `effectiveBase()` 使用它）；可“从文件导入…”或粘贴
  JSON，点“预览”显示标题、标签/组件数与类型统计（解析/校验失败会显示具体错误），再“应用到本次
  会话”或“保存为覆盖配置”（校验后写到第一个可写的覆盖路径，并按正常优先级重载）。
- 会话覆盖（设置/粘贴）用 `isPinned` 标记；之后任何被监听文件发生变化时，文件配置会重新接管
  （清除 pin）。应用/保存覆盖后状态栏显示“会话覆盖”。

## `dagu.app/1` JSON Schema

```json
{
  "schema": "dagu.app/1",
  "title": "DaguDiag",
  "agent": {
    "base": "http://127.0.0.1:8766",
    "macBase": "http://127.0.0.1:8766",
    "pollMs": 1000,
    "offlineBackoffMs": 15000
  },
  "tabs": [
    {
      "id": "overview",
      "title": "总览",
      "icon": "gauge",
      "widgets": [ { "type": "card", "path": "gpu.model", "title": "GPU" } ]
    }
  ]
}
```

顶层字段：`schema` 必须为 `dagu.app/1`；`title` 非空；`tabs` 非空。`agent`：
`base` 为 http(s) URL；`macBase` 可选（macOS 上非空时优先于 `base`）；`pollMs` 默认 1000（100..600000）；
`offlineBackoffMs` 默认 15000（1000..3600000）。离线一次轮询失败后，HwStore 等
`offlineBackoffMs` 再重试；连接恢复后回到 `pollMs`。`tabs[].id` 可选（重复会校验报错）；`icon`
为 SF Symbol 名（缺省 `square.grid.2x2`）。`tabs[].widgets` 按顺序渲染，连续 `card` 自动排成
自适应网格，其他组件占满整行。

### 组件（`type`）

所有 widget 支持 `title`；`id` 可选。各类型字段：

| type | 字段 | 说明 |
|---|---|---|
| `card` | `path`（必填）, `unit`, `scale`, `metrics[]`, `warnAbove`, `critAbove` | 主值 + 副指标。`metrics` 项为 `"path"`、`"path|unit"` 或 `"path|scale|unit"`（如 `"perf.vskin_mc|0.001|°C"`：mC→°C）。`scale` 非 1 时按比例换算并格式化（最多 2 位小数，去尾零）；阈值比较的是换算后的值，`>=warnAbove` 橙、`>=critAbove` 红。缺失值固定 `—`。 |
| `chart` | `series[]`（必填）, `window`, `unit`, `scale`, `height` | 多序列实时滚动折线图（`Canvas`）。`series` 项：`{"path","label","color"}`，`color` 为 `#RRGGBB` 或 `#RRGGBBAA`；`window` 默认 60（至少 2）；`height` 默认 160；`scale` 用于所有序列。图例含颜色、label 与当前值。 |
| `segmented` | `target`（`mask`/`node`）, `group` 或 `path`, `options[]`, `title` | `target=mask`：`group` + 选项 `bit`（1..255），当前掩码来自 `GET /api/mask`，点击做 `mask ^ bit` 后 `POST /api/mask`（保留其他位，可多选）；`target=node`：`path` + 选项 `value`（字符串/数字），当前值等于某选项即高亮，点击 `POST /api/node`。不写 `target` 时：有 `group` 视为 mask，否则 node。 |
| `slider` | `path`（必填）, `min`, `max`, `maxPath`, `step`, `debounceMs`, `title` | 实时读写滑块。上限优先取 `maxPath` 指向节点的数值，再回退 `max`（默认 2047）；拖动时本地即时显示，按 `debounceMs`（默认 180）防抖，松手立即 `POST /api/node`；缺失节点时禁用并显示 `—`。例如背光：`path=disp.bl.level, maxPath=disp.bl.max`。 |
| `toggle` | `path`（必填）, `title` | 读写 0/1 节点：开关状态取节点值，切换发 `POST /api/node` `value="1"`/`"0"`（乐观显示，失败回滚并显示错误）；节点缺失时禁用。 |
| `action` | `path`（必填，白名单）, `body`, `confirm`, `confirmTitle`, `confirmText`, `label`, `title` | 动作按钮。`path` 只能是 `/api/node`、`/api/mask`、`/api/stop`；`/api/node` 的 `body` 为 `{"path":"...","value":"..."}`，`/api/mask` 为 `{"group":"...","mask":3}`；`confirm:true` 时先弹确认框。`/api/stop` 成功后本 App 立即转离线。 |
| `log` | `source`（默认 klog）, `max`（字节 1..65536，默认 16384）, `pollMs`（>=100，默认 1000）, `maxLines`（默认 2000）, `height`（默认 280） | 增量拉取 `/api/logs/kernel?source=&cursor=&max=`：首次 `cursor=tail`，之后用响应 `next`；支持暂停/继续、清空（保留 cursor）、关键字过滤（大小写不敏感）与复制（复制当前过滤结果）。 |
| `grid` | `title` | 全部节点浏览器：用 `/api/list` + `/api/nodes`，按 path/group/unit 搜索，按 group 与 perms（`r`/`rw`/`w`）过滤；显示 path、当前值、group、unit、perms、level、enabled；带刷新按钮。 |

### 加载与校验细节

- App 对 `/api/nodes`、`/api/list`、`/api/mask` 每个轮询周期抓一次（`HwStore.refreshOnce`）。
  `/api/nodes` 优先取 `nodes[].value`（保留 diagd 的原始字符串），缺失时用 `map` 兜底；空字符串视为
  缺失。`/api/list` 提供 unit/group/perms/level/enabled 目录；`/api/mask` 提供各 group 掩码。
- 离线（传输错误）时当前值全部清空并显示 `—`，但历史采样保留；历史每个节点上限 `historyLimit`
  （默认 240，单测会调小验证截断），每个快照为数值节点追加一个采样；`chart` 取最近 `window` 个。
- 缺失值不伪造：`formattedValue` 一律返回 `—`（不带单位）。非数值字符串按原样显示。
- `POST` 白名单：所有写操作（滑块、开关、分段、动作、停止）都经过 `DaguAPI.validatePOST` +
  `DaguAPI.makePOSTRequest` 双重校验；动作在配置校验阶段还会检查 `body` 合法性，非白名单 action 路径
  整个配置会被拒绝。字段限制对齐 `dagu-diagd`（写字段 1..48 字节、无空白/控制字符；mask 0..255；
  log source 1..15 个 `[A-Za-z0-9._-]`）。
- 默认配置的“控制”Tab 含 sensor / gpu / perf 掩码分段，并额外带 cpu 掩码（CPU 负载节点
  `cpu.{0,4,7}.busy_pct` 是 DETAIL，开启 cpu DETAIL 后才会出现；未开启时显示 `—`）以及需要确认的
  `停止 dagu-diagd`。
- 默认总览 Tab 的所有温度指标用 `|0.001|°C` 或 `scale:0.001, unit:"°C"`（`perf.vskin_mc`、
  `sensor.adc.*`、`sensor.tsens.*`）；电池温度 `power.battery.temp_deci_c` 用 `0.1` 换算；电池 SOC
  显示 `%`；背光滑块上限跟随 `disp.bl.max`。
- 文件派生的最小配置只需 `schema`、`title`、`agent.base`、`tabs`（`agent.pollMs` /
  `offlineBackoffMs` 可省略取默认；`tabs[].widgets[].type` 必填；每个 widget 的必填字段见上表）。

## 单元测试（`--test`）

`Tests/CoreTests.swift` 直接 `import`（同模块编译）`Sources/Core/*.swift`，不联网、不依赖 UI；
`build.py --test` 编译为 `build/tests/CoreTests`，先 `codesign --force --sign -` 再执行。覆盖：

- 默认 `default-config.json` 解析/校验：4 个 Tab、全部核心节点路径、温度 0.001/电池 0.1 换算、
  三簇折线、背光上限节点、掩码 bits 1/2/4、停止确认、日志源；
- 完整 schema：全部 8 种组件、mask/node 两种 segmented、action body、toggle、`JSONEncoder`
  往返一致、`MetricSpec` 的 `path|unit` / `path|scale|unit` / 非法输入、`agent` 默认值；
- 配置校验拒绝：错误 schema、非白名单 action 路径、未知 widget type、`pollMs<100`、mask>255、
  card 非法 metric；
- 配置优先级：CLI > 覆盖 > 内置；损坏的 CLI 回退并带 warning；缺失 CLI、缺失覆盖跳过；
  覆盖删除后回退内置；无来源抛错；`ConfigStore` 的会话覆盖、agent 覆盖、失效粘贴 JSON、重载恢复；
- `/api/nodes`：`nodes[]` 与 `map` 兜底、组/单位、数值缩放、一级格式、缺节点 `—`、`ok:false`
  清空值并记录错误、离线清空值、历史队列按 `historyLimit` 截断与窗口后缀、节点消失后历史保留；
- `/api/list`：perms/level/enabled/unit/group；`/api/mask`：掩码解析与 `^ bit` 位翻转；
- POST 白名单与请求体：允许 3 个路径、拒绝 `/api/health` 等；node 字段空白/布尔/非对象拒绝；
  mask 0..255 与整数校验；`makePOSTRequest` 再次拦截；URL 拼接（含前缀与 log query）；
  `HwStore.performAction` 对非白名单路径在网络前拒绝；
- 内核日志状态机：`tail → next` 游标、分块/半行拼接、环形截断 `maxLines`、关键字过滤、清空保留
  cursor、丢失字节累计、错误记录、响应 JSON 解码。

当前基线（本机实测）：**170 checks passed, 0 failed**。

## 已验证的本机构建结果（参考）

- `--test`：`CoreTests: 170 passed, 0 failed`、`[test] PASS (CoreTests)`；
- `--target macos`：`build/macos/DaguDiag.app`，4 files，x86_64-apple-macos14.0，CDHash
  `88f3bbd74f80f64b5fdadc4fd25759257dcbeb73`（manifest 内），`codesign --verify --strict` 通过；
- `--target ios`：`build/ios/DaguDiag.app` + `build/ios/DaguDiag.ipa` + `build/ios/manifest.json`，
  `Identifier=org.unixnu.dagudiag`、`Format=app bundle with Mach-O thin (arm64)`、
  `Page size=4096`、`Signature=adhoc`，bundle CDHash
  `6b68f18f419fc2758d6bce4aefd2ef9f9f6682ee`（以实际重编后的 manifest 为准）。

CDHash 会随任何一次重编改变；设备侧请始终以最新 `build/ios/manifest.json` 的 `cdhash` 为准。
