# 资产：仓库 / 工具 / 外部输入

更新：2026-12-09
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

## 3.2 首次全链安装产物（`out/…/dagu/`，gitignored；2026-11-30 建，**现行值见 §3.3**）

| 产物 | 大小 | sha256（前 16） |
|---|---|---|
| `kernel/kernel.macho` | 127,963,136 B | `3ecfa1fe40bc3a1c` |
| `payload/payload.img` | 167,772,160 B | `e7ba37d980b359a5` |
| `boot/boot.img` | 169,926,656 B | `cf751f80ec2a7254` |
| `userdata/userdata-root.img` | 9,382,658,048 B | `fd43ee7035ce185c` |
| `userdata/userdata-root.sparse.img` | 8,811,400,488 B | `80e4010399bce698` |
| `uefi-dagu/Build/daguPkg/RELEASE_CLANGPDB/FV/SILICIUM_UEFI.fd` | 3,145,728 B | `10a2733ec7b859bd` |

## 3.3 M3 USB 归档镜像与设备侧产物（2026-12-09，`v50` 现行）

| 产物 | 大小 | sha256 |
|---|---|---|
| `gen/img/boot-v50-usb-tcpseq32-20261209.img`（**M3 收口验收镜像**） | 169,926,656 B | `699b7f7c134cfa9d6ec75c8fcce59ac1999a851ce854dd88b470e13688aaecac` |
| `out/…/kernel/kernel.macho`（v50） | 129,191,936 B | `30990adb2b568f454b4b7c9b5dd69eb397d305b984c185c29806c0b67c6fdde3` |
| `out/…/payload/payload.img`（v50） | 167,772,160 B | `03d9428fa868139c7af4a37a23d10d03019d01fca4eebaf751403aa7ea9693c8` |
| `build/dagu-plugin/dagu-gpu-audio-lockdown-addon.bin`（v49/v50 同 SHA） | 9,683,200 B | `2764e6cc76bdaa91dd02e428c9ca62fc3dd574cd4a868d2514bcd7d23b291d22` |
| `../UniXNU/build/adreno-metal-plugin/owner-trust.bundle`（v50，双 CDHash） | 62,252 B | `f48e80040b34817ebf8e15fa5362cce06e7f5168d3f627f5d432c7458bf22de1` |
| addon 内 `lockdown/lockdownd`（补丁件） | 1,823,680 B | CDHash `09ef339b9318174cebe36acfb7afe8ab03e761cc`（page 4096，TC `constraintCategory=7`） |
| Audio HAL `DaguAudio.driver` | — | CDHash `0f0d74cf204ab23707bb289681111ef372f767c3`（page 4096，v50 已进 owner TC） |
| `gen/img/boot-v49-usb-cc7-20261209.img`（上一版：L1 首通） | 169,926,656 B | `44499b955d8f80e7dbfe6981891f2c7958f845bdb313f1dad06312ed6ed02e0f` |

- **v50 vs v49**：v50 唯一的代码变量是 `package/UsbDagu/` 的 TCP `seq`/`ack` 16→32 位（mux v2 帧头 `txSeq`/`rxSeq` 不变），故 `kernel.macho` 变化而 addon 不变；构建补齐了 Audio HAL CDHash，owner trust bundle 从 `62,228 B`（`02e62b26…`，v49）变为 `62,252 B`（多 24 B，即一条 TC 条目）。
- v49 与 v48 的关系（历史）：v49 是**单变量实验**——`kernel.macho` 与 addon 逐字节未变，整包只差 TC 条目 `constraintCategory` 的 1 个字节。
- `gen/`、`build/`、`out/` 均在 `.gitignore` 内，仅存本机。
- 归档信息以 [`modules/usb/status.md`](modules/usb/status.md) §5 为唯一事实源；重建方式见其 §7.1。

## 4. 自研工具（`UniXNU-dagu/scripts/`）

位置与用途见 [`tools/README.md`](tools/README.md) 与 [`knowledge/scripts-catalog.md`](knowledge/scripts-catalog.md)。要点：

- **设备仓共 15 个脚本**：`scripts/` 根 3 个（`build-arm-driver.py`、`build-owner-systemos-policy.py`、`package.sh`）+ `scripts/dagu/` 12 个（`dagu-{ufs-native,common,gpu-kernel,gpu-a650-gmu,gpu-accelerator,gpu-metal-bridge-variant,gpu-metal-plugin-variant,power-platform,gop-display}.py`、`build-dagu-owner-trust.py`、`prepare-dagu-firmware.py`、`seed-data-dagu-prefs.py`）—— **删/改名会让 `board.toml`/`configs` 悬空**。
- 构建封装与门禁：`_work/tools/build/`（`build-all.sh`、`build-boot.sh`、`build-userdata.sh`、`defconfig-dagu.sh`、`config-freshness.py`、`verify-boot-artifacts.py`、`inject-menu-ui.py`、`make-sparse.py`）。
- 取证：`_work/tools/forensics/`（`abi-scripts/`、`bootlog-tools/`、`data-store/`（`dump-data-store.py`、`rebuild-data-image.py`，现役）、`fdt_inventory.py`；`tests/` 与 `bootlog-tools/hosted/` 已于 2026-12-06 删除）。
- 双系统：`_work/tools/dual_sys/`。
- 2026-11-30 已删除：`dagu_build.py`、`parse_fdt.py`、`audit-storage-interface.py`、`pull-bootlog.ps1`（理由见 catalog §5）。
## 5. 主机工具链（2026-12-09 起：原生 usbmux）

- `pymobiledevice3` **11.71.0**（Python **3.12.10**）装在 `/Users/lihaisong/Desktop/work/unixnu/tools/pmd3-venv`，**仓外、无版本控制**：

  ```sh
  python3 -m venv pmd3-venv && pmd3-venv/bin/pip install -i https://pypi.tuna.tsinghua.edu.cn/simple pymobiledevice3
  ```

- **两处本地补丁必须重打**（根因：设备 `WiFiAddress` 返回 NULL，`plistlib` 拒绝序列化 `None`）：

  | 文件 | 位置 | 改法 |
  |---|---|---|
  | `lib/python3.12/site-packages/pymobiledevice3/service_connection.py` | `build_plist()`，当前 `:66-78` | 序列化前递归剔除 `None`（`_strip_none()`，丢弃的键打到 stderr） |
  | 同目录 `lockdown.py` | `save_pair_record()`，当前 `:1183-1184` | `_clean = {k: v for k, v in self.pair_record.items() if v is not None}` 后 `plistlib.dumps(_clean)` |

- 设备端给出合成 `WiFiAddress` 后两处补丁可删：`pip install --force-reinstall pymobiledevice3` 复原。
- **不可用**：`idevice*`（libimobiledevice）——Apple usbmuxd 的 `SavePairRecord`/`ReadPairRecord` 要求 `PairRecordPath`，libusbmuxd 2.1.1 只发 `PairRecordID`/`PairRecordData`（主机侧协议不匹配，与设备无关）。
- 验收与复现命令见 [`modules/usb/status.md`](modules/usb/status.md) §7。

## 6. 官方资料

- UniXNU 上游：https://github.com/UniXNU/UniXNU ；文档 https://unixnu.com ；GPU/显示进展在 `UniXNU/LLM-Docs`
- 本项目：https://github.com/lihaisong1/UniXNU-dagu ；https://github.com/lihaisong1/UniXNU-uefi-dagu
- 官方 dagu 记录页（**别人的骨架，非本项目**）：`UniXNU/docs/devices/dagu.md`（`wayyoungboy/UniXNU-dagu`，状态 planned、未启动）——可对照取值，但进度以本项目为准。
