# BootLog 工具脚本

> **2026-12-17 现状（配合 D-037 `package/` 四层重组）**：内核侧持久日志模块已归位
> **`package/core/Common/bootlog/`**（D-037 前为 `Common/bootlog/`；含 `BootLog.cpp`，header v1..v6、环形 `msg_mode=1`、block 273 持久状态块）。
> 本目录是**主机侧**解码工具：纯 Python 3 标准库、随 `_work` 提交，不参与设备仓 `dagu.mk` / SysHook 编排。
> Wave 2 起 `boot.img` 为单 47 GiB APFS 容器（无 Data seed），日志落盘位置与 header 格式未变，下面参数/输出表继续有效。

## 文件清单

| 脚本 | 用途 | 运行位置 |
|---|---|---|
| `pull-bootlog.py` | 一键取日志+解码（默认解码器 `read-sheng-log.py`，`--decoder` / `SHENG_DECODER` 可换成 `decode-window.py`） | Windows/Mac 主机 |
| `decode-window.py` | BootLog v6 窗口解码器 + 代际抢救（`msg_mode=1` 环形流、A/B header 槽） | Windows/Mac 主机 |
| `read-state-block.py` | 直读 v6 持久状态块（block 273 `SHLOGST1`）与 header 槽，判断"这次跑到 t=…" | Windows/Mac 主机 |
| `read-sheng-log.py` | 早期 sheng 日志解码器（现成，保留作对照） | Windows/Mac 主机 |

## 使用方法

### 一键取日志

```bash
# 1. 手动进 bootloader 模式（电源键+音量下）
# 2. 一键执行
python3 pull-bootlog.py
```

自动完成：`fastboot boot TWRP` → `adb dd` → `adb pull` → `read-sheng-log.py --decode`

### 手动解码

```bash
python3 read-sheng-log.py --decode bootlog.bin --out bootlog/
```

### 参数

| 参数 | 说明 |
|---|---|
| `--out DIR` | 输出目录（默认 `bootlog`） |
| `--no-reboot` | 跳过 fastboot boot（设备已在 TWRP） |
| `--twrp PATH` | TWRP 镜像路径 |
| `--decoder PATH` | 解码器路径 |

## 输出文件

| 文件 | 内容 |
|---|---|
| `header.txt` | `boot_id`、`rounds`、`state`（5=panic 落盘） |
| `msgbuf.txt` | 完整 kmsg 文本（含时间戳） |
| `latest.txt` | 最新消息 |

## Windows 兼容

`read-sheng-log.py` 已修复 Windows 兼容（`termios`/`tty` 条件导入）。

## 依赖

- Python 3.6+
- `adb` / `fastboot`（platform-tools）
- TWRP 镜像（`tools/twrp/RE0479boot/boot.img`）
