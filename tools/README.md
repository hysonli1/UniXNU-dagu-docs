# `_work/tools` —— 客制化构建封装与工具（2026-11-30 从 `scripts/` 迁入）

> 背景：`scripts/` 只保留**与代码结构/构建配置强绑定、必须随代码提交**的脚本（9 个，见 §1）。
> 其余「人用的封装、取证工具、设备操作工具」放这里，因为它们是工作方式而非产品代码。
> 注意：本目录在 `_work`（独立 git 仓）里；设备仓 `.gitignore` 不含它，但外层仓库通过 `.git/info/exclude` 忽略 `_work/`。

## 1. 设备仓 `scripts/` 保留的 9 个（不要移动）

被 `board.toml` / `configs/` / `bootstrap` 直接引用，删/改名会让构建配置悬空：

`build-arm-driver.py`、`build-native-ufs-dagu.py`、`build-dagu-a650-gmu.py`、`build-platform-power-dagu.py`、`build-gop-display-dagu.py`、`prepare-dagu-firmware.py`、`seed-data-dagu-prefs.py`、`package.sh`、`build-owner-systemos-policy.py`。

## 2. 本目录结构

```
_work/tools/
├── build/        # 构建封装：从这里跑
│   ├── build-all.sh          # 一键（kernel/package/firmware/payload/bootimg；userdata 需 IPSW=）
│   ├── build-boot.sh         # kernel→boot.img（注入 trust cache + [ui]，跑 verify）
│   ├── build-userdata.sh     # userdata raw + sparse（需要 IPSW=）
│   ├── defconfig-dagu.sh     # 唯一的 .config 刷新入口
│   ├── config-freshness.py   # .config 陈旧门禁
│   ├── inject-menu-ui.py     # payload [ui] 注入
│   ├── make-sparse.py        # Android sparse 打包
│   └── verify-boot-artifacts.py  # 打包门禁
├── forensics/    # 取证与分析
│   ├── abi-scripts/          # 190 槽 vtable/ABI 定位与验证
│   ├── bootlog-tools/        # BootLog 抓取/解码
│   ├── fdt_inventory.py      # 原厂 FDT → 硬件清单
│   ├── dump-data-store.py    # 导出 Data store 已写页
│   ├── rebuild-data-image.py # 由 seed+dump 重建 Data 卷镜像
│   └── tests/                # Data store dump 冒烟测试
└── dual_sys/     # 双系统分区/恢复工具（设备侧写操作，先读 modules/dualsys/status.md）
```

## 3. 路径约定（迁移后已改好）

- `build/*.sh` 的 `SCRIPT_DIR` = `_work/tools/build`，`ROOT`（设备仓）由 `$SCRIPT_DIR/../../..` 得到。
- 同级脚本互相调用用 `$SCRIPT_DIR/…`（inject/verify/make-sparse 都在同目录）。
- 官方 `UniXNU/` 与 `uefi-dagu/` 通过设备仓的父目录推导（`$ROOT/../UniXNU`、`$ROOT/../uefi-dagu`）。

## 4. 环境（本机）

```bash
export CLANG_BIN=/opt/local/libexec/llvm-20/bin          # 固件：clang/lld 同版本
export IPSW=/Users/lihaisong/Desktop/data/ipsw/iPad_Pro_HFR_17.7.11_21H461_Restore.ipsw  # userdata 用
# 网络不稳时，仅进程内给 git 挂镜像（不改全局）：
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.https://ghproxy.net/https://github.com/.insteadOf" GIT_CONFIG_VALUE_0="https://github.com/"
bash _work/tools/build/build-all.sh all       # 全链（含 verify）
bash _work/tools/build/build-all.sh userdata  # userdata raw + sparse
```

首次安装资产（Data seed、trust bundle）与一次性 bootstrap 步骤见 `_work/knowledge/build-chain-2026-11-30.md`。

## 5. 与旧文档的差异

旧文档/旧脚本注释里的 `scripts/build-all.sh`、`scripts/bootlog-tools/`、`scripts/dual_sys/` **都已迁到这里**；`scripts/` 现在只有 §1 的 9 个文件。`tree/scripts/` 仍会自动包含官方脚本 + 这 9 个设备脚本。
