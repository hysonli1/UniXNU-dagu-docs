# `floor-detail-visible.patch`：注入点、要加什么、验证方式

配套补丁：`_work/patches-proposed/floor-detail-visible.patch`（`git apply` 可用，`a/` `b/` 前缀，
路径 `drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm`）。

## 0. 补丁做什么

把唯一一条「设备没建出来」的日志从 **40 字符**（只剩固定前缀）改成**全文**，走**现有的**逐字符通道：

```diff
-            char text[64];
-            snprintf(text, sizeof text, "PUB no device: %.40s", nmb_last_error());
-            streamText(*gpu, text);
+            char text[256];
+            snprintf(text, sizeof text, "PUB no device: %s", nmb_last_error());
+            for (const char *line = text; *line; line += 63) streamText(*gpu, line);
```

- 必须同时放大 `text[64]`：只改 `%.40s` 精度而不改 buffer，`snprintf` 仍会在 63 字符处截断
  （`UniXNU/drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm:742-743`）。
- 不改 `streamText`：它每条 63 字符（`UniXNU/drivers/AdrenoMetal/NativeAdrenoUserTest.h:190`），
  按 63 字节切片连续发多行即可 ⇒ **补丁只碰 1 个文件**。
- `text[256]` 覆盖实测最长一条（单缺项 floor 拒绝 = 201 字符；见报告 §4.3）。
- 成本（实测）：逐字符通道 ≈192 ms/字符（语料 pid=235 的 55 字符用 10.55 s）⇒ 201 字符 ≈ 38 s。
  嫌长就把 `text[256]` 改成 `text[128]`（2 行、≈24 s）——第 2 行已经能区分
  `runtime floor:` 与 `device creation:`。

## 1. 现状：`build-dagu-plugin-variant.py` 的注入点在哪

`UniXNU-dagu/scripts/build-dagu-plugin-variant.py:40-52`：

```
40    real_run = subprocess.run
42    def skip_bridge_build(cmd, *args, **kwargs):        ← 唯一已有的钩子
43        if isinstance(cmd, (list, tuple)) and any(
44                isinstance(part, str) and 'build-adreno-metal-bridge.py' in part for part in cmd):
47            return subprocess.CompletedProcess(cmd, 0)
48        return real_run(cmd, *args, **kwargs)
50    subprocess.run = skip_bridge_build                  ← 注入位置
51    sys.argv = [str(PLUGIN_SCRIPT), '--target', 'ios', '--no-replay', *sys.argv[1:]]
52    runpy.run_path(str(PLUGIN_SCRIPT), run_name='__main__')
```

它**只跳过 bridge 构建，不重定向任何源码路径**。而框架脚本
`UniXNU/scripts/build-adreno-metal-plugin.py`：

- `:18` `ROOT = Path(__file__).resolve().parents[1]` —— 由**脚本自身路径**决定，恒为 `UniXNU/`；
- `:112-120` clang 命令行把 `ROOT / 'drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm'`、
  `ROOT / 'drivers/AdrenoMetal/NativeBridgeMetalFrontend.mm'` 当参数传；
- 全文没有 `environ`/`getenv`（已 grep 确认）⇒ **没有环境变量能改源码目录**。

所以只能：**建副本 → 在副本里打补丁 → 在 `skip_bridge_build` 里改写参数路径**。

## 2. 要加什么（三处，全部在 `UniXNU-dagu/` 自己的文件里）

### 2.1 常量与副本准备

```python
# scripts/build-dagu-plugin-variant.py 顶部（第 30 行 BRIDGE_ARTIFACT 之后）
PLUGIN_PATCH = ROOT / 'patches/dagu-metal2vulkan-floor-detail.patch'
STAGE_ROOT = ROOT / 'build/dagu-plugin/src'          # 构建副本（已被 .gitignore 覆盖）
STAGE_DRIVERS = STAGE_ROOT / 'drivers'
STAGE_ADRENO = STAGE_DRIVERS / 'AdrenoMetal'
```

```python
def stage_plugin_source(force: bool = False) -> None:
    """把 drivers/AdrenoMetal 复制到副本并打上我们的补丁（幂等）。"""
    if force and STAGE_DRIVERS.is_dir():
        shutil.rmtree(STAGE_DRIVERS)
    if not STAGE_ADRENO.is_dir():
        STAGE_ADRENO.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(FRAMEWORK / 'drivers/AdrenoMetal', STAGE_ADRENO, symlinks=True)
    # 副本少一层目录会断掉这一条：#include "../GopFramebuffer/NativeGOPWire.h"
    #   UniXNU/drivers/AdrenoMetal/GpuScanoutClient.h:12 → GpuScanoutPresenter.h:16-17
    for sibling in ('GopFramebuffer', 'Adreno740'):
        link = STAGE_DRIVERS / sibling
        if not link.exists():
            link.symlink_to(FRAMEWORK / 'drivers' / sibling)
    applied = subprocess.run(['git', 'apply', '--reverse', '--check', str(PLUGIN_PATCH)],
                             cwd=STAGE_ROOT, capture_output=True).returncode == 0
    if not applied:
        subprocess.run(['git', 'apply', str(PLUGIN_PATCH)], cwd=STAGE_ROOT, check=True)
        print('[device-variant] applied', PLUGIN_PATCH.name, flush=True)
```

（结构与 `scripts/build-dagu-bridge-variant.py:69-79` 完全同构：先 `--reverse --check` 判已打，再 `git apply`。）

### 2.2 在已有的 `subprocess.run` 包装里改写参数

```python
    real_run = subprocess.run
    framework_adr = str(FRAMEWORK / 'drivers/AdrenoMetal')
    staged_adr = str(STAGE_ADRENO)

    def redirect(cmd):                       # 只改 drivers/AdrenoMetal 下的路径
        return [str(part).replace(framework_adr, staged_adr)
                if isinstance(part, (str, Path)) else part for part in cmd]

    def skip_bridge_build(cmd, *args, **kwargs):
        if isinstance(cmd, (list, tuple)) and any(
                isinstance(part, str) and 'build-adreno-metal-bridge.py' in part for part in cmd):
            print('[device-variant] skipping the framework bridge build; using the device artifact',
                  flush=True)
            return subprocess.CompletedProcess(cmd, 0)
        if isinstance(cmd, (list, tuple)):
            cmd = redirect(cmd)
        return real_run(cmd, *args, **kwargs)
```

`subprocess.run = skip_bridge_build` 那一行不变（`:50`）。`check_output` 不用包
（`UniXNU/scripts/build-adreno-metal-plugin.py:79` 的 `git rev-parse` 必须继续指向真子仓，产物 identity 才不变）。

### 2.3 调用顺序

```python
def main() -> int:
    ...
    stage_plugin_source()            # ← 新增，放在 runpy 之前
    real_run = subprocess.run
    ...
```

## 3. 副作用（必须知道，别被它误导）

| 项 | 影响 |
|---|---|
| `gpu-build.json` 的 `metal_source_sha256` | `UniXNU/scripts/build-adreno-metal-plugin.py:45-50` 在进程内 glob `ROOT/drivers/AdrenoMetal`，**不含本补丁**；它只是 build id，不影响判读 |
| `gpu-build.json` 的 `component` | 仍取**真子仓** HEAD（`:79`，走 `check_output`，不经过我们的 wrapper）⇒ 身份记录保持「未修改子仓」 |
| bridge 身份 | `scripts/build-dagu-bridge-variant.py:198-205` 里 `device_patch`/`device_patch_sha256` 只记 `dagu-metal2vulkan-floor-a6xx.patch`；本补丁不进 runtime identity。**若要让 addon 身份也覆盖它**：把 `PLUGIN_PATCH` 的 sha256 也拼进 `runtime` 的输入串（同文件同一段） |
| 签名/断言 | `codesign`、`CDHash`、4 KiB 页、arm64e Mach-O 断言（`UniXNU/scripts/build-adreno-metal-plugin.py:148-155`、`:178`）照旧在副本产物上执行 |
| `out/` | 不碰；产物仍落在 `UniXNU/build/adreno-metal-plugin/NativeAdrenoMetal.bundle`（untracked） |

## 4. 怎么验证（不构建也能验的部分）

```bash
# 仓库内的补丁文件（本次已做）
mkdir -p /tmp/fp/drivers/AdrenoMetal
cp UniXNU/drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm /tmp/fp/drivers/AdrenoMetal/
cd /tmp/fp && git init -q . && git add -A && git commit -qm base
git apply --check -v .../floor-detail-visible.patch   # → APPLY-CHECK-OK
```

## 5. 改后日志应看到什么

每行以一次 `type=0x41477fff` 开始，随后每字符一次 `type=0x41477 0xx`（`0x7000|ch`）。
按 63 字符切分的两行（第 2 行即判据）：

| 行 | floor 拒绝 | `vkCreateDevice` 失败 |
|---|---|---|
| 1 | `PUB no device: no bundled Vulkan device meets the runtime contr` | 同左（逐字相同） |
| 2 | `act: runtime floor: BelowFloor { missing: [Feature { structure:` | `act: device creation: Vulkan { call: "vkCreateDevice", result: ` |
| 3 | ` "VkPhysicalDeviceVulkan12Features", member: "storageBuffer8Bit` | `ERROR_OUT_OF_DEVICE_MEMORY }` |
| 4 | `Access" }] }` | — |
