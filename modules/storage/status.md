# storage 状态

更新：2026-11-30（从 _work/archive 原稿重建；最后实测 2026-11-2x，历史环境）

阶段：存储链已贯通——UFS 控制器 → SCSI → GPT → IOMedia → APFS 根卷 → `bsd_init: done` → launchd 加载；之后挡路的是 AMFI 签名，已不属 storage（UFS-DEBUG-SUMMARY.md:5）。
目标：NativeUfs/ShengUfs 直读 UFS、按 4096 B 块发布 IOMedia，挂上 iPadOS 21H461 的 APFS 根卷并过 VerifiedRoot；根分区用双系统切出的 `unixnu`(sda35, 48 GiB)。
在做：
  - 无活跃开发。驱动已链入内核（`kernel.macho` 里 102 个 `NativeUfs` 符号，UFS-INVENTORY.md:850），root 路径由 `native-ufs-root=1` 打开（board.toml:178）。
  - 配置侧刚把 `[userdata]` 从旧 userdata 几何改成新 `unixnu`：0x113AF00..0x1D3AEFF、`lba_bytes=4096`（board.toml:324-326）。
卡住：
  - 存储本身不卡。上一道墙是 `AMFI: No PMGR root` 恐慌（UFS-INVENTORY.md:518），归 kernel/平台面，不是 storage。
  - 若重跑硬件验证缺输入：`out/ipsw/21H461` 只剩 metadata 与 trustcache，`.dmg` 已不在（UFS-INVENTORY.md:1218）。
下一步：
  1) 核对 `[userdata]` 几何（0x113AF00/0x1D3AEFF、4096 B）与实机 GPT 一致，再按 48 GiB 重建镜像；flash 目标是 `unixnu` 而非 `userdata`（UFS-INVENTORY.md:1396-1398）。
  2) 实机确认根卷 UUID `04769D26-2CA0-4825-B443-E2E5F88300F2`：旧文档明确说它是 candidate 不是 measurement（UFS-INVENTORY.md:1236）。
  3) 只有重查 DMA 时才动 SMMU：map 0x15000000/0xd0000，只读 dump stream 0x0e0 与 0x4e0 的 SMR/S2CR（UFS-INVENTORY.md:338）。
最近验证：
  - 2026-11-16（历史环境）：双系统切分落地，两个 GPT 区域回读与计划镜像 byte identical；userdata 58.67 GiB / unixnu 48 GiB（UFS-INVENTORY.md:1342-1346）。
  - 2026-11-17（历史环境）：`verify-abi.py` 190/190 槽 PASS；存储链到 `bsd_init: done` + launchd（UFS-DEBUG-SUMMARY.md:5,86）。
已排除：
  - 手工 UTRD/UTP 命令：把固件虚拟地址当 DMA 物理地址 + 未配 SMMU → 灰屏重启；已用 `if (TRUE) { return; }` 摘掉（UFS-INVENTORY.md:210-217）。
  - `rd=md0` 旁路根认证：认证确实消失，但根指向不存在的 RAM 盘（UFS-DEBUG-SUMMARY.md:151）。
  - 组件配方强制的 `NATIVE_VERIFIED_BLOCK=1`：本板无法满足，改由 `build-sheng-ufs-dagu.py` 覆盖组件产物（UFS-INVENTORY.md:478-480）。
  - 用 macOS `TargetConditionals.h`（194 槽）编译存储类：与内核 190 槽基类不匹配（UFS-DEBUG-SUMMARY.md:197）。
