# gpu 状态
更新：2026-11-30（从 _work/archive 原稿重建；最后实测 2026-11-25，历史环境）

阶段：冻结（2026-11-25）。硬件正常，卡在 GPU SMMU 数据通路，剩下一步在安全侧（TZ/PIL），AP 侧不可完成。转做显示与用户态。

目标：A650（SM8250-AC，chipid 0x06050002，Adreno650v3）在 UniXNU 下可用——GMU 冷启动 → HFI 握手 → GX 上电 → CP/GPU 主体起来。**注意：这不是「出桌面」的前置**，桌面走 CPU 合成路径，GPU 只决定「谁来画」。（`_work/archive/GPU-KERNEL-NOTES.md:45`、`:171`）

在做：无（已冻结）。冻结前最后一条线是把问题从 XNU 提到 UEFI 之前，结论已完成。

卡住：GPU SMMU 的 TBU→TCU 数据面不完成任何事务。GMU/CM3 能执行我们的代码（`bc=0xa5` 内部写正常），但它的第一笔**外部** store 永不完成、也不报错（`bc=0xa1`，无 HardFault，SMMU 无对应 fault）。真固件启动早期必读内存，所以一释放就冻机，因此默认加载自写微固件。

下一步（重开条件：拿到安全侧初始化手段，或能在 TZ/hyp 里读出 GPU SMMU 配置）：
  1) 反汇编 `hyp.mbn`/`tz.mbn`/`xbl.elf`，找 qsmmuv500 初始化与 `IOMMU_SECURE_CFG` 处理 —— 直接回答「XBL 到底做了什么」。
  2) 查 Android 日志点名的两处：`IDR0.CTTW overridden by FW configuration`、`non-coherent table walk`，以及 `subsys-pil-tz` 加载的 `a650_zap` secure 固件。
  3) 若只为桌面，先不必回来：优先修「第一帧之后不再提交」的用户态问题。
  复现：刷对应 `dagu-measured/images/boot-v*.img`（**历史环境**），`boot-v64`/`v69` 信息量最大。

最近验证（2026-11-25）：
- Android/HyperOS 下 GPU 满速（`Adreno650v3`，670→305→400 MHz 变频，`gpu_busy 22%→68%`）→ 硬件本身好。（`_work/archive/gpu-re/00-STATUS.md:13`）
- v69：UEFI BDS 阶段只给 CX 上电、未做任何 SMMU 上下文编程，TBU ECATS 就 100000 次全超时 → 数据通路在 XNU 之前已死。（`_work/archive/gpu-re/00-STATUS.md:14`）
- v61/v62 决定性：关掉 context bank、TTBR0=0（不需页表走查）ECATS 仍超时；连 bypass + 物理地址都写不进 → 事务连 TBU 都没穿过。（`_work/archive/gpu-re/05-FINDINGS-20261124.md:203`、`:210`）
- sCR0=0x00260406 / sACR=0x1C 冷热启动与 UEFI 阶段一字不差 → 全局态是 XBL/ABL 留的；流表/CB 是未初始化 SRAM（`qcom,skip-init` 下正常）。

已排除：28 个变量已逐条上机（`_work/archive/GPU-STATUS.md:603`），只列类别：HFI 队列表与释放语义 · SID 选择与全路由 · S2CR 类型（TRANS/FAULT/BYPASS） · AHB fence · CX/GMU 电源时钟与 RSC/PDC ucode · TBU halt-resume 与 CB_RESUME · 页表/ACTLR 属性 · TCU 全局 TLB 失效 · 微固件写缓冲与屏障 · 绕过翻译的物理 DMA。

代码现状：`package/A650/`（`A650Gmu.*` 上游 kit 副本、`A650GmuPower.*`、`DaguA650Platform.cpp` 全部诊断探针、`DaguA650GmuEntry.c` 解析 boot-arg）；开关在 `board.toml` kernel_args：`dagu-a650=3`（冷启动）、`dagu-a650-stub=2`（微固件 oracle，默认）、`dagu-a650-fault`/`-bypass`/`-dump`。临时 UEFI 探针已移除。
