# 构建链实测记录（2026-11-30：本机全链跑通）

> 来源：本机实际执行日志。命令都在 `UniXNU/` 根跑，`OUT=../UniXNU-dagu/out`；组件严格用两个私有仓现状（未引入外部组件）。
> 一条命令复现：`bash UniXNU-dagu/_work/tools/build/build-all.sh all`（userdata 另跑 `build-all.sh userdata`，需 `IPSW=`）。

## 0. 本机环境（不进仓库，新机器照此设置）

| 问题 | 现象 | 处理 |
|---|---|---|
| 直连 GitHub 不稳 | fetch 报 `curl 28` / HTTP2 framing；子模块拉不到 | 进程内注入 `GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=url.https://ghproxy.net/https://github.com/.insteadOf GIT_CONFIG_VALUE_0=https://github.com/` |
| Python 无 CA 根 | `prepare-xnu-source.py` 报 `CERTIFICATE_VERIFY_FAILED` | `SSL_CERT_FILE=/etc/ssl/cert.pem`（`build-all.sh` 已内置默认） |
| 内核/固件工具链 | kernel 探针植入地址；EDK2 要 clang/lld 同版本 | `UNIXNU_PROBE_CAVE_BASE=0xFFFFFFF0073F92D8`（build-all 已内置）；`CLANG_BIN=/opt/local/libexec/llvm-20/bin` |
| verified-root 归档 | 链接报 `test -f "$VERIFIED_ROOT_ARCHIVE" failed` | `XNU_VERIFIED_ROOT_ARCHIVE=$OUT/…/tree/build/verified-root-os-xnu-bundle/libVerifiedRootProbe.a`（build-all 已内置） |
| 命令输出目录 | 只给 `-D` 时 `status`/`fetch` 找不到 feeds | 所有命令带 `--out ../UniXNU-dagu/out`（脚本已内置） |

## 1. 实测结果（2026-11-30，全部 ✅）

| 步骤 | 产物 | sha256（前 16） |
|---|---|---|
| fetch → defconfig → tree | `out/feeds/*`；`tree/scripts` 420 文件（官方 383 + 设备 37，唯一遮蔽 `build-arm-driver.py`） | — |
| bootstrap（一次性，见 §2） | owner 密钥、两份 root policy | — |
| `build kernel` | `kernel/kernel.macho` 122.0 MiB | `3ecfa1fe40bc3a1c` |
| `build package` | `package/…/UniXNU.efi` 97 KB | — |
| `build firmware` | `uefi-dagu/Build/daguPkg/RELEASE_CLANGPDB/FV/SILICIUM_UEFI.fd` 3.0 MiB | `10a2733ec7b859bd` |
| `build payload`（经 `build-boot.sh`） | `payload/payload.img` 160 MiB | `e7ba37d980b359a5` |
| `bootimg` | `boot/boot.img` 162.1 MiB | `cf751f80ec2a7254` |
| `build userdata` + sparse | `userdata-root.img` 8.74 GiB；`userdata-root.sparse.img` 8.2 GiB | 见 `.json`/打包输出 |
| **verify-boot-artifacts** | trust cache / `[ui]=4` / 28 args / 3 个产物哈希 | **OK** |

一键复跑 `_work/tools/build/build-all.sh all` 已通过（内含 verify）；`_work/tools/build/build-all.sh userdata`（带 `IPSW=`）产出 raw + sparse。

## 2. 一次性 bootstrap（官方文档没写全）

1. **IPSW 成员**：`unixnu ipsw fetch OS "Cryptex1,SystemOS" StaticTrustCache "Cryptex1,SystemTrustCache" "Cryptex1,AppTrustCache" --ipsw <IPSW>`。
2. **挂载**：device `.cache/firmware/target-volumes/` 下软链两个 DMG，并只读挂到固定挂载点 `{os-mount,systemos-mount}`：
   `hdiutil attach -readonly -noverify <dmg> -mountpoint …`。OS volume UUID 必须 `04769D26-2CA0-4825-B443-E2E5F88300F2`。
3. **owner 密钥 + verified-root.dylib**：`python3 tree/kits/VerifiedRoot/tests/check.py --output tree/build/verified-root-host --openssl-prefix /opt/local/libexec/openssl3` → PASS。
4. **两份 policy**：`python3 tree/scripts/build-owner-os-policy.py`（1,483,785 块 RSA PASS）、`build-owner-systemos-policy.py`（806,400 块 PASS）。缺 `verification.json` 就是这步没做。
5. **libsa 头目录**：bootstrap 不导出 `ios-obj/EXPORT_HDRS/libsa`，而 probe 用 `-Werror -Wmissing-include-dirs` 复用编译记录 → `mkdir -p` 空目录。

## 3. 干净构建需要两遍 kernel

显示 archive `scripts/dagu/dagu-gop-display.py` 要用 `kernel/kernel.macho` 当 candidate 做内容定位，干净树里形成循环：
- **Pass 1**：临时从 `[components] include` / `[kernel] archives` / `[kernel.embedded_components]` 摘掉 `GopFramebuffer`，并把 `CONFIG_XNU_NATIVE_LEGACY_DISPLAY=n`，建出带 prelink 的内核；
- **Pass 2**：恢复配置，重跑 `defconfig` + `build kernel` —— 显示 archive 用 Pass1 内核当 candidate（识别 358 槽 vtable），最终链接+prelink 成功。
- 增量构建不需要两遍；只有干净树/删过 `kernel/` 时需要。

## 4. 本次修掉的代码漂移（官方驱动/子模块更新导致）

| 问题 | 修法（已提交） |
|---|---|
| `patches/dagu-display-frameinfo.patch` 不再适用（上游重写 `supportedFrameInfo`） | 按当前源码重生成：只改 iOS `#else` 分支为 `count=1`/`kIOReturnSuccess` |
| 脚本生成的 ABI 头缺 `queuedAfter()`（上游新增调用） | `dagu-gop-display.py` 的 `roster_header()` 补该方法（next 链 +2960） |
| 上游显示驱动弱引用 Adreno/UFS 符号，但本板未选 GPU 组件 | 脚本生成 `ADRENO_STUBS_SOURCE`（全部 `__attribute__((weak))` 空实现）编进 late.a |
| `dagu.dsc` 要 `dagu/AcpiTables.inf`，数据只在 Silicium-ACPI 的 pipa | `scripts/dagu/prepare-dagu-firmware.py` 自动把 pipa 拷成 `Platforms/Xiaomi/dagu`（已 gitignore） |
| uefi 子模块钉定 commit 被上游 force-push 删除 | uefi 仓改钉可达 revision：Binaries `f878f991`、Silicium-ACPI `57a0268` |

## 5. 设备脚本在链里的真实角色（实测调用点）

| 脚本 | 谁调用 | 环境/参数 | 产物 |
|---|---|---|---|
| `dagu/prepare-dagu-firmware.py` | `[firmware] preflight` | `UNIXNU_UEFI` | `Binaries/dagu`、`Platforms/Xiaomi/dagu` |
| `build-arm-driver.py` | 官方 component recipe + archives NativeVirtioBlock | 组件名 / `--verified-root*` | `tree/build/<component>/lib*.a`（同名覆盖官方脚本） |
| `dagu/dagu-ufs-native.py` | archives | `UNIXNU_DEVICE` | `build/sheng-ufs/libShengUfs.a` |
| `dagu/dagu-gpu-a650-gmu.py` | archives | `UNIXNU_DEVICE` | 并入 `libShengUfs.a` |
| `dagu/dagu-power-platform.py` | archives | `UNIXNU_DEVICE` | `build/sheng-platform-power/libShengPlatformPower.a` |
| `dagu/dagu-gop-display.py` | archives + `[kernel.embedded_components]` | `UNIXNU_DEVICE`、candidate | `build/native-legacy-display/libNativeLegacyDisplay.late.a` |
| `dagu/seed-data-dagu-prefs.py` | `[payload] skip_setup_tool` | 官方 skip-setup 参数 | 改造后的 Data seed |
| `inject-menu-ui.py` | `build-boot.sh` | `--payload/--scale 4` | payload 内 `unixnu.toml [ui]` |
| `verify-boot-artifacts.py` | `build-boot.sh` / `build-all.sh` 末尾 | `--device-dir` | 门禁（失败即构建失败） |
| 设备仓 `scripts/package.sh`；`_work/tools/build/{build-all,build-boot,build-userdata}.sh` | 人工入口 | 见各自 `-h`/头注释 | 见 §1 |

## 6. 首次安装资产（仓库外，必须保留）

| 资产 | 生成方式 | 大小 / sha256 |
|---|---|---|
| `data-21H461.dbr`（Data seed） | `python3 UniXNU/scripts/make-data-seed.py <os-mount> <out.dbr> --gib 32 --build 21H461`（`-owners off`，**无需 root**） | 1,056,896 B，encoded sha256 `7c422c93…`；32 GiB packed DBRDISK1 |
| `ipsw-21H461-trust.bundle` | `UniXNU/scripts/bundle-ipsw-trust.py OUT StaticTrustCache SystemTrustCache AppTrustCache`（模块来自 IPSW） | 62,104 B，sha256 `aaf8776be018ced8…`（= payload.json `trust_cache_sha256`） |

两者都在设备仓 `.cache/firmware/`（gitignored）。**Data seed 是安装态**：绑定 APFS UUID/事务元数据，换一次安装就不同，后续构建必须复用它。

## 7. 注意事项

- 单目标 `kernel` 之前先跑一次 `_work/tools/build/defconfig-dagu.sh`，它会写 `.config.inputs.json`；否则 `config-freshness` 无法判断 `.config` 是否最新（只提示，不阻断）。
- `out/feeds/corecrypto-2023-*` 里若出现 `.DS_Store` 等未跟踪文件，官方 archive 会拒绝：`The crypto reference must stay immutable`。处理：`find out/feeds -name .DS_Store -delete`。
- payload 必须经 `build-boot.sh`（或 build-all）：裸 `unixnu build payload` 不写 `[ui]`、不带 trust cache，`verify-boot-artifacts` 会判失败。
- `[ui] scale=4`、`trust_cache_sha256` 非 null 是启动必需项；`verify-boot-artifacts.py` 已把这些做成门禁。
- 本机 `out/` 很大且含**不可重建**的 owner 密钥（`tree/build/verified-root-host/keys/`），清理前单独备份。

## 8. `scripts/` 现状（2026-12-06 重校）

- 设备仓共 **15 个**脚本，2026-12-06 起分两处：`scripts/` 根 3 个（`build-arm-driver.py`、`build-owner-systemos-policy.py`、`package.sh`）+ `scripts/dagu/` 12 个设备专属（`dagu-ufs-native.py`、`dagu-common.py`、`dagu-gpu-kernel.py`、`dagu-gpu-a650-gmu.py`、`dagu-gpu-accelerator.py`、`dagu-gpu-metal-bridge-variant.py`、`dagu-gpu-metal-plugin-variant.py`、`dagu-power-platform.py`、`dagu-gop-display.py`、`build-dagu-owner-trust.py`、`prepare-dagu-firmware.py`、`seed-data-dagu-prefs.py`）；被 `board.toml`/`configs`/bootstrap 引用或按名加载，逐项用途见 `_work/knowledge/scripts-catalog.md`。
- 2026-11-30 整理时是 9 个；此后 GPU 阶段新增的 dagu 系列把数量推到 15。2026-12-06 把 12 个设备专属脚本收进 `scripts/dagu/` 并统一 `dagu-<module>` 命名（`board.toml` 条目写 `dagu/<name>.py`，preflight/skip_setup_tool 写 `scripts/dagu/<name>.py`）。
- 其余封装与工具已迁到 `_work/tools/`（`build/`、`forensics/`、`dual_sys/`），索引见 `_work/tools/README.md`。
- 迁移后 `tree/scripts/` 是「官方 383 + 设备 15」；上面 §1 的构建结果就是迁移后复跑验证的。
