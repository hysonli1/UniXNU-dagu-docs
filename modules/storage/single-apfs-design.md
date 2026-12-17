# 单 47 GiB APFS 动态容器与 `package/drivers/UfsDisk` 系统设计书

- **状态**：**Wave 1 / Wave 2 / Wave 3 全部完成，已真机验收（2026-12-17）**——单 47 GiB 动态 APFS 整盘容器（`package/drivers/UfsDisk/`）与 `owner-staged-apps=1`（33 个预装系统应用叠挂 + `IconState.plist >= 2500 B` 自愈）均已真机验收通过，`check-device.sh` 全绿；代码在 `UniXNU-dagu@61f3cdb`，黄金镜像 `gen/img/boot-staged-apps-selfheal-20261217-0845.img`。
- **日期**：2026-12-16 设计定稿 / 2026-12-17 真机验收回填
- **路径口径**：本文按 2026-12-17 的四层 `package/{core,soc,drivers,_NO_USE}` 布局书写（`UfsDisk` 在 `package/drivers/UfsDisk/`）；旧 `package/NativeUfs-dagu/`、`package/NativeUfs/` 均已归档到 `package/_NO_USE/NativeUfs/`。
- **目标平台**：Xiaomi Pad 5 Pro 12.4 (`dagu`, SM8250-AC `kona`) / iPadOS 17.7.11 (`21H461`，向前兼容 iPadOS 26/27 单容器拓扑)
- **硬性边界**：
  1. **`../UniXNU/` 零修改**：所有驱动、XNU 补丁与打包脚本 100% 收口于 `UniXNU-dagu/`；
  2. **旧 `NativeUfs` 零修改归档**：旧三盘驱动（`NativeUfs-dagu`/`NativeUfs`）已原封不动移入 `package/_NO_USE/NativeUfs/`（不参与构建，旧构建脚本在 `package/_NO_USE/scripts/dagu-ufs-native.py`），仅通过 `scripts/dagu/dagu.mk` 与 `configs/dagu_defconfig` 两行构建开关即可回退；
  3. **严禁触碰 Android 分区与宿主机 `/Volumes/Data`**：目标物理分区固定且唯一为 LUN 0 上的 `unixnu`（`fastboot flash unixnu`），宿主机挂载镜像一律显式指定 `/tmp/...` 独立挂载点。

---

## 1. 为什么要从系统设计层面重做存储栈？

### 1.1 早期「三独立容器 + RAM 影子盘」方案（2026-12-17 前）的 4 类系统性缺陷

1. **系统容量契约全面失真（4 处苹果用户态/内核契约同时撞车）**：
   - `libMobileGestalt.dylib` `NANDSize()`（`0x1a020f318`）硬编码 `IOBSDNameMatching("disk0")` 读取 `"Size"` → 旧方案 `RootPublication.h` 将 `SystemOS`（`3,303,014,400 B`）排第一发布抢占 `disk0`，导致 `TotalDiskCapacity = 3.30 GB`；
   - `StorageData` `-[STStorageDiskMonitor sync]`（`0x1e5cd2580`）调用 `_GetDeviceSpace("/")` 对 `/` 查 `getattrlist` → 旧方案将 `SystemOS` 小容器 `MNT_UNION` 叠挂在 `/` 最上层，导致「iPad 储存空间」看到 3.30 GB（界面显示 `4 GB`）；
   - `deleted`（`CacheDelete`）硬编码调用 `APFSContainerGetSpaceInfo("disk0s1")`（`0x10004caac`），且 `_lowSpaceVolumes()` 逐卷 `statfs` 检查剩余空间 → `SystemOS`（97% 满，仅余 111 MiB）与 `OS`（95% 满，仅余 343 MiB）极易触发 `CD_VERYLOWDISK_EVENT`；
   - `SpaceAttribution`（`SAVolumeSizer`）要求块设备具备 `Protocol Characteristics: Physical Interconnect Location = Internal`，缺失时会导致容量归零或外置盘误判。
2. **空间割裂与 ~7 GiB 物理浪费**：
   - `48.00 GiB` 的 `unixnu` 分区内硬切了 `OS (5.66 GiB)` + `SystemOS (3.08 GiB)` + `Data 影子区 (32.00 GiB)` + `1.00 GiB log 保留区`，中间留下 **~6.26 GiB 死区**（连同 log 保留区内未用的 736 MiB，合计 **~6.99 GiB** 无法被任何卷利用），且系统与用户数据无法共享空闲块池、无法跨卷 `clonefile`。
3. **`NativeRamBlock` 影子层写放大与掉电窗口**：
   - 32 GiB `Data` 卷即使写 1 字节也在 UFS 上占死 `8,388,865` 块影子区，附带「页数据 + 位图块 + FUA / 5 秒定时回写」开销，崩溃/掉电存在最长 5 秒的 APFS 事务丢失窗口。
4. **旧 `NativeUfs.cpp` 的架构耦合债**：
   - `NativeUfs.cpp`（3,556 行单文件）将 **UFSHCI 控制器传输**、**SHNGROOT 只读多窗口**、**VerifiedRoot 73 MB 哈希校验**、**RamBlock 影子区存储接口**、**多 LUN 固件分区读取（Audio ADSP）**、**BootLog 尾部日志窗** 甚至 **Display DPU Stage-1 SMMU 直扫窗口（`dpu-scanout=2`）** 全部揉在同一编译单元内，难以直接演进为高并发可写整盘驱动。

### 1.2 系统级重设计发现的 2 个关键陷阱（必须在架构层根治）

在本次从头审视系统设计时，新揪出两处若按常规思路改造必踩的深坑，已直接纳入本方案的核心不变量：

1. **陷阱 A：原 `OS.dmg` 内层 GPT 分区起始于扇区 34（非 4 KiB 对齐！）**
   - 实测 `044-76040-038.dmg` 的 `Apple_APFS` 分区起始于 512 B 扇区 **34**（偏移 `17,408 B`，`17408 % 4096 = +1024 B`）。
   - **后果**：若直接原地扩容而不平移分区起点，**全系统 100% 的 APFS 4 KiB 读写都会跨两个物理 UFS 4 KiB 块**（`LBA k` 的后 3 KiB + `LBA k+1` 的前 1 KiB），每次 4 KiB 写退化为「2 次读 + 2 次写」（**4 倍写放大、0% 零拷贝**）！
   - **系统级根治**：离线构建 47.00 GiB 镜像时，将内层 GPT 的 `Apple_APFS` 分区起点对齐到苹果标准的 **512 B LBA 40（`40 × 512 = 20,480 B = 5 × 4096 B`）**。如此 `disk0s1` 内所有 APFS 4 KiB 块与物理 UFS 4 KiB LBA **1:1 严格对齐**，运行期 **99.99% 的 APFS I/O 走纯 4 KiB 对齐快路径（0 次 RMW）**！
2. **陷阱 B：「4 KiB 对齐直写免锁 + 非对齐 RMW 加分片锁」存在致命并发撕裂**
   - 若线程 A 对物理块 `X` 执行非对齐 512 B RMW（读旧 `X` → 改局部 → 写回 `X`），同时线程 B 对覆盖 `X` 的区间执行“免锁 4 KiB 对齐直写”，线程 A 随后的写回会把线程 B 刚写入的新数据**静默覆盖为旧数据**，直接造成 APFS 元数据校验和损坏！
   - **系统级根治**：设计 **64 槽有序位图分片锁（`StripeLockSet`，`uint64_t mask`）**——**所有写路径（含 4 KiB 对齐写与非对齐 RMW）统一纳入同一套位图锁**，按位序号 `0 → 63` 严格升序加锁（`__builtin_ctzll`），从数学上同时保证 **100% 无数据竞争** 与 **100% 无 AB-BA 死锁**。

---

## 2. 物理与逻辑存储几何（逐字节/逐扇区精确闭合）

### 2.1 外层 UFS LUN 0 `unixnu` 分区切分（4096 B 物理 LBA）

依据 `board.toml:234-237` 真值：
- `first_lba = 0x113AF00`（`18,067,200`）
- `last_lba  = 0x1D3AEFF`（`30,650,111`）
- 分区总块数 = `30,650,111 - 18,067,200 + 1 = 12,582,912` 块（`0xC00000`）= **`51,539,607,552 B`（48.0000 GiB）**

在驱动硬件写围栏层（`WriteFence`）将 `unixnu` 静态划分为两个**严格不重叠**的物理区间：

| 物理区间 | `unixnu` 内相对 4K 块 | LUN 0 绝对 4K LBA | 大小 | 权限与用途 |
|---|---|---|---|---|
| **Region 0：主盘区（`disk0`）** | `0 .. 12,320,767`<br>（`12,320,768` 块） | `0x113AF00 .. 0x1CFAEEF`<br>（`18,067,200 .. 30,387,967`） | **`50,465,865,728 B`**<br>（**47.0000 GiB** / 50.47 GB） | 读写（RW），整体暴露为唯一 `UfsWholeDiskDevice`（`disk0`） |
| **Region 1：诊断保留区** | `12,320,768 .. 12,582,911`<br>（`262,144` 块） | `0x1CFAEF0 .. 0x1D3AEFF`<br>（`30,387,968 .. 30,650,111`） | **`1,073,741,824 B`**<br>（**1.0000 GiB**） | 不暴露给 IOKit/XNU；仅尾部 `export`（`65,536` 块 = 256 MiB，`0x1D28F00..0x1D38EFF`）+ `log`（最后 `8,192` 块 = 32 MiB，`0x1D38F00..0x1D3AEFF`）开独立日志写窗，兼容现有 `pull-bootlog.py` |

> **闭合校验**：`12,320,768 + 262,144 = 12,582,912` 块；Region 0 上界 `0x1CFAEEF < 0x1D28F00`（日志/导出窗起点），两者间隔 `736 MiB` 安全缓冲且硬件写围栏严格互斥。

### 2.2 Region 0（`disk0`）内层 512 B GPT 与 4 KiB 对齐几何

`UfsWholeDiskDevice` 对外报告逻辑块大小 `512 B`（保持 21H461 `IOBlockStorageDevice` 190-slot ABI 与 macOS `hdiutil`/`diskutil` 100% 原生兼容），总扇区数 = `50,465,865,728 / 512 = 98,566,144` 扇区（`0 .. 98,566,143`）：

```text
disk0（98,566,144 × 512 B 扇区 = 47.0000 GiB）
├── LBA 0                      Protective MBR（[510..511]=0x55AA，type=0xEE 覆盖 1..98,566,143）
├── LBA 1                      Primary GPT Header（"EFI PART", first_usable=40, last_usable=98,566,110）
├── LBA 2 .. 33                Primary GPT Entries（128 × 128 B = 32 扇区）
├── LBA 34 .. 39               4 KiB 对齐填充区（6 个全零扇区）
├── LBA 40 .. 98,566,103       Partition 1 = `disk0s1`（Apple_APFS: 7C3457EF-0000-11AA-AA11-00306543ECAC）
│   │                          • 起点：40 × 512 = 20,480 B = 5 × 4096 B（严格 4 KiB 物理对齐！）
│   │                          • 长度：98,566,064 扇区 = 12,320,758 × 4096 B = 50,465,824,768 B（严格 4 KiB 整数倍！）
│   └── 单一 APFS 动态共享容器（nx_block_size=4096, nx_block_count=12,320,758, reserve=0, quota=0）
│       ├── `disk0s1s1`（fs_index=0, Role=SYSTEM 0x01, APFSX 大小写敏感, 只读挂载 `/`）
│       │     • UUID = `04769D26-2CA0-4825-B443-E2E5F88300F2`（原 OS 卷 UUID 不变）
│       │     • 内容 = 21H461 OS + 离线合并 SystemOS（含 3.05 GB dyld 缓存，全部 uid=0）
│       │     • 兼容软链 = `/private/preboot/Cryptexes/OS/{System,usr} -> ../../../../{System,usr}`
│       └── `disk0s1s2`（fs_index=1, Role=NONE 0x00, APFSX 大小写敏感, 可写挂载 `/private/var`）
│             • 内容 = `/private/var` 初始骨架 + skip-setup 偏好 + `staged_system_apps`（501:501）
│             • 动态共享容器内全部剩余 ~38.7 GiB 空间池
├── LBA 98,566,104 .. 98,566,110  尾部对齐留白（7 扇区）
├── LBA 98,566,111 .. 98,566,142  Backup GPT Entries（32 扇区）
└── LBA 98,566,143                Backup GPT Header（末尾最后 1 扇区）
```

---

## 3. 21H461 内核与用户态契约核对清单（全部基于反汇编/源码实证）

| 契约项 | 21H461 实证行为 | 本设计满足方式 |
|---|---|---|
| `apfs_vfsops.c:2276` 未加密 Data panic | `apfs_vfsop_mount` 收尾调 `0xfffffff0066d1ef0`：若无 `/filesystems/DoNotUseSEP` 且 `role == 0x40 (DATA) && (fs_flags & 1)` 直接 `panic` | `Data` 卷采用 **`APFSX + Role=0x00 (NONE)`**（与现役已验证的 32 GiB `data-21H461.dbr` 完全同构，0 kext 补丁、0 AKS 副作用） |
| `apfs_is_volume_role_allowed` 槽位约束 | `0xfffffff006716fa8`：唯一槽位禁止项为 `role == SYSTEM(0x01) && fs_index == 1` | `OS` 卷保持在 `fs_index = 0`（`role = 0x01`），`Data` 卷在 `fs_index = 1`（`role = 0x00`），100% 合规 |
| `-apfs_shared_datavolume` | `apfs.kext` 2236.140.6 中零引用（仅 `AppleSEPKeyStore` 死字符串） | 从 `board.toml` 移除 |
| 非 sealed `SystemOS` 合入 `OS` 卷 | XNU `FSIOC_KERNEL_ROOTAUTH` 只查 `rootvnode`；AMFI 只查 `StaticTrustCache` + `Cryptex1,SystemTrustCache` + `no-lc=1`；`vm_unix.c:2551,2619` 要求 `dyld_shared_cache` **`va_uid == 0`** 且与 `rootvnode` 同挂载点 | 构建期删 OS 卷 29 个 `Cryptexes/OS` 软链桩 → root 权限 `ditto` 合入 `SystemOS`（保留 OS `SystemVersion.plist`，强制校验 `uid == 0`）→ 彻底砍掉 `MNT_UNION` |
| `libMobileGestalt` `TotalDiskCapacity` | `NANDSize()` 硬查 `BSD Name == "disk0"` 的 `IOMedia` `"Size"` | 全系统仅发布唯一整盘 `UfsWholeDiskDevice` → 必得 `disk0`，`Size = 50,465,865,728 B`（界面约 **50 GB**） |
| `StorageData` & `CacheDelete` | `_GetDeviceSpace("/")` 查 `/` 所在卷；`deleted` 硬查 `APFSContainerGetSpaceInfo("disk0s1")` + 逐卷 `statfs` | `/` 与 `/private/var` 同处 `disk0s1` 47 GiB 容器且无上层小盘 union 遮蔽，所有 API 口径天然一致 |
| `SpaceAttribution` (`SAVolumeSizer`) | 要求块设备具备 `Protocol Characteristics: { Physical Interconnect = Apple Fabric, Physical Interconnect Location = Internal }` | `UfsWholeDiskDevice::start()` 显式注入该属性字典（连同 `Device Characteristics: Solid State`） |
| `gpu-addon=1` 与 `_SysHook` | XNU `kern_exec.c` 通过 `native_ram_block_gpu_addon()`（位于 `NativeRamBlock.o`）读取 UEFI payload 注入的插件包 | `libUfsDisk.a` **继续链接 `NativeRamBlock.o`** 专职服务 `gpu-addon`/`_SysHook`，仅在打包 payload 时**不再传入 `--data-ramdisk`** |

---

## 4. `package/drivers/UfsDisk` 系统分层架构

严格遵循 SoC 重构后的单向分层原则（下层绝不反向 include 上层；前 3 层 **零 IOKit 头文件依赖**，100% 可在 macOS 宿主机直接编译单测；历史跨子系统耦合显式隔离在 `compat/`）：

```text
UniXNU-dagu/package/drivers/UfsDisk/
├── build.mk                          # 接入 scripts/dagu/dagu.mk，产出 {tree}/build/dagu/libUfsDisk.a
├── ARCHITECTURE.md                   # 模块职责、几何不变量、锁序证明与外部 ABI 清单
│
├── include/                          # [Layer A] 纯数据契约与无依赖算法头（0 IOKit，host 单测直连）
│   ├── UfsRegs.h                     # SM8250 UFSHCI/GCC 寄存器偏移、UTRD/UCD/PRDT 结构常量
│   ├── UfsDiskAbi.h                  # 对外导出的全部 extern "C" 符号唯一声明真源
│   ├── UfsWriteFence.h               # 物理写围栏纯算法（只放行已注册且不重叠的 disk / log 区间）
│   ├── UfsGptLayout.h                # 外层 4K GPT + 内层 512B GPT(LBA 40 对齐) 解析与 CRC32 校验
│   └── UfsBlockPlan.h                # 512B 请求 → [Head RMW | Aligned 4K Bulk | Tail RMW] 三段式拆解与 64-bit 位图计算
│
├── hal/                              # [Layer B] SM8250 UFSHCI 硬件抽象与非一致性 DMA 槽池
│   ├── UfsController.h / .cpp        # 主控接管（HCE/UTRL/UIC/QcomAppsSmmu SID 0x00E0 bypass/32-slot FIFO 槽池/IRQ+混合轮询）
│   └── UfsScsi.h / .cpp              # READ(10)/WRITE(10)/FUA/SYNCHRONIZE CACHE(10)、ARM64 dc civac/invalidate、BUSY 重试、WriteFence 强门禁
│
├── engine/                           # [Layer C] 块存储并发与翻译引擎（存储核心）
│   ├── UfsStripeLock.h / .cpp        # 64 槽有序位图锁（0→63 升序加锁，对齐写与 RMW 统一互斥，零死锁）+ 64×4K RMW 暂存页
│   ├── UfsDmaPool.h / .cpp           # 16 × 128 KiB 页对齐 IOBufferMemoryDescriptor 缓冲池（安全桥接任意未映射 UBC IOMemoryDescriptor 并走 zero-copy PRD）
│   ├── UfsBlockEngine.h / .cpp       # 执行 UfsBlockPlan 三段式读写、FUA/WriteBack 调度、精确统计（aligned_4k_ops vs rmw_ops）
│   └── UfsPartitionTable.h / .cpp    # LUN 0..7 外层 GPT 扫描缓存、校验 unixnu 内层 GPT、导出 native_ufs_part_{find,read}（供 Audio ADSP）
│
├── iokit/                            # [Layer D] Apple IOStorageFamily 设备适配与 XNU 挂载接口
│   ├── UfsWholeDiskDevice.h / .cpp   # IOBlockStorageDevice 子类（190-slot iOS ABI、RW、getWriteCacheState=true、doSynchronizeCache→hostSyncCache、Internal+SSD 属性、EIO 不 panic）
│   ├── UfsVolumeLookup.cpp           # 导出 native_ufs_single_disk_root_authorized / native_ufs_volume_device（100×100ms 退避等待）
│   ├── UfsStorageParent.cpp          # IOBlockStorageDevice metaclass 绑定与弱符号兜底
│   └── UfsBootstrap.cpp              # native_source_storage_start() 总入口（按序开 log 窗 → 开 47 GiB disk 窗 → 发布 disk0 → 拉起 RamBlock 仅服务 gpu-addon）、stats/probe 自测
│
├── compat/                           # [Layer E] 历史跨子系统共存桥（仅因保留旧 NativeUfs 零修改、避免切换时符号冲突而隔离在此）
│   ├── UfsLogWindowBridge.cpp        # 尾部 1 GiB 内 export(256M)+log(32M) 导出 native_ufs_log_* / native_ufs_export_*（配 BootLog.o）
│   ├── UfsRamBlockStoreBridge.cpp    # RamBlock 影子 store 仅服务 gpu-addon/_SysHook（不再承载 Data 卷）
│   └── UfsDpuScanoutBridge.cpp       # 导出 native_ufs_dpu_{map,state,live,smmu,check}（委托 QcomAppsSmmu 服务 Display dpu-scanout=2）
│
└── tests/                            # [Host Tests] 宿主机纯 C++ 单测套件（clang++ 编译 + codesign --force --sign - 执行）
    ├── run-host-tests.sh
    ├── test_gpt_and_fence.cpp        # LBA 40 对齐几何、CRC32、旧 SHNGROOT 拒识、47+1 GiB WriteFence 越界硬拒
    ├── test_block_plan.cpp           # 任意 512B 起点/长度的三段式拆解与 64-bit stripeMask 覆盖完备性
    └── test_engine_concurrency.cpp   # 16 线程并发混合「4K 对齐大块直写 + 512B 跨块 RMW + 随机读 + sync」内存盘对拍（零撕裂、零死锁、EIO 传播）
```

### 4.1 并发与锁序铁律（写入 `UfsStripeLock.h` 头部注释并由单测强制验证）

全模块只存在 3 类锁，严格单向嵌套，**绝不反向获取、绝不在持锁状态下回调上层 `completion->action`**：

```text
Level 1: UfsStripeLock::lockMask(uint64_t mask)
         └── 按 bit 0 → bit 63 严格升序获取 IOLock（任意时刻不存在降序请求 ⇒ 无同层环路）
               │
               ▼
Level 2: UfsDmaPool::acquire()          （仅在大块对齐传输需要 128 KiB DMA 缓冲时短暂持池锁取槽）
               │
               ▼
Level 3: UfsController::slotTake()      （gSlotLock：FIFO 取 31 个命令槽之一，拿到位立即释放 gSlotLock，绝不跨 I/O 持有）
```

- **Panic 路径特权**：`native_ufs_log_panic()` 置位 `gHostPanic = true` 后，独享预留的第 32 号专用槽（`slot 31`），纯寄存器轮询直写尾部 `log` 窗口，**不碰任何 `IOLock`**，保证任何持锁崩溃现场都能完整把 panic 栈落入 UFS。
- **Cache Flush 语义（W2）**：`UfsWholeDiskDevice::getWriteCacheState()` 诚实报告 `true`；`doSynchronizeCache()` 直接调用 `UfsScsi::syncCache()` 发送 `SYNCHRONIZE CACHE(10)`（10 s 超时 + BUSY 重试），确保 APFS checkpoint 事务屏障真实落盘。

---

## 5. XNU 补丁、构建切换与离线镜像合成设计

### 5.1 构建切换与 XNU 单容器补丁（零上游改动）

1. **驱动一键切换（2 处配置，旧 `NativeUfs` 归档零修改）**：
   - `scripts/dagu/dagu.mk`：`include $(DEVICE)/package/drivers/UfsDisk/build.mk` 生效（原 `NativeUfs` 条目改为注释、`package/_NO_USE/NativeUfs/build.mk` 不参与构建，回退即 `git mv` 回 `package/drivers/`）；由 `scripts/dagu/dagu-ufs-disk.py` 编译 `UfsDisk` 各层 + `IOBlockStorageDevice.o` + `BootLog.o` + `NativeRamBlock.o` → `{tree}/build/dagu/libUfsDisk.a`）；
   - `configs/dagu_defconfig`：`CONFIG_XNU_NATIVE_UFS_ARCHIVE="{tree}/build/dagu/libUfsDisk.a"`（`NativeUfs` 的 `libNativeUfs.a` 行注释保留）。
2. **XNU 设备层补丁 `patches/xnu/dagu-single-apfs-mount.patch`（受 `#if XNU_DAGU_SINGLE_APFS` 门控）**：
   - `bsd/kern/bsd_init.c`：`FSIOC_KERNEL_ROOTAUTH` 失败时，调用 `native_ufs_single_disk_root_authorized(rootdev)`（验证 `rootdev` 的父设备为 `UfsWholeDiskDevice` 且卷 UUID 匹配 `04769D26-2CA0-4825-B443-E2E5F88300F2`）放行根卷；保留 `offline-owner-boot-manifest` 为 `launchd` 提供 `/chosen/boot-manifest-hash`；
   - `bsd/kern/kern_exec.c`：
     - 单容器模式下 `SystemOS` 已离线合入根卷，`native_owner_cache_prepare()` 直接返回成功（`*envp = USER_ADDR_NULL`，彻底绕开 `MNT_UNION` 与 `zzyb` 的 `Cryptexes/OS` bindfs，保留 `zzyb` 的 `native_gestalt_cache_drop`）；
     - `native_owner_data_prepare()` 改调 `native_ufs_volume_device(XNU_OWNER_DATA_VOLUME_UUID, ...)`（含 100×100 ms 等待），对同容器的 `disk0s1s2` 执行可写 `mount("apfs", "/private/var", 0, ...)` 并校验 `dev_t` 与读写标志。
3. **`build-boot.sh` 与 `board.toml` 适配**：
   - `board.toml`：移除 `-apfs_shared_datavolume`、`data-persist=2`、`staged-apps=1`；
   - `unixnu.local.toml` / `build-boot.sh`：支持单容器模式下省略 `--data-ramdisk`（`payload.img` 不再打包 Data seed，体积更小、启动更快，同时保留 `--gpu-addon` 与 `--owner-trust-cache`）。

### 5.2 macOS 离线 47 GiB 单容器构建器（`scripts/dagu/build-single-apfs-image.py`）

全流程幂等、只读消费原始 IPSW DMG、显式挂载至 `/tmp/dagu-single-apfs-<pid>/...`、`try/finally` 自动 `detach`：

1. **抽取并 4 KiB 对齐重排**：
   - 将 `044-76040-038.dmg` 转为 raw 临时文件，读取原 `[LBA 34 .. end)` 的 APFS 容器裸字节流（`6,077,546,496 B`）；
   - 创建 `50,465,865,728 B`（精确 `47.0000 GiB`）稀疏输出文件，将上述 APFS 容器裸字节写入偏移 **`20,480 B`（LBA 40 = `5 × 4096 B`）**；
   - 按 §2.2 精确几何写入 PMBR、主 GPT（`LBA 1..33`，分区 1 为 `LBA 40..98,566,103`）与末尾备份 GPT（`LBA 98,566,111..98,566,143`），双端校验 CRC32。
2. **原地无损扩容 APFS 容器**：
   - `hdiutil attach -nomount` 映射 raw 盘 → 对分区设备 `/dev/diskNs1` 执行 `diskutil apfs resizeContainer /dev/diskNs1 0`；
   - 强校验容器 `NXSB.nx_block_count == 12,320,758` 且 OS 卷 UUID 仍为 `04769D26-2CA0-4825-B443-E2E5F88300F2`（防 `diskutil` 假成功）。
3. **合并 `SystemOS`（纯 2 卷化，严守 `uid == 0`）**：
   - 启用卷 ownership 挂载 OS 卷（可写）+ 只读挂载 `044-76034-038.dmg`；
   - 精确删除 OS 卷内 29 个指向 `Cryptexes/OS` 的符号链接桩（保留 12 个 `Cryptexes/App` 软链）；
   - 以 root 权限（`sudo` 或在镜像构建上下文核验 `st_uid == 0` — **注：若宿主机无免密 `sudo`，脚本必须在挂载态实测 `chown 0:0` / APFS on-disk uid，若非 root 进程无法写 `uid=0`，立即 fail-closed 报错并切换为「方案 ① 同容器第 3 只读卷 `noowners` 挂载」或提示执行一次 `sudo`，绝不产出静默 `EPERM` 镜像！**）合入 `SystemOS`，保留 OS 版 `SystemVersion.plist`，建立 `/private/preboot/Cryptexes/OS/{System,usr} -> ../../../../{System,usr}` 软链。
4. **同容器创建 `Data` 卷并灌入初始 `/private/var`**：
   - `diskutil apfs addVolume /dev/diskN APFSX Data`（大小写敏感 `APFSX`，不传 `-role`，确保 `apfs_role == 0x0000`）；
   - 拷入 OS 卷 `/private/var` 初始内容 + `make-data-seed.py` 标准骨架目录 + `mobile/Containers/Shared/AppGroup` + `staged_system_apps`（设计阶段 29 个系统 App；2026-12-17 真机 `owner-staged-apps=1` 阶段为 **33 个**，见 §6 Wave 3）+ 调用 `seed-data-dagu-prefs.py --no-auto-dim` 注入跳过激活配置；
   - 提取新建 `Data` 卷真实 UUID，写出 `single-apfs-manifest.json`。
5. **生成 Android Sparse 镜像**：
   - 首尾各 `16 MiB` 强制输出 `FILL(0)`（彻底抹除旧 `SHNGROOT` 头与旧尾巴），中间未分配全零块默认输出 `DONT_CARE`（附源零断言校验；可选 `--zero-mode fill`），产物输出至 `gen/img/unixnu-single-apfs-47g-<timestamp>.sparse.img`。

> **关键工程门闩（第 3 步 `uid == 0` 免密约束预案）**：本机当前会话无免密 `sudo`。在 macOS 上普通用户挂载可读写的磁盘镜像（`hdiutil attach`）默认带 `noowners`，此时在文件里写入的新文件**落盘 on-disk `uid` 是 `501` 还是 `99 (_unknown)`**？而 `vm_unix.c:2551` 读 `dyld_shared_cache` 要求 `va_uid == 0`（除非挂载点带 `MNT_IGNORE_OWNERSHIP`——而 XNU 挂载 `/` 根卷默认不带 `MNT_IGNORE_OWNERSHIP`，或者非 root `ditto` 落盘 uid=99 在 `MNT_IGNORE_OWNERSHIP` 下才映射）！
> **因此 Wave 1 脚本开发的第一步就用 50 MB 迷你 APFS 镜像实测 `on-disk inode uid`**：
> - 若无 `sudo` 无法让合并后的 `dyld_shared_cache` 在目标机上呈现 `va_uid == 0`，我们有两条零阻塞预案：① 由你在终端输一次密码跑离线镜像构建脚本（仅构建镜像 1 次需要 `sudo`，日常编内核完全不需要）；或 ② 在 `dagu-single-apfs-mount.patch` 对只读 `/` 根卷检查/确保 `dyld_shared_cache` 属主满足 `vm_unix.c:2551`。这一点绝不靠猜，直接实测钉死！

---

## 6. 任务拆解与分阶段执行计划（Wave 1 → Wave 3）

### Wave 1：核心存储驱动 + 离线构建脚本（3 路并行，文件 100% 物理隔离）

| 子任务代号 | 负责边界（独占文件集） | 交付标准与硬门闩 |
|---|---|---|
| **W1-A：`ufsdisk-hal-and-compat`** | `package/drivers/UfsDisk/include/{UfsRegs,UfsDiskAbi,UfsWriteFence,UfsGptLayout}.h`<br>`package/drivers/UfsDisk/hal/{UfsController,UfsScsi}.{h,cpp}`<br>`package/drivers/UfsDisk/engine/UfsPartitionTable.{h,cpp}`<br>`package/drivers/UfsDisk/compat/{UfsLogWindowBridge,UfsDpuScanoutBridge}.cpp` | 1. 完整导出 `UfsDiskAbi.h` 中 `Audio`、`Display`、`BootLog` 所需的全部 C 符号；<br>2. `UfsWriteFence` 硬隔离 `[0..47 GiB)` 与 `[47..48 GiB)`；<br>3. 修复 `hostWrite4k` >1 MiB 分段零拷贝步长。 |
| **W1-B：`ufsdisk-engine-iokit-tests`** | `package/drivers/UfsDisk/include/UfsBlockPlan.h`<br>`package/drivers/UfsDisk/engine/{UfsStripeLock,UfsDmaPool,UfsBlockEngine}.{h,cpp}`<br>`package/drivers/UfsDisk/iokit/{UfsWholeDiskDevice,UfsVolumeLookup,UfsStorageParent,UfsBootstrap}.{h,cpp}`<br>`package/drivers/UfsDisk/{build.mk,ARCHITECTURE.md}`<br>`package/drivers/UfsDisk/tests/*`<br>`scripts/dagu/dagu-ufs-disk.py` | 1. 实现三段式块拆解 + 64 槽升序位图锁 + 16×128 KiB 页对齐 DMA 缓冲池；<br>2. 实现 190-slot `UfsWholeDiskDevice`（RW + `doSynchronizeCache` + `Internal/SSD` 属性 + EIO 降级）；<br>3. **宿主机 3 套单测（含 16 线程并发 RMW+对齐直写对拍）编译、`codesign` 并 100% PASS**。 |
| **W1-C：`single-apfs-image-builder`** | `scripts/dagu/build-single-apfs-image.py`<br>`scripts/dagu/tests/test_single_apfs_builder.py` | 1. 实测验证无 `sudo` vs 有 `sudo` 下 APFS on-disk `inode uid` 行为并给出确定性处理；<br>2. 实现 LBA 40（4 KiB 对齐）GPT 重排 + 47 GiB `resizeContainer` + 29 桩替换合并 `SystemOS` + 同容器 `APFSX` (`Role=0x00`) `Data` 卷 + sparse 导出与全自动门闩校验；<br>3. 先在 `/tmp` 跑通完整自检单测。 |

### Wave 2：XNU 挂载集成、全仓联编与镜像产出（等 Wave 1 全绿后执行）

| 子任务代号 | 负责边界 | 交付标准与硬门闩 |
|---|---|---|
| **W2-A：`xnu-single-apfs-wiring`** | `patches/xnu/dagu-single-apfs-mount.patch`<br>`patches/xnu/series`<br>`configs/dagu_defconfig`<br>`scripts/dagu/dagu.mk`<br>`board.toml`<br>`_work/tools/build/build-boot.sh`（支持无 `data_ramdisk` 单容器打包开关；2026-12-17 起自动加载 `build/hooks/hooks-build.env`） | 1. `package/_NO_USE/NativeUfs/` `git diff` 必须为空（0 字节改动）；<br>2. 生成 47 GiB 单容器镜像并将产出的 `Data` 卷 UUID 同步写入 `dagu_defconfig`；<br>3. `make -f scripts/dagu/dagu.mk all` + 内核完整编译链接 0 错（核验无未定义符号、无重定义符号）；<br>4. 产出 `boot-single-apfs-*.img` 与 `unixnu-single-apfs-47g-*.sparse.img` 至 `gen/img/`。 |

### Wave 3：备份留底与真机 4 道门闩验收

1. **刷前备份**：利用现有工具留存 `unixnu` Data 已写脏页与外层 GPT 快照；确保旧 `unixnu-root-full-*.sparse.img` 与旧 `boot-*.img` 在 `gen/img/` 随时可一键回刷。
2. **刷写**：`fastboot flash unixnu gen/img/unixnu-single-apfs-47g-*.sparse.img` + `fastboot flash boot_b gen/img/boot-single-apfs-*.img`。
3. **4 道真机验收门闩**：
   - **门闩 1（启动与对齐）**：`klog` 确认唯一 `disk0` → `disk0s1` → 挂载 `/` 与 `/private/var`，且运行期统计 `aligned_4k_ops >> rmw_ops`（运行期 APFS 读写 0 次 RMW）；
   - **门闩 2（全外设零回归）**：显示直扫（`dpu-scanout=2`）、GPU、触控、Wi-Fi、蓝牙、音频（ADSP 分区读）、视频硬解、USB 控制台、`BootLog` 全部正常；
   - **门闩 3（读写持久化与一致性）**：写入测试文件并连续重启 2 次，验证 `SYNCHRONIZE CACHE` 落盘与 APFS 容器无报错；
   - **门闩 4（容量契约与系统体验）**：`com.apple.disk_usage` 与设置页「关于本机 / iPad 储存空间」一致显示 **~50 GB 动态共享池**，同时观察真动态单容器下首启 `SystemAppMigrator` 与浏览器视频保存行为。

### Wave 3 验收结果（2026-12-17，**已实测**）

- **Wave 2 单容器：真机验收通过**。唯一 `disk0` → `disk0s1` 单 APFS 容器 → `disk0s1s1`（`Role=SYSTEM`，只读 `/`）与 `disk0s1s2`（`Role=NONE`，可写 `/private/var`）按 §2.2 几何挂载；`Data` 卷不再有 RAM 影子盘 / overlay 叠层，`NativeRamBlock` 仅保留 `gpu-addon`/`_SysHook` 所需的最小 store 桥（`compat/UfsRamBlockStoreBridge.cpp`）。
- **`owner-staged-apps=1` 自愈：真机验收通过**。33 个预装系统应用按 owner Data 叠挂（`patches/xnu/dagu-staged-apps-mount.patch`）；`IconState.plist` 回归到 `>= 2500 B` 时自愈逻辑重建 `staged_system_apps` 缓存，桌面图标恢复，无需重刷 Data。
- **归档物**：设备仓提交 `UniXNU-dagu@61f3cdb`（`fix(xnu): self-heal staged-apps cache rebuild when IconState regresses`），黄金镜像 `gen/img/boot-staged-apps-selfheal-20261217-0845.img`。
- **已退役工具**：旧三容器时期的 `_work/tools/build/build-userdata.sh` 与 `make-sparse.py` 已删除（Data 卷改由 `scripts/dagu/build-single-apfs-image.py` 在离线镜像合成阶段一次性灌入，`boot.img` 不再携带 Data seed）。
