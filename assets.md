# 资产：仓库 / 工具 / 外部输入

更新：**2026-12-28**
原则：二进制与专有大文件**不进 git**（`AGENTS.md` §6）；这里只登记「名字 + 大小 + 路径 +（能算的）sha256」。

## 1. 本机工作仓库（`/Users/lihaisong/Desktop/work/unixnu/unixnu-dagu/`）

| 仓库 | 角色 | 远端 | 能否改 |
|---|---|---|---|
| `UniXNU/` | 官方框架：构建系统、组件目录、OS profile、patch series | `UniXNU/UniXNU` | ❌ 零修改（上游 PR 才行） |
| `UniXNU-dagu/` | dagu 设备仓库：`board.toml`、defconfig、DTS、22 条补丁、脚本（含 `scripts/build/`）、`package/{core,soc,drivers}` | `git@github.com:hysonli1/UniXNU-dagu.git` | ✅ 主修改区 |
| `UniXNU-dagu/_work/` | 独立文档与工具仓库（全局看板、决策、知识、模块底账、构建/取证/Web 诊断工具） | `UniXNU-dagu-docs` | ✅ 独立提交 |
| `uefi-dagu/` | Mu-Silicium 固件：`Platforms/Xiaomi/daguPkg/`、BootShim、DTB | `hysonli1/UniXNU-uefi-dagu` | ✅ 可改 |

> 推送原则：未经用户明确许可**不 push**（D-006）。

## 2. 参考实现（只读，`/Users/lihaisong/Desktop/work/unixnu/refs/`）

| 路径 | 内容 | commit |
|---|---|---|
| `dagu/UniXNU-sm8250-common/` | SM8250 公共层（dts/sm8250.dtsi、A650Gmu kit、SMP 补丁） | `a67a9bf` |
| `dagu/Xiaomi_Kernel_OpenSource/` | dagu 官方内核源码（DTS/驱动取值来源） | `2f4aa2784` |
| `dagu/kernel_devicetree/` | 小米设备树 | `67080b597` |
| `dagu/kernel_build/` | 小米内核构建脚本 | `0c5d274a3e` |
| `dagu/vendor_qcom_opensource_audio-kernel/` | 音频内核驱动 | `76b18b23` |
| `dagu/vendor_qcom_opensource_wlan/` | WLAN 驱动 | `b7eb630e` |
| `other/SM8150_UniXNU-j716f-Denis0x00/` | SM8150 参考移植 | `2e3d541` |
| `other/SM8150_UniXNU-raphael-JohnLeeeeeee678/` | SM8150 参考移植 | `a369063` |
| `other/SM8150_UniXNU-thyme-Coryyi/` | SM8150 参考移植 | `fad4ee0` |
| `other/SM8150_UniXNU-thyme-tobyfox1640/` | SM8150 参考移植 | `8efba53` |
| `other/SM7475_UniXNU-marble-MiLacy/` | SM7475 参考移植 | `78f4e7b` |
| `other/SM8550_UniXNU-sheng-UniXNU/` | SM8550（GOP/显示/paravirt 参考） | `9a69dc2` |
| `other/SM8650_UniXNU-shennong-baihem/` | SM8650 参考移植 | `61e46b9` |

## 3. 外部输入与本机关键资产（仓外，**不入 git**）

| 文件 | 大小 | 路径 | 备注 |
|---|---|---|---|
| iPadOS 17.7.11 (21H461) IPSW | 6,835,124,840 B | `/Users/lihaisong/Desktop/data/ipsw/iPad_Pro_HFR_17.7.11_21H461_Restore.ipsw` | `unixnu ipsw fetch` 源 |
| dagu 线刷固件包 | 5,491,129,350 B | `/Users/lihaisong/Desktop/data/miui/dagu_images_OS2.0.10.0.ULZCNXM_20250701.0000.00_14.0_cn_8b79098f43.tgz` | OS2.0.10.0.ULZCNXM / Android 14 |
| dagu 固件解包目录 | — | `/Users/lihaisong/Desktop/data/miui/dagu_images_OS2.0.10.0.ULZCNXM_14.0/` | 原厂 FDT / `boot_a` / `super` 等 |
| Magisk patched boot | 134,217,728 B | `/Users/lihaisong/Desktop/data/miui/magisk_patched-31000_uyrtq.img` | Android root 取证 |
| owner TrustCache 基准 | 62,104 B | `UniXNU-dagu/.cache/firmware/ipsw-21H461-trust.bundle` | Static + System + App TrustCache（`aaf8776b…`） |
| owner 签名密钥（**不可重建**） | — | `out/.../tree/build/verified-root-host/keys/`（备份在 `../../gen/key/`） | 清理 `out/` 前务必先备份 |

> 旧三容器资产 `.cache/firmware/data-21H461.dbr` 随 Wave 2 单 47 GiB APFS 容器（`data_ramdisk_sha256=null`）已退役，不再需要随 `boot.img` 打包。

### 3.1 最新真机黄金镜像与构建产物（2026-12-28）

| 产物 | 大小 | SHA-256 |
|---|---|---|
| `../../gen/img/boot-waved2-stage3b-pdarch-20261227-2118.img`（**现行真机黄金镜像，已实测**，`02df537`） | 169,926,656 B | `f62482d866cf69a5021314cdbda62ea39b70ececbf557bb5b6c8598436a8edac` |
| `../../gen/img/boot-d038-refactor-20261228-0419.img`（**最新 D-038 收口镜像，2026-12-28 04:33 已实机点亮只读自检全绿**，`usb-20261228-043327.log`，Mac 5V 未测 C-to-C 快充，`9c9fbb0`） | 169,926,656 B | `cbf35996ab015f6365a95623c6fd76cf83f48ac8f86863daebbcabfb978195c3` |
| `out/.../kernel/kernel.macho`（D-038 配套构建） | 138,924,032 B | `260259d663f3882ad819dd296b95147efce5b7c33cf97565d8d3f8e26e73c6e1` |
| `out/.../payload/payload.img`（D-038 配套构建，无 Data seed） | 167,772,160 B | `7ea97f683a6af7c0f5446c3d2e2f8eb60f4d370029ec73ba3d5ea5e924d159bb` |
| `build/hooks/ipados-17.7.11-21H461-addon.bin`（D-038 配套构建） | 25,544,568 B | `47ac3193f66a214fec865f81a93f0fceb11ddaeed9cec7cc74d29be92b7cb74e` |
| `build/hooks/owner-trust.bundle`（D-038 配套构建） | 62,444 B | `0360df660c7f803109ae45ee9c95c4bf3e6fd387f47deb5197382392e8b7de25` |

- `../../gen/`、`UniXNU-dagu/build/`、`UniXNU-dagu/out/` 均不入库；待测/归档镜像**一律**落盘到工作区顶层 `/Users/lihaisong/Desktop/work/unixnu/unixnu-dagu/gen/img/`，严禁放进 `UniXNU-dagu/gen/img/`。
- 单 47 GiB APFS 整盘镜像由 `sudo python3 scripts/dagu/build-single-apfs-image.py --skip-setup` 直接生成到 `../../gen/img/unixnu-single-apfs-47g-*.{raw,sparse.img,json}`。

## 4. 自研脚本与工具入口

详细清单见 [`knowledge/scripts-catalog.md`](knowledge/scripts-catalog.md) 与 [`tools/README.md`](tools/README.md)：

- **设备仓 `scripts/`**：根 2 个（`build-arm-driver.py`、`check-device.sh`）+ `scripts/build/` 6 个正式构建脚本（`build-all.sh`、`build-boot.sh`、`defconfig-dagu.sh`、`config-freshness.py`、`inject-menu-ui.py`、`verify-boot-artifacts.py`）+ `scripts/dagu/`（GNU Make 核心 + `macho_gate.py` + 4 个特异内核脚本 + 固件/单容器镜像/SysHook 编排/门禁）+ `scripts/dagu/userland/` 7 个手工用户态/GPU 脚本 + `scripts/dagu/tests/test_single_apfs_builder.py`。
- **`_work/tools/`**：`build/`（仅保留 3 个 `.sh` 转发壳）、`forensics/`（`dagu-trace.py`、`dagu-cdc.py`、`abi-scripts/`、`bootlog-tools/`、`data-store/`、`fdt_inventory.py`）、`dual_sys/`、`monitor/`、`web-diag/`、`dagu-diag-app/`、`dagu-install/`。

## 5. 主机工具链与桌面伴侣工具

### 5.1 原生 `usbmux` / `pymobiledevice3`

- `pymobiledevice3` **11.71.0**（Python **3.12.10**）装在 `/Users/lihaisong/Desktop/work/unixnu/tools/pmd3-venv`（仓外）：
  ```sh
  python3 -m venv pmd3-venv && pmd3-venv/bin/pip install -i https://pypi.tuna.tsinghua.edu.cn/simple pymobiledevice3
  ```
- **两处本地补丁**（当设备 `WiFiAddress` 返回 NULL 时防 `plistlib` 拒绝 `None`）：
  - `service_connection.py` `build_plist()`：序列化前递归剔除 `None`；
  - `lockdown.py` `save_pair_record()`：过滤 `None` 后 `plistlib.dumps`。
- **不可用**：`idevice*`（libimobiledevice 2.1.1 与 Apple usbmuxd `PairRecordPath` 协议不匹配）。验收与用法见 [`modules/usb/status.md`](modules/usb/status.md)。

### 5.2 桌面辅助工具 `DoWork.app`（`~/tools/lhs-tools/`，仓外）

- `gui/do_work_v3.py` + `gui/sidecar_menus.json`：侧边栏快捷操作面板（含 `web-diag` 菜单组）。自测须带 `SIDECAR_MENUS=/tmp/...` 避免污染实配置。
- `usb/safari-bookmark.py`（`com.apple.mobilesync` 写入平板 Safari 书签）、`usb/ipad-wifi.py`（`com.apple.mobile.MCInstall` 下发 Wi-Fi 描述文件，凭据存 `~/.dagu-wifi.json` `0600`）、`usb/web-diag.sh`（一键拉起 `web-diag` 通道）。

### 5.3 逆向与编译工具链

- 编译：`CLANG_BIN=/opt/local/libexec/llvm-20/bin`（LLVM 20 `clang`/`lld`/`llvm-objdump`）、Xcode SDK、`openssl3`（`/opt/local/libexec/openssl3`）。
- 逆向：`/usr/local/bin/{ipsw,jtool2,rizin,rz-bin,rz-asm,cstool,rea}`、`otool`、`nm`、`lldb`。

## 6. 官方资料

- UniXNU 上游：<https://github.com/UniXNU/UniXNU> ｜ 文档 <https://unixnu.com> ｜ 参考文档镜像在 `_work/third-party/LLM-Docs/`
- 本项目：<https://github.com/lihaisong1/UniXNU-dagu> ｜ <https://github.com/lihaisong1/UniXNU-uefi-dagu> ｜ <https://github.com/lihaisong1/UniXNU-dagu-docs>
- 官方仓库 `UniXNU/docs/devices/dagu.md` 为其他作者未启动骨架，进度以本项目为准。
