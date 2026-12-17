# 蓝牙 Phase C-2 实施计划：BlueTool / QcaBTType0 union-mount + TrustCache + ADT

> 前置：C-1（`com.apple.uart.sk.bluetooth` kern_control + Skywalk kpipe + `kern.qbt_*` + SPI 607 真中断）
> 已在 `v75` 验收通过（`package/drivers/Bluetooth/DaguBtSkywalk.cpp:776` `ctl_register`、
> `:805-910` 三条 sysctl、`package/drivers/Bluetooth/DaguBtSkCore.h:53` ctl 名）。
> C-2 目标：`设置 → 蓝牙` 开关能打开、能扫出 ≥1 台周边设备（**不配对**，配对属 C-3）。
> 非目标：不写 HCI 之上的 profile、不换 stock `bluetoothd`、不动 `/usr/libexec`、不动 HAL。

---

## 1. 需要编译/签名的用户态产物清单

### 1.1 产物（2 个，均**不重编**、**不重签**）

| # | 产物 | 入 owner Data 路径 | 来源与处置 | 依据 |
|---|---|---|---|---|
| U1 | `QcaBTType0.dylib` | `/private/var/ngpu/bt-lib/QcaBTType0.dylib` | 21H461 IPSW 原件（Apple 已签名）；Type-0 表逐版本锁死，重编风险高于收益 | `refs/other/SM8150_UniXNU-j716f-Denis0x00/package/wireless/bt/Type0.c:10-14`（`QBT_LAYOUT_HEADER` 版本锁）；`phase-c-design.md:90-101` |
| U2 | `BlueTool` | `/private/var/ngpu/bt-bin/BlueTool` | 21H461 IPSW 原件；源码 `BlueTool.c` 仅作行为参考（89 行，XPC 适配器） | `.../package/wireless/bt/BlueTool.c:1-89`、`:12-13`（`__asm__("_xpc_connection_create_mach_service")`） |

- `bluetoothd` **不在 C-2 清单**：C-2 必须让 stock `bluetoothd` 跑起来（它是 mount 的
  "keeper" 校验项，见 §2.2）。补丁版 `bluetoothd` 留到 C-3 A/B
  （`.../scripts/patch-j716f-bluetoothd.py:1-53`，`.resign_adhoc()` 在 `:44-45`）。
- `BlueTool.c:20-38` 只按名读 `kern.qbt_power_on` / `kern.qbt_boot`，这两个 OID 已由 C-1 注册；
  `:50-60` 的 `RunBuiltinScript` 只认 `boot`/`init`/`deepsleep`，**不需要**改 dagu 侧 ABI。
- 固件下载权：传输层只上电，TLV/NVM 下载归 `BlueTool`（`phase-c-design.md:157-166` 风险表 R5）。

### 1.2 签名与 entitlements

- **不做 ad-hoc 重签**：两个二进制保留 21H461 原始签名与 DER entitlements blob
  （Apple 签名不能用 `codesign --force` 覆盖，`phase-c-design.md:157-166` R2）。
  重签只在 C-3 patch `bluetoothd` 时出现，且必须"原始 entitlements 逐字节相同"
  （`scripts/dagu/userland/dagu-lockdown-pairtrust.py:26-28` 的 lockdownd 先例）。
- launchd 作业提升由 plist 承担，不由 entitlements：j716f 的
  `ProgramArguments = ["/usr/sbin/BlueTool","-R"]`、`UserName = root`、
  `EnableTransactions = true`
  （`.../scripts/pack-j716f-wifi-overlay.py:150-175`；CI 断言在
  `.../scripts/ci/test_pack_wifi_overlay.py:63-95`）。
  **注意**：这些字段写在 launchd.plist **缓存**里（`.../pack-j716f-wifi-overlay.py:25`
  `BLUETOOL_JOB_KEY`、`:303-310` 打进 `xpc/launchd.plist`），不是写
  `/System/Library/LaunchDaemons/*.plist` —— v47 已实测后者开机后无效
  （`scripts/dagu/userland/dagu-lockdown-pairtrust.py:40-41`）。
- **C-2 判定动作**：真机先量 `launchctl print system/com.apple.BlueTool`。若 stock 作业已是
  `root` + 开启 transactions，C-2 **不引入** launchd.plist 缓存合并（省掉 stock plist 的
  pinned CDHash `1dceadc2…`、zlib 合并与 `.sig` 重算）；否则把该合并列为 C-2.1 增量，不塞进本阶段。

### 1.3 TrustCache 条目与 `constraintCategory`

- 入口：`scripts/dagu/build-dagu-owner-trust.py:41`（`--extra-cdhash`，可重复）、
  `:46`（`--entry-constraint-category CDHASH:VALUE`）、`:96`
  （表头 `struct.pack('<I16sI', 2, identifier, count)`）。
- 条目字节形状照 `TrustCacheEntry2_t`：`hashType=2, flags=0, category, 0`；
  byte 22 即 `constraintCategory`（`scripts/dagu/userland/dagu-lockdown-pairtrust.py:45-48`、
  `:529-533` 的自检断言）。
- **默认 category = 0**（不传 `--entry-constraint-category`）。U1/U2 是 Apple 原件，
  CDHash 本就在 Apple 全局 trustcache 内；只有 AMFI 明确以 launch-constraint 拒绝时，
  才对**单个** CDHash 试 `7`（lockdownd 用过的唯一已验证非 0 值），且一次只改一个
  （`phase-c-design.md:157-166` R1：**不改默认 0**）。
- 透传链：`_work/tools/build/build-boot.sh:96-104`（`GPU_EXTRA_CDHASH` /
  `GPU_TC_CATEGORY`）、`:120`（`--gpu-addon`）。构建命令形态：

```bash
MAKEFLAGS='BUILD_DSYM=0' GPU_ADDON=build/dagu-plugin/dagu-bt-addon.bin \
  GPU_EXTRA_CDHASH='<u1_cdhash> <u2_cdhash>' \
  _work/tools/build/build-boot.sh kernel-boot
```

---

## 2. union-mount 精确路径与新增补丁

### 2.1 新增补丁（唯一内核改动）

`patches/xnu/dagu-bt-addon-mount.patch`（新建，约 45 行，**只动 `bsd/kern/kern_exec.c`**），
形状逐字照 `patches/xnu/dagu-audio-addon-mount.patch:19-33`：
一段 `PE_parse_boot_argn` 门控 + 两个 `native_gpu_addon_mount(...)` 调用 + 两个非 static
全局 `int dagu_bt_lib_stage/status`、`dagu_bt_bin_stage/status` 供 USB 控制台读
（与 `dagu_audio_hal_stage/status` 同法，`patches/xnu/series:60-73` 说明）。

插入点：`native_gpu_addon_prepare()` 内、`native_cryptex_os_view()` **之前**，
紧随 lockdown 挂载块（`phase-c-design.md:130-145`）；暂存仍用 `0x600`
（`native_cryptex_os_view` 从 `0xa00` 起，不冲突；j716f 五处复用同一 offset）。

### 2.2 两个挂载点（源 → 目标，及 keeper 校验项）

| # | owner Data 源 | 挂载目标 | 必须仍可见的 stock 路径（keeper） | 期望 stage |
|---|---|---|---|---|
| M1 | `/private/var/ngpu/bt-lib` | `/usr/lib` | `/usr/lib/dyld` | 5 |
| M2 | `/private/var/ngpu/bt-bin` | `/usr/sbin` | `/usr/sbin/bluetoothd`（**stock 必须仍可见**） | 5 |

- M2 的 keeper 选 `bluetoothd` 而不是 j716f 的 `notifyd`
  （`.../patches/xnu/j716f-wifi-launchd-cache.patch:41-45`）：一处校验同时证明
  "union 生效" 与 "C-2 没换 bluetoothd" 这两件本阶段都要盯的事。
- 自门控：源目录只在 boot addon 真带了该条目时才存在，缺失即 `ENOENT` 返回 stage 1，
  对 GPU-only / audio-only 镜像零影响（`patches/xnu/series:74-88` 的 lockdown 同构论证）。
- 日志形态（便于 grep，照 j716f `:45-46`）：
  `[dagu bt] mount lib=%d/%d bin=%d/%d`。
- **`UniXNU/` 零修改**：除上述补丁文件外不得改任何官方文件；`git -C ../UniXNU status` 必须为空。
- `patches/xnu/series` 登记：在 `:21`（`dagu-lockdown-pairtrust-mount.patch`）之后插入一行，
  并在文件下方说明区补条目（格式同 `:74-88`）。

### 2.3 时机

`native_gpu_addon_prepare()` 由 `native_owner_data_prepare()` 在 Data 挂载后调用，
早于 `load_init_program_at_path()` 之后的 `exec /sbin/launchd`；而 `bluetoothd` / `BlueTool`
由 launchd 更晚 spawn，故首次 exec 前路径已是上层件（每次 respawn 同样成立，
论证见 `patches/xnu/series:74-88`）。

---

## 3. `board.toml`：ADT 属性与 `dagu-bt-sk=1` 门控

### 3.1 ADT：本阶段**不需要**新增蓝牙节点（有据）

- j716f 的 `board.toml` **没有任何蓝牙 ADT 节点**，只有一个 boot-arg
  （`refs/other/SM8150_UniXNU-j716f-Denis0x00/board.toml:145` = `"j716f-bt=1"`；
  其 ADT 段仅 `product/defaults/chosen/buttons`，`:176-199`）。
- dagu 的 SE6/GPIO/SPI 607 全部硬编码在 `package/drivers/Bluetooth/`，无 ADT 消费者；
  给 ADT 造 `uart`/`bt-en`/`interrupts` 节点只会产生"没人读的属性"。
- 唯一有价值且 j716f 真有的属性：`/chosen/mac-address-bluetooth0`
  （`.../porting.toml:553`，与 `IOService(bluetooth)` 同批）。dagu 侧 C-1 **尚未**导出
  （`package/drivers/Bluetooth/DaguBtSkywalk.cpp` 无 `mac-address` 导出），**C-2 可选项**：
  ```toml
  [adt.chosen.string]
  "mac-address-bluetooth0" = "xx:xx:xx:xx:xx:xx"   # 与人 NVM tag 2 读出一致
  ```
  合法性：`UniXNU/scripts/unixnu/devicetree.py:366-370` 明确 `[adt.chosen]` 按类型表展开，
  `string` 是 `PROPERTY_TYPES` 之一。**但它不是验收依据**——权威 MAC 取
  HCI `Read_BD_ADDR (0x1009)`，值必须等于 NVM tag 2（`phase-c-design.md` D3）。

### 3.2 门控（`kernel_args`，`board.toml:122-168`）

```toml
"bt-addon=1",     # 新：C-2 用户态 overlay 总闸，默认 0 = 完全回 C-1
"dagu-bt-sk=1",   # 已有键：C-1 内核传输闸（DaguBtSkCore.h:64-65，默认 0）
"gpu-addon=1",    # 已有（board.toml:146）：挂载块位于 gpu-addon 早退之后，必须并存
```

- `dagu-bt-sk` 是**既有键**，宏与默认值在 `package/drivers/Bluetooth/DaguBtSkCore.h:64-65`
  （`DAGU_BT_SK_BOOTARG` / `..._DEFAULT 0`），消费点
  `package/drivers/Bluetooth/DaguBtSkywalk.cpp:922-933`（`!= 1` 时"无锁、无 oid、无 ctl、无 rail"
  直接返回 false）。C-2 **不改它的语义**，只是首次在 `board.toml` 里把它打开。
- `bt-addon=1` 是新键，只作用于 §2.1 补丁块，**不新增其他 boot arg**（`kernel_args` 条数会变，
  必须重跑 `unixnu defconfig` 再构建 —— `AGENTS.md` §5 第 4 条）。
- 门控耦合（照抄 audio 的坑）：挂载块在 `native_gpu_addon_prepare()` 的 `gpu-addon` 早退之后，
  故 `gpu-addon=1` 与 `bt-addon=1` 必须同时在场，缺一则整块不执行
  （`patches/xnu/series:60-73`）。

---

## 4. 子任务拆分（零文件冲突）

| # | 子任务 | 写范围（互斥） | 交付 |
|---|---|---|---|
| T1 | 内核挂载补丁 | `patches/xnu/dagu-bt-addon-mount.patch`（新建）、`patches/xnu/series` | 两个 `native_gpu_addon_mount` + 4 个诊断全局；`git apply --check` 按 arch→soc→os→device 全过 |
| T2 | 用户态取件与打包 | `scripts/dagu/userland/dagu-bt-userland.py`（新建）、`proprietary-files.txt`、`board.toml` | 从 21H461 取 U1/U2 → 校验 sha256 → 打 NGPUADD2（`bt-lib/`、`bt-bin/`）→ 打印两个 CDHash 与 `GPU_EXTRA_CDHASH` 行 |
| T3 | 验收与证据（依赖 T1、T2） | `_work/modules/bluetooth/phase-c2-acceptance.md`（新建） | 每门一条命令 + 原始输出 + sha256 |

- T1 与 T2 可并行（文件集不相交）；`board.toml` **只归 T2**，T1 不得碰。
- T3 在 T1/T2 完成后启动（`blocked_by`）。
- T2 的 NGPUADD2 条目名固定为 `bt-lib/QcaBTType0.dylib`、`bt-bin/BlueTool`
  （沿用 j716f 命名，`.../pack-j716f-wifi-overlay.py:299-301`），与 §2.2 源目录一一对应。
- T2 必须把 sha256 与来源写进 `proprietary-files.txt`（格式照
  `proprietary-files.txt:23-28` 的蓝牙固件段），二进制本身**不入库**。

---

## 5. 真机验收判据（`v76`，任一不过即停）

| 门 | 判据（命令 → 期望） |
|---|---|
| G0 | 内核日志出现 `[dagu bt] mount lib=5/0 bin=5/0`；`dagu_bt_lib_stage/status` 经 `nm -g bsd/kern/kern_exec.o` 为 `S _dagu_bt_lib_stage` |
| G1 | `usb.cat /usr/lib/QcaBTType0.dylib` sha256 == T2 记的值；`usb.cat /usr/sbin/bluetoothd` 仍是 stock（≠ 补丁件） |
| G2 | `launchctl print system/com.apple.bluetoothd` = running；`log` 无 `AMFI`/`deny`/`sandbox` 命中 bluetoothd 或 BlueTool |
| G3 | `system_profiler SPBluetoothDataType` 返回控制器名 + MAC，MAC == HCI `Read_BD_ADDR`(0x1009) == NVM tag 2 |
| G4 | `设置 → 蓝牙` 开关可从关到开；`bt.status`/`bt.sk` 的 link 状态与界面一致；`bt.irqtest` 的 `irq_count` 增、`poll_fallback` 保持 0 |
| G5 | 扫描 30 s 内列表出现 ≥1 台周边设备（通知/名称任一即可，不要求连接） |

- G5 不过：先按 `phase-c-design.md:194` G3 的顺序关掉 U1（`QcaBTType0`）做 A/B，
  再判断是不是 category 问题（一次只改一个变量）。
- **回退**：`board.toml` 去掉 `bt-addon=1` 即回到 C-1（内核传输在、用户态 overlay 不在），
  无需回滚补丁文件；这正是 §2.2 自门控的设计目的。
- 验收证据全部落 `_work/modules/bluetooth/phase-c2-acceptance.md`，不贴进本计划。
