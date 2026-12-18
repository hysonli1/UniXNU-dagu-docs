# dagu-install.py —— 类 `adb install` 的 USB 安装 / JSON 配置推送工具

宿主侧（macOS）工具：把签好 4 KiB 页的 `.app`/`.ipa` 通过 USB 铺到设备 `diag/_stage/<bundle_id>/`，
再让设备上的 `dagu-diagd` 注册进 trust cache 并落盘；另外提供 `uninstall` / `list` 与 0.5 s 热更新的
`push-config`。

- **零外部非标准 Python 依赖**：本脚本只用标准库。设备通道复用本仓已验证的三件套——
  `pymobiledevice3`（AFC 推文件）、`iproxy`（本地隧道）、`codesign --pagesize 4096`（ad-hoc 签名）。
- **绝不原地改用户 bundle**：`.app` 先复制、`.ipa` 先解包到私有临时目录；失败时保留临时目录与设备端
  staging，方便排障。

## 常用命令

```bash
# 1) 安装（.app 或 .ipa 都行；默认 overwrite、tc_type=0x10、本地端口 18766 -> 设备 8766）
python3 _work/tools/dagu-install/dagu-install.py install build/MyApp.app
python3 _work/tools/dagu-install/dagu-install.py install build/MyApp.ipa --no-overwrite
python3 _work/tools/dagu-install/dagu-install.py install MyApp.app --tc-type 0x10 --port 18766 \
        --entitlements MyApp.entitlements
python3 _work/tools/dagu-install/dagu-install.py install MyApp.app --keep-work   # 成功后保留已签名副本

# 2) 卸载 / 列表
python3 _work/tools/dagu-install/dagu-install.py uninstall com.example.myapp
python3 _work/tools/dagu-install/dagu-install.py list

# 3) 推送 JSON 配置（本地严格校验语法，再经 AFC 写 /var/mobile/Media/<remote>）
python3 _work/tools/dagu-install/dagu-install.py push-config my-config.json
python3 _work/tools/dagu-install/dagu-install.py push-config my-config.json \
        --remote diag/app-config.json

# 4) 离线自测（不碰真机：真实 codesign/plutil/Mach-O 解析/manifest/ipa/JSON 校验）
python3 _work/tools/dagu-install/dagu-install.py --self-test
```

所有子命令都支持 `--udid <UDID>`（默认取唯一连接设备）。`install` 另支持 `--keep-work`。

## install 的执行顺序（每一步都是硬门禁）

1. **取 bundle**：`.ipa` → `unzip Payload/*.app`（拒绝绝对路径 / `..` / 反斜杠，zip-slip 直接报错）；
   `.app` → 复制到临时目录（符号链接展平为普通文件）。多个 `Payload/*.app` 视为歧义，要求直接传 `.app`。
2. **校验**：`Info.plist` 存在且可解析；`CFBundleIdentifier` 合法（`^[A-Za-z0-9][A-Za-z0-9._-]{0,199}$`）；
   `CFBundleExecutable` 是 bundle 内真实存在的纯文件名。
3. **规范化**：`plutil -convert binary1` + `chmod 0644`，并回读确认是 `bplist00` 且仍是字典。
4. **4 KiB ad-hoc 签名**：先给 bundle 内**所有**嵌入式 dylib/framework 签
   `codesign --force --sign - --pagesize 4096`（framework 先按 bundle 签，失败再签其可执行文件），
   再整体签 `.app`：`codesign --force --sign - --pagesize 4096 --identifier <bundle_id>
   --entitlements <plist>`，最后 `codesign --verify --strict`。
   默认 entitlements 自动生成，仅含 `com.apple.private.security.no-container = true`。
5. **CDHash 回读**：遍历 bundle 内全部 Mach-O（`0xfeedfacf` / `0xcffaedfe` / `0xcafebabe`），
   自己解析 `LC_CODE_SIGNATURE` → CodeDirectory（多哈希槽取最强，SIG 的 CDHash 按该槽算法计算后截 20 B），
   **硬断言 `pageSize == 4096`**；再用 `codesign --display --verbose=4` 交叉校验主 bundle 的 CDHash、
   `Page size`、`Identifier` 与已签 entitlements。
6. **生成 manifest.json**（`dagu-diagd` 契约，`path` 均为 bundle 相对 POSIX 路径）：
   ```json
   {"bundle_id": "com.example.myapp",
    "app_name": "MyApp",
    "files":    [{"path": "MyApp", "mode": 493, "sha256": "<64 hex>"}],
    "cdhashes": [{"path": "MyApp", "cdhash": "<40 hex>", "category": 0}]}
   ```
   `mode` 是十进制整数：`493` = `0755`（Mach-O），`420` = `0644`（普通文件）；`app_name` 是 `.app` 去后缀名。
7. **设备通道**：AFC 确保 `diag/enable` 存在（launchd 的 `PathState` 才会拉起 `dagu-diagd`；配对记录
   走 `PlistUsbmuxLockdownClient.save_pair_record` 补丁 + `/tmp/dagu-pair-cache` 落盘），
   复用已就绪的隧道或临时拉起 `iproxy <port> 8766` 并轮询 `/api/health`；
   **退出时只关自己拉起的那个 `iproxy`**。
8. **铺 staging**：`diag/_stage/<bundle_id>/` 先清空再逐文件写入 bundle 树 + `manifest.json`
   （AFC 根是 `/var/mobile/Media`，所以设备端绝对路径是 `/var/mobile/Media/diag/_stage/...`）。
9. **触发安装**：`POST http://127.0.0.1:<port>/api/app/install`，body 远小于 2048 B：
   ```json
   {"bundle_id": "com.example.myapp", "stage": "diag/_stage/com.example.myapp",
    "overwrite": true, "tc_type": 16}
   ```
   `--no-overwrite` 时 `overwrite=false`；`--tc-type` 接受 `0x10` 或 `16`。
10. **报告**：bundle_id、安装路径、注入的 CDHash 数量、`registered` 状态、staging 文件数、daemon pid/版本。
    设备返回错误时打印设备端 `error` 字段，并**保留设备端 staging**（不清目录），本地已签名副本也保留并打印路径。

## 设备端契约（`dagu-diagd`）

| 路由 | 请求 | 期望响应 |
|---|---|---|
| `POST /api/app/install` | 上面的 JSON | `{"ok":true, "path":..., "registered":true, "cdhashes":N}`（字段名可选，脚本会做容错读取） |
| `POST /api/app/uninstall` | `{"bundle_id": "..."}` | `{"ok":true, ...}` |
| `GET /api/app/list` | 无 | `{"ok":true, "apps":[{...}]}`（每条里有什么列就打印什么列） |

路由不存在时 daemon 会回 `{"ok":false,"error":"no such endpoint"}`——脚本会原样打印该 `error`，
说明**设备端还没实现该路由**，而不是宿主侧失败。

## 自测覆盖（`--self-test`，76 项检查，全离线）

- 用本机 `clang` 编 arm64 静态可执行（`-platform_version ios,17.0,17.0`，否则 codesign 只出 SHA-1）
  + 一个原生 dylib + 一个 `.framework`，走**真实** `plutil` / `codesign --pagesize 4096` / `--verify --strict`。
- 回读每个 Mach-O 的 CodeDirectory（CDHash 40 hex、pageSize 4096、identifier 非空），
  并与 `codesign --display --verbose=4` 的 `CDHash`/`Page size`/`Identifier` 逐项比对。
- `manifest.json` 全字段：顶层键、`files` 三项、`cdhashes` 三项、`mode` 与磁盘实际权限一致、
  `sha256` 重算一致、`category == 0`、JSON round-trip。
- 拒绝类用例：缺 `Info.plist`、空 `CFBundleIdentifier`、`CFBundleExecutable` 不存在、
  非 Mach-O 缓冲区、未签名 Mach-O、16 KiB CodeDirectory 页、zip-slip 成员、
  非法 JSON、`..` 远程路径、空远程路径。
- `.ipa` 打包 → 解包 round-trip（文件数/可执行字节/Info.plist 哈希不变）；
  `install` body < 2048 B；`/api/app/list` 表格渲染。
- 隧道复用：本地起一个假 `/api/health`（回环 HTTP 服务），`ensure_device_channel` 必须**直接复用**
  已有隧道（返回 `None` 进程句柄，不 spawn `iproxy`、不碰 AFC），关闭后再探必须探不到。

## 依赖与环境变量

| 需要 | 说明 |
|---|---|
| `pymobiledevice3` | 默认找 `/Users/lihaisong/Desktop/work/unixnu/tools/pmd3-venv/bin/pymobiledevice3`；`USB_PMD3=/path/to/pymobiledevice3` 覆盖，或放进 `PATH` |
| `iproxy` | libimobiledevice；默认找 `/usr/local/bin`、`/opt/homebrew/bin`、`/usr/bin`；`IPROXY=/path/to/iproxy` 覆盖 |
| `codesign` / `plutil` / `clang` | Xcode Command Line Tools（`clang` 仅 `--self-test` 需要） |
| 端口 | 默认本地 `18766` → 设备 `8766`；端口被别的转发器占用时换 `--port` |

## 限制与排障

- 只处理 **64 位小端** Mach-O；32 位 / 大端 / "看着像 fat 其实是 Java class" 的文件会被跳过并在报告里
  `warn:` 一行（不影响安装）。
- `.ipa` 只接受**单个** `Payload/*.app`。
- `--self-test` 的 `.app` 是宿主产物（arm64 可执行 + 原生 dylib/framework），只验证宿主侧逻辑，
  不校验 iOS SDK 可用性。
- 失败时的三条线索：`error:`（设备端原话）、`stage:`（设备上保留的 staging 路径）、`work:`（本地已签名副本路径）。
- 手工排障可用 `_work/tools/monitor/dagu-diagctl status` / `proxy` 看 `diag/enable` 与 `8766` 隧道。
- 退出码：`0` 成功；`1` 业务/设备失败；`2` 命令行用法错误。
