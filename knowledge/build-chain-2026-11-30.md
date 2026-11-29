# 构建链实测记录（2026-11-30，本机首次跑通到 kernel/package）

> 来源：本机实际执行日志，不是纸面推演。命令都在 `UniXNU/` 根目录跑，`OUT=../UniXNU-dagu/out`。
> 组件严格用 UniXNU-dagu 现状（未引入任何外部组件）。

## 0. 本机环境补丁（不进仓库）

| 问题 | 现象 | 处理 |
|---|---|---|
| 直连 GitHub 不稳 | `unixnu fetch` 报 `curl 28`/HTTP2 framing | 仅进程内注入 `GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=url.https://ghproxy.net/https://github.com/.insteadOf GIT_CONFIG_VALUE_0=https://github.com/` |
| Python 无 CA 根 | `prepare-xnu-source.py` 报 `CERTIFICATE_VERIFY_FAILED` | `SSL_CERT_FILE=/etc/ssl/cert.pem` |
| 内核探针植入地址 | 最终链接需要 | `UNIXNU_PROBE_CAVE_BASE=0xFFFFFFF0073F92D8` |
| verified-root probe 归档路径 | `build-xnu-4k-baseline.sh:796 test -f "$VERIFIED_ROOT_ARCHIVE"` | `XNU_VERIFIED_ROOT_ARCHIVE=$OUT/dagu/ipados-17.7.11-21H461/dagu/tree/build/verified-root-os-xnu-bundle/libVerifiedRootProbe.a` |
| 固件 clang/lld 版本要一致 | EDK2 `CLANGPDB` | `CLANG_BIN=/opt/local/libexec/llvm-20/bin`（MacPorts llvm-20 的 clang+lld 同版本） |
| 每条命令都要 `--out` | 只给了 `-D`，`status/fetch` 会在默认 out 找不到 feeds | 所有命令带 `--out ../UniXNU-dagu/out` |

## 1. 标准顺序与实测结果

```
defconfig dagu_defconfig → fetch → tree → build kernel → build package → build firmware → [payload] → [bootimg]
```

| 步骤 | 实测 | 产物 |
|---|---|---|
| `fetch` | ✅（走镜像） | `out/feeds/*`（xnu、libplatform、libdispatch、AvailabilityVersions、mu_basecore、libpthread、corecrypto、IOStorageFamily、sm8250-common）；`unixnu.lock` |
| `defconfig` | ✅ | `OUT/…/ipados-17.7.11-21H461/dagu/.config` |
| `tree` | ✅ | `tree/scripts` 共 420 个文件 = 官方 383 + 设备 37（逐字节一致；唯一遮蔽是 `build-arm-driver.py`） |
| `build kernel` | ✅（需两遍，见 §2） | `kernel/kernel.macho` sha256 `775e0360…`（第一遍无显示时 `fed6e052…`） |
| `build package` | ✅ | `package/Build/Out/…/UniXNU.efi` |
| `build firmware` | ✅（需先修 uefi 子模块 pin + preflight ACPI，见 §3/§7） | `uefi-dagu/Build/daguPkg/RELEASE_CLANGPDB/FV/SILICIUM_UEFI.fd`（3.0 MB） |
| `build payload` | ⛔ 阻塞：缺仓库外资产（见 §8） | 未产出 |
| `bootimg` | ⛔ 依赖 payload 与固件 FD | 未产出 |

## 2. 一次性 bootstrap（官方文档没写全的部分）

1. **IPSW 成员**：`unixnu ipsw fetch OS "Cryptex1,SystemOS" --ipsw <IPSW>` → `out/ipsw/21H461/044-76040-038.dmg`(4.8G) + `044-76034-038.dmg`(3.1G)。
2. **挂载**：device `.cache/firmware/target-volumes/` 下把两个 dmg 软链进来，并只读挂到固定挂载点：
   `hdiutil attach -readonly -noverify … -mountpoint .cache/firmware/target-volumes/{os-mount,systemos-mount}`。
   OS volume UUID 必须 = `04769D26-2CA0-4825-B443-E2E5F88300F2`。
3. **owner 密钥 + verified-root.dylib**：`python3 tree/kits/VerifiedRoot/tests/check.py --output tree/build/verified-root-host --openssl-prefix /opt/local/libexec/openssl3` → PASS。
4. **两份 policy**：`python3 tree/scripts/build-owner-os-policy.py`（原厂 OS 1,483,785 块逐块 RSA PASS）、`build-owner-systemos-policy.py`（806,400 块 PASS）→ `tree/build/verified-root-os/`、`verified-root-systemos/`。
   注意：`build-verified-root-probe.py` 找不到 `verification.json` 就是这一步没做。
5. **libsa 头目录**：bootstrap 阶段不会导出 `tree/build/xnu/ios-obj/EXPORT_HDRS/libsa`，而 probe 用 `-Werror -Wmissing-include-dirs` 复用 bsd_init 编译记录 → 需要 `mkdir -p` 该目录（空目录即可）。

## 3. 干净构建的两遍 kernel（重要）

```
first clean build:  XNU bootstrap → archives → final link
```

- **Pass 1（bootstrap）**：显示 archive `build-gop-display-dagu.py` 需要 `kernel/kernel.macho` 当 candidate（按内容定位 `IOMobileFramebufferLegacy`），但内核还没链接出来 → 循环。
  做法：临时把 `GopFramebuffer` 从 `[components] include`、`[kernel] archives`、`[kernel.embedded_components]` 摘掉，并把 `CONFIG_XNU_NATIVE_LEGACY_DISPLAY=n`，跑一遍 kernel → 得到带 prelink 的 `kernel.macho`。
- **Pass 2**：恢复 `board.toml`/defconfig（显示组件与 `CONFIG_...=y`），重跑 `defconfig` + `build kernel`。显示 archive 用 Pass 1 的 kernel 当 candidate，vtable 识别 358 槽、装配 late.a，最终链接与 prelink 成功。
- 以后增量构建不需要两遍；**只有干净树/删过 `kernel/` 时需要**。

## 4. 本次修掉的三处代码漂移（官方驱动更新导致）

| 问题 | 修法 |
|---|---|
| `patches/dagu-display-frameinfo.patch` 对当前 `GopFramebuffer` 不适用（上游已重写 `supportedFrameInfo`） | 按当前源码重新生成补丁：只改 iOS `#else` 分支为 `count=1`、`kIOReturnSuccess`（保持 e5 记录的语义） |
| 脚本生成的 ABI 头缺 `queuedAfter()`（上游 `NativeLegacyDisplay.cpp` 新增调用，next 链在 +2960） | 在 `build-gop-display-dagu.py` 的 `roster_header()` 里补 `queuedAfter()` |
| 上游显示驱动弱引用 Adreno 符号（`native_adreno_fences/native_adreno_surface_fence/native_adreno_{arm,disarm}_display_watch/register_display_wake`、`native_ufs_dpu_*`） | 脚本新增 `ADRENO_STUBS_SOURCE`（全部 `__attribute__((weak))` 的空实现），编进 late.a；将来若选 Adreno 组件，强定义优先 |

## 5. 设备脚本在这条链里的真实角色（实测调用点）

| 脚本 | 谁调用 | 参数/环境 | 产物 |
|---|---|---|---|
| `prepare-dagu-firmware.py` | `[firmware] preflight` | `UNIXNU_UEFI` | `Binaries/dagu`（从 pipa 拷） |
| `build-arm-driver.py` | 官方 component recipes + `archives` 的 NativeVirtioBlock | 组件名/`--verified-root*` | `tree/build/<component>/lib*.a`（**同名覆盖官方脚本**） |
| `build-native-ufs-dagu.py` | `archives` | `UNIXNU_DEVICE` | `build/sheng-ufs/libShengUfs.a` |
| `build-dagu-a650-gmu.py` | `archives` | `UNIXNU_DEVICE` | 同上档案（A650 kit 对象） |
| `build-platform-power-dagu.py` | `archives` | `UNIXNU_DEVICE` | `build/sheng-platform-power/libShengPlatformPower.a` |
| `build-gop-display-dagu.py` | `archives` + `[kernel.embedded_components]` | `UNIXNU_DEVICE`、candidate | `build/native-legacy-display/libNativeLegacyDisplay.late.a` |
| `seed-data-dagu-prefs.py` | `[payload] skip_setup_tool` | 官方 skip-setup 工具参数 | 改造后的 Data seed |
| `package.sh` | `unixnu release`（`[package]`） | `--os/--check/…` | 通过 `unixnu release` 驱动整链 |

## 6. 产物（2026-11-30 05:17–05:38）

| 产物 | 大小 | sha256 |
|---|---|---|
| `kernel/kernel.macho` | 122 MB | `775e0360…` |
| `package/Build/Out/AARCH64-RELEASE/UniXNU.efi` | 97 KB | — |
| `uefi-dagu/Build/daguPkg/RELEASE_CLANGPDB/FV/SILICIUM_UEFI.fd` | 3.0 MB | — |

## 7. uefi-dagu 侧的两处修正（已提交到 uefi 仓）

| 问题 | 处理 |
|---|---|
| `Binaries` 子模块钉定 `d92339e` 已被上游 force-push 删除（`upload-pack: not our ref`） | 改钉可达的 `f878f991`（main，仍含 pipa SM8250 QcomPkg，preflight 需要的 UFSDxe/DALSYSDxe/ClockDxe 均在） |
| `Silicium-ACPI` 钉定 `b6f2e3a` 同样不可达 | 改钉可达的 `57a0268770…`；另：子模块 update 曾把工作树清空，`git checkout -f HEAD -- .` 可恢复 |
| `dagu.dsc` 引用 `dagu/AcpiTables.inf`，但 ACPI 表只在 `Silicium-ACPI/Platforms/Xiaomi/pipa` | 固化进 `prepare-dagu-firmware.py`：把 pipa 拷成 `Platforms/Xiaomi/dagu`（已 gitignore，保持 uefi 仓干净） |

## 8. payload 为什么停在这里（不是脚本问题）

`build payload` 需要两个**安装态外部资产**：

1. **Data seed**（`data-21H461.dbr`）：32 GiB Data 卷的首次安装种子，APFS UUID 与事务元数据绑定这一次安装，**不能从仓库重建**。两条路：
   - 旧机器回灌（原有 `data-21H461.dbr`）；
   - 本机生成：`sudo python3 UniXNU/scripts/make-data-seed.py <OS dmg> <seed> --gib <N>`（需要 root 写 owner 的 APFS 模板）——本机未做。
2. **owner trust cache bundle**（`ipsw-21H461-trust.bundle`）：`python3 UniXNU/scripts/bundle-ipsw-trust.py OUT <IM4P/raw v2 modules…>`，输入是 IPSW 里的 StaticTrustCache / Cryptex1,SystemTrustCache 等版本 2 模块（具体组合待验证）。

另外 `board.toml` 目前没有 `[payload.runtime]`，所以官方的 `--init-data` 自动首次种子路径走不到（`check_data_input` 仍要求 `--data-ramdisk`）——这是项目已知缺口（旧文档 P0：dagu 没有 addon 交付链）。

结论：**构建链本身（kernel/package/firmware）已在本机跑通**；payload/bootimg 卡在安装态资产，不是脚本或配置错误。
