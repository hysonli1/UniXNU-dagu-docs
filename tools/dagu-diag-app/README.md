# DaguDiag — JSON 配置驱动的 dagu 诊断 App

一套 SwiftUI 源码，同时编译为 **macOS 14+** 与 **iPadOS / iOS 17+** 原生 App。零第三方依赖，只用系统
SwiftUI + Foundation（折线图用 `Canvas` 手绘，不依赖 Swift Charts）。

App 通过 `dagu-diagd`（默认 `http://127.0.0.1:8766`）读取 HWMonitor 节点。默认配置使用
`dagu.app/2` schema（继续接受旧的 `dagu.app/1`）：极简「总览」首页展示 CPU 0..7 逐核频率/占用/温度
（4×2 网格）、GPU 与 Video 的频率/温度小折线、电源简报；「控制」保留背光、HWMonitor 掩码与停止
dagu-diagd；「全部节点」保留节点浏览器。默认不再包含 klog / crash 日志页、不自动拉取 `/api/logs/*`；
旧配置里的 `log` 组件仍可解析并按需工作。`/api/list` 中出现且未被 JSON 配置声明为独立页的分组会自动
生成「扩展: <Group>」Auto-Page，按节点元数据渲染 gauge/counter/Toggle/Slider/Segmented/值编辑控件。

## 目录结构

```
dagu-diag-app/
├── Sources/
│   ├── Core/
│   │   ├── Schema.swift        dagu.app/1+2 配置模型、校验、MetricSpec、JSONValue、POST 白名单常量、
│   │   │                       未知 widget type → .unknown 降级
│   │   ├── HwStore.swift       /api/nodes + /api/list（含 semantic/min/max/step/choices 元数据）
│   │   │                       + /api/mask 轮询/解析、历史与 counter 速率、格式化、POST 网关、
│   │   │                       旧版日志增量状态机 KernelLogState
│   │   ├── AutoPages.swift     Auto-Page 分组发现、元数据→控件映射、CPU/电源纯格式化助手
│   │   └── ConfigLoader.swift  本地(CLI/push-config) → 远端 /api/ui/config → Bundle 优先级、
│   │                           mtime 热重载、粘贴/设置覆盖
│   └── App/
│       ├── DaguDiagApp.swift   @main、NavigationSplitView / TabView、自动扩展页、状态栏、设置 Sheet
│       └── WidgetViews.swift   组件视图：card/chart/segmented/slider/toggle/action/log/grid +
│                               cpu_cores/spark_card/power_brief/auto_group + 未知占位卡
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

从高到低（`dagu.app/2` 三级加载）：

1. 本地覆写：macOS CLI `--config <path>` / `--config=<path>`（仅 macOS；iOS 忽略），以及
   `push-config` 写入的外部覆盖文件（不存在则跳过）：
   - iOS/iPadOS：`/var/mobile/Media/diag/app-config.json` → `<App Documents>/app-config.json`
   - macOS：`~/.dagu-diag-app/config.json`
2. 远端可选布局：`GET <agent 生效 base>/api/ui/config`（随当前 boot.img 配套）。仅当没有任何
   本地覆写文件成功解析且当前没有会话覆盖时才会请求；404、网络不可达或 JSON 非法时**静默回退**到
   下一级（保留当前配置，不显示红色错误）。
3. App Bundle 内置 `default-config.json`（macOS 在 `Contents/Resources/`，iOS 在 bundle 根）。

某本地来源存在但 JSON 非法时不会“炸掉”App：记录 warning 并回退到下一来源，错误显示在顶部状态栏。
所有来源都不存在或都不可解析时，用内置兜底配置打开并显示错误。点击顶部 Reload Config 会重新走
本地 → 远端（如适用）→ Bundle；远端成功后会以「远端 /api/ui/config (<base>)」标注来源。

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

## `dagu.app/2` JSON Schema（兼容 `dagu.app/1`）

```json
{
  "schema": "dagu.app/2",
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

顶层字段：`schema` 必须为 `dagu.app/2` 或 `dagu.app/1`；`title` 非空；`tabs` 非空。`tabs[]` 可选
`group` / `groups[]` 显式声明该页独占的分组（也接受 `id` 等于组名）；被声明的分组不会再生成自动页。
组件 `type` 若本版本不认识，不再拒绝整份配置，而是解码为 `.unknown(type)` 并由视图渲染柔和的降级
占位卡，保证向前兼容。`agent`：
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
| `log` | `source`（默认 klog）, `max`（字节 1..65536，默认 16384）, `pollMs`（>=100，默认 1000）, `maxLines`（默认 2000）, `height`（默认 280） | **旧版兼容组件**：增量拉取 `/api/logs/kernel?source=&cursor=&max=`：首次 `cursor=tail`，之后用响应 `next`；支持暂停/继续、清空（保留 cursor）、关键字过滤（大小写不敏感）与复制（复制当前过滤结果）。默认配置已移除 klog/crash 页，不会自动拉取日志。 |
| `grid` | `title` | 全部节点浏览器：用 `/api/list` + `/api/nodes`，按 path/group/unit 搜索，按 group 与 perms（`r`/`rw`/`w`）过滤；显示 path、当前值、group、unit、perms、level、enabled；带刷新按钮。 |
| `cpu_cores` | `title`, `cores`（默认 8，1..32；别名 `core_grid`）, `shellTempPath`（默认 `perf.vskin_mc`）, `shellTempScale`（默认 0.001）, `warnAbove`, `critAbove` | 紧凑 4×2 网格展示 CPU 0..7：核心名 + 簇标识 `S`/`G`/`P`（0..3 Silver / 4..6 Gold / 7+ Prime）、`cpu.N.freq_mhz`（`1.80 GHz` / `670 MHz`）、`cpu.N.busy_pct`（`22%`）、`sensor.tsens.cpuN`（mC→°C）；缺值显示 `—`。区块头显示 CPU 平均占用率 + 壳温（阈值着色）。 |
| `spark_card` | `title`, `path`（必填）, `unit`, `scale`, `metrics[]`, `chartPath`（默认 `path`）, `statusPath`, `window`（默认 60）, `color` | 大数值 + 副指标（同 `card` 的 `metrics` 语法）+ Canvas 迷你折线（`chartPath` 历史、`scale` 换算）。`statusPath` 节点为 1/true 显示「活跃」，否则「空闲/—」徽标（Video 用 `video.active`）。 |
| `power_brief` | `title`, `socPath`, `voltagePath`, `currentPath`, `tempPath`, `tempScale`（默认 0.1）, `powerPath` | 一行三格电源简报：电量（%）、功率（W）、电池温度（°C）。未配置 `powerPath` 时用 `voltage_mv × current_ma / 1e6` 推导功率（放电为负）；缺值 `—`。 |
| `auto_group` | `title`, `group`（必填） | 自动扩展页容器：渲染 `/api/list` 中该 group 的所有节点；一般由 Auto-Page 自动生成，无需手写。 |

### Auto-Page 与 `/api/list` 元数据

`/api/list` 的节点在既有 `path/group/unit/kind/perms/level/enabled` 之外，可选携带自描述元数据：
`semantic`（`gauge` / `counter` / `bool` / `range` / `enum`，未知值降级为 `.unknown`，缺失即旧版无元数据）、
`min` / `max` / `step`（数字或数字字符串）、`choices`（`[{"label":"…","value":…}]`，也兼容裸标量）。

App 每次拿到目录后比较所有 `group`：凡未被配置页显式声明（tab 的 `group` / `groups[]` / `id`）的分组
（如 `touch`、`audio`、`bt`、`wifi`、`perf`、`power` 等）在配置页之后自动追加 `扩展: <Group>` 页，
页面仅排序稳定、随目录刷新。仅被 mask 组件引用的 group 不算已声明页。自动页内按节点映射：

| 节点属性 | 控件 | 写回 |
|---|---|---|
| 只读 `semantic=counter` | 数值卡 + 相邻采样计算的 `/s` 实时速率 | 无 |
| 只读 `gauge` 或默认只读节点（含缺失/未知语义） | 简约数值卡，点按展开实时小折线 | 无 |
| 可写 `bool` | `Toggle` | `POST /api/node` |
| 可写 `range` 且 `min < max` | `Slider`（`step` 默认 1） | `POST /api/node` |
| 可写 `enum` 且 `choices` 非空 | `Segmented` 档位按钮 | `POST /api/node` |
| 可写但无可用元数据（含 `range` 缺 min/max） | 轻量值编辑 + 写入按钮 | `POST /api/node` |

### 加载与校验细节

- App 对 `/api/nodes`、`/api/list`、`/api/mask` 每个轮询周期抓一次（`HwStore.refreshOnce`）。
  `/api/nodes` 优先取 `nodes[].value`（保留 diagd 的原始字符串），缺失时用 `map` 兜底；空字符串视为
  缺失。`/api/list` 提供 unit/group/perms/level/enabled 目录与上述可选元数据；`/api/mask` 提供各 group 掩码。
- 可选 `GET <base>/api/ui/config` 由 `ConfigStore.refreshRemoteIfNeeded()` 在本地无有效覆写且无会话覆盖时
  请求；远端失败静默回退 Bundle。配置来源仍在状态栏显示。
- 离线（传输错误）时当前值全部清空并显示 `—`，但历史采样保留；历史每个节点上限 `historyLimit`
  （默认 240，单测会调小验证截断），每个快照为数值节点追加一个采样；`chart` 取最近 `window` 个。
- 缺失值不伪造：`formattedValue` 一律返回 `—`（不带单位）。非数值字符串按原样显示。
- `POST` 白名单：所有写操作（滑块、开关、分段、动作、停止）都经过 `DaguAPI.validatePOST` +
  `DaguAPI.makePOSTRequest` 双重校验；动作在配置校验阶段还会检查 `body` 合法性，非白名单 action 路径
  整个配置会被拒绝。字段限制对齐 `dagu-diagd`（写字段 1..48 字节、无空白/控制字符；mask 0..255；
  log source 1..15 个 `[A-Za-z0-9._-]`）。
- 默认配置的“控制”Tab 含背光滑块、sensor / gpu / perf / cpu 掩码分段以及需要确认的
  `停止 dagu-diagd`（CPU 负载节点 `cpu.N.busy_pct` 是 DETAIL，开启 cpu DETAIL 后才会出现；未开启时
  显示 `—`）。
- 默认总览的 CPU 温度 `sensor.tsens.cpuN`（mC）与 GPU/Video 温度 `sensor.tsens.{gpu,video}` 用
  `0.001` 换算为 °C；壳温 `perf.vskin_mc` 用 `0.001`；电池温度 `power.battery.temp_deci_c` 用 `0.1`
  换算；CPU 频率 MHz 在 ≥1000 时显示为 GHz；背光滑块上限跟随 `disp.bl.max`。
- 文件派生的最小配置只需 `schema`、`title`、`agent.base`、`tabs`（`agent.pollMs` /
  `offlineBackoffMs` 可省略取默认；`tabs[].widgets[].type` 必填；每个 widget 的必填字段见上表）。

## 单元测试（`--test`）

`Tests/CoreTests.swift` 直接 `import`（同模块编译）`Sources/Core/*.swift`，不联网、不依赖 UI；
`build.py --test` 编译为 `build/tests/CoreTests`，先 `codesign --force --sign -` 再执行。覆盖：

- 默认 `default-config.json` 解析/校验：3 个 Tab、全部核心节点路径（CPU 0..7）、无 klog/log 页、
  CPU 0..7 网格与壳温/GPU/Video/电源简报配置、温度 0.001/电池 0.1 换算、背光上限节点、掩码
  bits 1/2/4、停止确认；
- 完整 schema：`dagu.app/2` 与 `dagu.app/1` 均接受、全部 12 种已知组件、mask/node 两种 segmented、
  action body、toggle、`JSONEncoder` 往返一致、`MetricSpec` 的 `path|unit` / `path|scale|unit` /
  非法输入、`agent` 默认值、CPU/电源纯格式化助手；
- 组件级容错：未知 widget type 解码为 `.unknown(raw)` 且保留标题/兄弟组件、可往返编码；
- 配置校验拒绝：错误 schema（`dagu.app/3`）、非白名单 action 路径、`pollMs<100`、mask>255、
  card 非法 metric、`cpu_cores` 非法 cores/shellTempPath、`auto_group` 缺 group、`power_brief` 非法路径；
- 配置优先级：CLI > 覆盖 > 远端 `/api/ui/config` > 内置；损坏的 CLI 回退并带 warning；缺失 CLI、
  缺失覆盖跳过；覆盖删除后回退内置；无来源抛错；远端成功覆盖 Bundle 且来源标注 `/api/ui/config`；
  远端 404/网络错误/非法 JSON 静默回退（不写 `lastError`）；本地 push-config 有效时不请求远端；
  本地覆写损坏时继续尝试远端；`ConfigStore` 的会话覆盖、agent 覆盖、失效粘贴 JSON、重载恢复；
- `/api/nodes`：`nodes[]` 与 `map` 兜底、组/单位、数值缩放、一级格式、缺节点 `—`、`ok:false`
  清空值并记录错误、离线清空值、历史队列按 `historyLimit` 截断与窗口后缀、节点消失后历史保留；
- `/api/list`：perms/level/enabled/unit/group + 可选 `semantic/min/max/step/choices` 元数据与未知语义
  降级；`/api/mask`：掩码解析与 `^ bit` 位翻转；
- Auto-Page：未声明分组自动生成（含 touch/audio/bt/wifi/perf/power 等新分组）、`group`/`groups[]`/`id`
  声明抑制自动页、mask 引用不抑制、元数据→控件映射规则（gauge/counter/bool/range/enum/无元数据 editor
  与退化情形）、counter `/s` 速率计算与标签；
- POST 白名单与请求体：允许 3 个路径、拒绝 `/api/health` 等；node 字段空白/布尔/非对象拒绝；
  mask 0..255 与整数校验；`makePOSTRequest` 再次拦截；URL 拼接（含前缀与 log query）；
  `HwStore.performAction` 对非白名单路径在网络前拒绝；
- 内核日志状态机：`tail → next` 游标、分块/半行拼接、环形截断 `maxLines`、关键字过滤、清空保留
  cursor、丢失字节累计、错误记录、响应 JSON 解码。

当前基线（本机实测）：**270 checks passed, 0 failed**。

## 已验证的本机构建结果（参考）

- `--test`：`CoreTests: 270 passed, 0 failed`、`[test] PASS (CoreTests)`；
- `--target macos`：`build/macos/DaguDiag.app`，4 files，x86_64-apple-macos14.0，CDHash
  `86525922e1092bf768811eeb383a86e66343c601`（manifest 内），`codesign --verify --strict` 通过；
- `--target ios`：`build/ios/DaguDiag.app` + `build/ios/DaguDiag.ipa` + `build/ios/manifest.json`，
  `Identifier=org.unixnu.dagudiag`、`Format=app bundle with Mach-O thin (arm64)`、
  `Page size=4096`、`Signature=adhoc`，bundle CDHash
  `16ce2045e66372073977bf7f5f51d9d90085bfc1`（以实际重编后的 manifest 为准）。

CDHash 会随任何一次重编改变；设备侧请始终以最新 `build/ios/manifest.json` 的 `cdhash` 为准。
