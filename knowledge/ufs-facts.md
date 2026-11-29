# UFS 细节事实（storage/notes 未覆盖的部分）
> 原文 _work/archive/UFS-INVENTORY.md；与 `_work/modules/storage/notes.md` 无重复。

## 控制器/PHY 寄存器与时钟
- 控制器 compatible `qcom,ufshc`，reg-names 为 `ufs_mem`、`ufs_ice`，另有 `hsg4_synclength = 0x145004f` — 来源 _work/archive/UFS-INVENTORY.md:13-15,:20
- 时钟表还含 `bus_aggr_clk`（gcc 索引 `0x06`）；`core_clk`/`core_clk_unipro`/`core_clk_ice` 频率范围都是 37,500,000–300,000,000 Hz — 来源 _work/archive/UFS-INVENTORY.md:26-30
- PHY 的 reg-names 是 `phy_mem`/`ufs_ice`；PHY 时钟为 `ref_clk_src`(rpmh `0`) 与 `ref_aux_clk`(gcc `0xad`)；供电 `vdda-phy`/`vdda-pll` — 来源 _work/archive/UFS-INVENTORY.md:48-52
- 仓内 dtsi 写的是 `qcom,sm8250-qmp-ufs-phy` + `0x1000` 窗口，与 stock FDT 的 `qcom,ufs-phy-qmp-v4` + `0xe00` 不符；该 dtsi 是简化板视图 — 来源 _work/archive/UFS-INVENTORY.md:40-42
- SM8250 公共 dtsi 里 `ufshc@1d84000` 与 `phy@1d87000` 两个节点都是 `status = "disabled"` 且只带 `reg`，要接驱动必须补 clocks/resets/interrupt/phys — 来源 _work/archive/UFS-INVENTORY.md:70-79
- SM8250 GCC 各 UFS 分支的 halt_reg(CBCR) 相对 SM8550 整体偏移不同：axi `0x77010`(旧 `0x77018`)、ahb `0x77018`、tx_symbol_0 `0x7701c`、rx_symbol_0 `0x77020`、unipro_core `0x7705c`、ice_core `0x77064`、phy_aux `0x7709c`、rx_symbol_1 `0x770b8`、aggre_ufs_phy_axi `0x770cc`；`gcc_ufs_phy_gdsc` `0x77004` 两 SoC 相同 — 来源 _work/archive/UFS-INVENTORY.md:97-106
- UFS PHY GDSCR 是 `0x77004`、分支使能 bit 0；`gcc_ufs_phy_axi_clk_src` cmd_rcgr `0x77024`，支持 25/37.5/75/150/300 MHz（GPLL0 派生） — 来源 _work/archive/UFS-INVENTORY.md:112-123
- 先验证控制器能否起来：读 HCS 与 version，像 UFSHCI 3.0 字则可继续；若 fault 或乱码则说明需要另一套 init 序列 — 来源 _work/archive/UFS-INVENTORY.md:148-153

## SMMU 与 ICE
- apps-smmu compatible `qcom,qsmmu-v500`，reg 为 `0x15000000`+`0x100000` 与 `0x15182000`+`0x20`（reg-names `base`/`tcu-base`），并带 `qcom,skip-init`、`qcom,use-3-lvl-tables`、`#global-interrupts = <2>`、`#iommu-cells = <2>` — 来源 _work/archive/UFS-INVENTORY.md:283-291
- 手工 UTP 的第三处错：即便物理地址正确，stream `0x0e0` 也须先设成 bypass 或挂有效页表，控制器才能安全写 — 来源 _work/archive/UFS-INVENTORY.md:328-329
- userdata 密文判据：`magic1024 = 39F9AC63`、`magic2048 = 802562C7`，而 f2fs 应在 1024 处放 `F2F52010` — 来源 _work/archive/UFS-INVENTORY.md:192-196
- 固件里 `DXE.inc` 列了 `QcomPkg/Drivers/UFSDxe/UFSDxe.inf`，`APRIORI.inc` 早加载它，所以我们代码跑之前控制器已初始化、GPT 已解析、124 个块设备已发布 — 来源 _work/archive/UFS-INVENTORY.md:159-162
- UFSDxe 跑完后 `utrlba = 99AAE000`，说明它重新初始化过控制器 — 来源 _work/archive/UFS-INVENTORY.md:167

## 命令时序/UTP
- `native-ufs-probe` 取值：`1` 寄存器探针、`2` 只读检查固件留下的状态、`3` 接管运行中控制器并发 UTP、`6` dump 固件请求表、`7` 查某 stream 的 SMMU 匹配项、`8` context-bank 巡检、`12` 存储发现报告 — 来源 _work/archive/UFS-INVENTORY.md:540-548
- `native-ufs-probe=3` 是真正与设备对话的模式，输出早于晚期 AMFI panic，能读到 UPIU 就说明传输链通 — 来源 _work/archive/UFS-INVENTORY.md:552-554
- 发布窗口几何与读哪个 LUN 由板级启动参数提供，当时两者都没配，是硬件上最先踩的点 — 来源 _work/archive/UFS-INVENTORY.md:461-462,:500-502
- 根挂载等的是 `Apple_HFS`（`IOProviderClass=IOMedia` + `Content=Apple_HFS`），而 System 卷是 f2fs、Data 是 APFS → 长期「无根可挂」，与 AMFI panic 是两件事 — 来源 _work/archive/UFS-INVENTORY.md:518-527
- `AMFI: No PMGR root` 字符串在 XNU 树里不存在，来自 Apple AMFI；它出现在 APFS（v2236.140.6）完全加载之后 — 来源 _work/archive/UFS-INVENTORY.md:510-530
- 一次 A/B 移除存储栈的尝试失败：内核摘要没变且仍带驱动，因为 link line 来自缓存；同时 `board.toml` 被整串替换弄坏了 `archives` 列表，靠 `git checkout` 复原 — 来源 _work/archive/UFS-INVENTORY.md:556-562

## 分区/根卷/审计脚本
- UEFI 视图里 dev34 `super` = `0x21FFFF` 块 = 8.5 GiB；dev21=`boot`(`ANDROID-`)、dev35=`vbmeta`(`AVB0`)、dev72=`vendor_boot`(`VNDRBOOT`)，这些字符串是从介质回读的，非缓存 — 来源 _work/archive/UFS-INVENTORY.md:176-184
- 切分后尾部 gap 为 1,028,096 B（对齐用） — 来源 _work/archive/UFS-INVENTORY.md:1346
- 切分 diff 还包含：usable range 保持 `6 .. 30650362` 不变，header CRC 与 entry-table CRC 重算且两者都验证通过 — 来源 _work/archive/UFS-INVENTORY.md:1306-1311
- `write_gpt.sh apply "SPLIT <serial>"` 的顺序是：先写 backup 区并回读，再写 primary，最后两者再各写一遍；全程不碰文件系统 — 来源 _work/archive/UFS-INVENTORY.md:1370-1371
- 写表后必须重启 recovery 让内核重读表；先格式化会给旧的大分区建文件系统 — 来源 _work/archive/UFS-INVENTORY.md:1372-1373
- `restore.sh` 拒绝运行，除非有 TWRP、root、/data 未挂载且 bundle checksum 匹配 — 来源 _work/archive/UFS-INVENTORY.md:1326-1328
- 其 check 模式会推送 bundle、校验四文件的 `SHA256SUMS`、读两个 GPT 区并报告原表在位 — 来源 _work/archive/UFS-INVENTORY.md:1335-1336
- `scripts/build-owner-os-policy.py` 钉住 `expected_uuid`，并校验 IPSW 成员 `044-76040-038.dmg` 的 sha256 `3f99b859c9728379110b66657c7b15285bcb1925ad8b5726542e2cdcf8b1028d` — 来源 _work/archive/UFS-INVENTORY.md:1227-1234
- 当时尚未就绪：`[payload.adt] root_match_volume_uuid` 未设、`[userdata] windows` 不在 board.toml、没有 `--data-ramdisk` 就没有可写 Data 卷 — 来源 _work/archive/UFS-INVENTORY.md:1219-1222

## 已知坑与已排除
- `build-sheng-ufs-dagu.py` 产出 `build/sheng-ufs/libShengUfs.a`，含三个成员（driver、base class、stub）；并把 `<IOKit/storage/*.h>` 从 IOStorageFamily feed 暂存到 `build/storage-abi/include`，因为构建树有 `build/xnu` 却没有 `out/feeds` — 来源 _work/archive/UFS-INVENTORY.md:423-443
- `board.toml` archives 顺序有讲究：`component:VirtioMmioBlock` → `component:ShengUfs` → `build-sheng-ufs-dagu.py`；校验器要求每个组件都有 `component:` 条目，而 catalog 配方强制 `NATIVE_VERIFIED_BLOCK=1`，靠把自家脚本排后面覆盖产物 — 来源 _work/archive/UFS-INVENTORY.md:472-482
- `nprocs` 在真实内核里是全局（`bsd/.../param.o`），stub 定义会报 `duplicate symbol '_nprocs'`，所以直接链内核那个 — 来源 _work/archive/UFS-INVENTORY.md:486-488
- 去掉 `NATIVE_VERIFIED_BLOCK` 后暴露两处编译缺陷：`timerTicks`、`native_ufs_read_ticks`、`native_ufs_integrity_failures` 声明在 verified 段内，却被两种模式都编译的读路径使用 — 来源 _work/archive/UFS-INVENTORY.md:380-384
- 合并产物 `ld -r` 后 259 个 undefined，对 `kernel.macho` 做 `nm -g` 检查为 0 missing — 来源 _work/archive/UFS-INVENTORY.md:406-407
- 关键编译 flag：`-Wno-deprecated-declarations`、`-fno-sanitize=signed-integer-overflow`（否则产生内核不提供的 `__ubsan_handle_add_overflow_minimal`）、`-mgeneral-regs-only`；cwd 必须是 compile record 所在目录（记录带 `-I .`，`meta_features.h` 在那里） — 来源 _work/archive/UFS-INVENTORY.md:416-419
- `partition.py apply` 用 `F2FS_IOC_RESIZE_FS` 缩容时报 `errno=11`(EAGAIN) 被当作失败，但 resize 实际已发生（superblock 块数已变）；留下 TWRP 能挂、fsck 能过的文件系统，Android 却拒挂并进 MIUI 数据擦除页 — 来源 _work/archive/UFS-INVENTORY.md:1352-1356
- 单变量隔离证明：恢复原 GPT、保留缩小后的文件系统，Android 仍不启动 → 排除分区表，问题在内核 resize 产出的 fs — 来源 _work/archive/UFS-INVENTORY.md:1358-1360
- 无效尝试：fsck 清 checkpoint 标记、修 checkpoint CRC、关 MTP、最小挂载选项；pstore 无内容、misc BCB 全零、dropbox 无失败记录 — 来源 _work/archive/UFS-INVENTORY.md:1361-1363
- 可行顺序（完全不做 resize）：`plan` 只计算 → `write_gpt.sh apply` 只写表 → 重启 recovery → TWRP `Wipe`+`Format Data` 重建新尺寸 F2FS → 启动 — 来源 _work/archive/UFS-INVENTORY.md:1369-1375
- 双系统工具集：`scripts/dual_sys/{write_gpt.sh,restore.sh,restore_gpt.py,f2fs-shrink.c}`，其中 restore_gpt.py 复用 check 跑出的 bundle，f2fs-shrink.c 只做几何层面的 superblock 比较 — 来源 _work/archive/UFS-INVENTORY.md:1379-1384
