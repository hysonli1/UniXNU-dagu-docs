# 资产：仓库 / 工具 / 外部输入

更新：2026-11-30
原则：二进制与专有大文件**不进 git**（`AGENTS.md` §2.7）；这里只登记「名字 + 大小 + 路径 +（能算的）sha256」。

## 1. 本机三个工作仓库（`/Users/lihaisong/Desktop/work/unixnu/unixnu-dagu/`）

| 仓库 | 角色 | HEAD（2026-11-30） | 能否改 |
|---|---|---|---|
| `UniXNU/` | 官方框架：构建系统、组件目录、OS profile、patch series | `4765758`（2026-11-29） | ❌ 零修改（上游 PR 才行） |
| `UniXNU-dagu/` | dagu 设备仓库：board.toml、defconfig、DTS、补丁、脚本、Power（PMGR shim）、docs | `ac4c9bc`（2026-11-25） | ✅ 主修改区 |
| `uefi-dagu/` | Mu-Silicium 固件：`Platforms/Xiaomi/daguPkg/`、BootShim、DTB | `0e90a69`（2026-11-25） | ✅ 可改 |

远端：`UniXNU-dagu` → `git@github.com:lihaisong1/UniXNU-dagu.git`；`uefi-dagu` 见其 `.git/config`（待核对）；`UniXNU` → `UniXNU/UniXNU`。**不 push**（D-006）。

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

## 3. 外部输入（大文件，仓库外，**不入 git**）

| 文件 | 大小 | 路径 | 备注 |
|---|---|---|---|
| iPadOS 17.7.11 (21H461) IPSW | 6,835,124,840 B | `/Users/lihaisong/Desktop/data/ipsw/iPad_Pro_HFR_17.7.11_21H461_Restore.ipsw` | 构建时 `unixnu fetch` 按 OS profile 取成员；sha256 待测 |
| dagu 线刷固件包 | 5,491,129,350 B | `/Users/lihaisong/Desktop/data/miui/dagu_images_OS2.0.10.0.ULZCNXM_20250701.0000.00_14.0_cn_8b79098f43.tgz` | 版本 OS2.0.10.0.ULZCNXM / Android 14 |
| dagu 固件解包目录 | — | `/Users/lihaisong/Desktop/data/miui/dagu_images_OS2.0.10.0.ULZCNXM_14.0/` | `boot_a/boot_b/vbmeta*/super` 等，取原厂 FDT/镜像 |
| Magisk patched boot | 134,217,728 B | `/Users/lihaisong/Desktop/data/miui/magisk_patched-31000_uyrtq.img` | 用于 root 读分区/FDT |
| 旧环境 `inputs/`（stock.fdt、boot_a.img…） | — | **本机缺失** | 旧 Windows/VM 侧资产；重建构建链时按 `storage/notes.md` 清单重新取 |

## 3.1 首次安装资产（2026-11-30 本机生成，仓库外、必须保留）

| 文件 | 大小 | sha256 | 说明 |
|---|---|---|---|
| `.cache/firmware/data-21H461.dbr` | 1,056,896 B | `7c422c939d0e71beb6178501e582c6e6…`（encoded） | 32 GiB packed DBRDISK1 Data seed；绑定本次安装的 APFS UUID，**换安装即不同** |
| `.cache/firmware/ipsw-21H461-trust.bundle` | 62,104 B | `aaf8776be018ced81ebfaf915df90f28…` | owner trust cache；StaticTrustCache + Cryptex1,SystemTrustCache + AppTrustCache |

## 3.2 本次全链产物（`out/…/dagu/`，gitignored）

| 产物 | 大小 | sha256（前 16） |
|---|---|---|
| `kernel/kernel.macho` | 127,963,136 B | `3ecfa1fe40bc3a1c` |
| `payload/payload.img` | 167,772,160 B | `e7ba37d980b359a5` |
| `boot/boot.img` | 169,926,656 B | `cf751f80ec2a7254` |
| `userdata/userdata-root.img` | 9,382,658,048 B | `fd43ee7035ce185c` |
| `userdata/userdata-root.sparse.img` | 8,811,400,488 B | `80e4010399bce698` |
| `uefi-dagu/Build/daguPkg/RELEASE_CLANGPDB/FV/SILICIUM_UEFI.fd` | 3,145,728 B | `10a2733ec7b859bd` |

## 4. 自研工具（`UniXNU-dagu/scripts/`）

位置与用途见 [`tools/README.md`](tools/README.md) 与 [`knowledge/scripts-catalog.md`](knowledge/scripts-catalog.md)。要点：

- **设备仓共 15 个脚本**：`scripts/` 根 3 个（`build-arm-driver.py`、`build-owner-systemos-policy.py`、`package.sh`）+ `scripts/dagu/` 12 个（`dagu-{ufs-native,common,gpu-kernel,gpu-a650-gmu,gpu-accelerator,gpu-metal-bridge-variant,gpu-metal-plugin-variant,power-platform,gop-display}.py`、`build-dagu-owner-trust.py`、`prepare-dagu-firmware.py`、`seed-data-dagu-prefs.py`）—— **删/改名会让 `board.toml`/`configs` 悬空**。
- 构建封装与门禁：`_work/tools/build/`（`build-all.sh`、`build-boot.sh`、`build-userdata.sh`、`defconfig-dagu.sh`、`config-freshness.py`、`verify-boot-artifacts.py`、`inject-menu-ui.py`、`make-sparse.py`）。
- 取证：`_work/tools/forensics/`（`abi-scripts/`、`bootlog-tools/`、`data-store/`（`dump-data-store.py`、`rebuild-data-image.py`，现役）、`fdt_inventory.py`；`tests/` 与 `bootlog-tools/hosted/` 已于 2026-12-06 删除）。
- 双系统：`_work/tools/dual_sys/`。
- 2026-11-30 已删除：`dagu_build.py`、`parse_fdt.py`、`audit-storage-interface.py`、`pull-bootlog.ps1`（理由见 catalog §5）。

## 5. 官方资料

- UniXNU 上游：https://github.com/UniXNU/UniXNU ；文档 https://unixnu.com ；GPU/显示进展在 `UniXNU/LLM-Docs`
- 本项目：https://github.com/lihaisong1/UniXNU-dagu ；https://github.com/lihaisong1/UniXNU-uefi-dagu
- 官方 dagu 记录页（**别人的骨架，非本项目**）：`UniXNU/docs/devices/dagu.md`（`wayyoungboy/UniXNU-dagu`，状态 planned、未启动）——可对照取值，但进度以本项目为准。
