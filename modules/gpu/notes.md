# gpu 笔记（2026-11-30 重建；最后实测 2026-11-25，历史环境）
每条：结论 — 级别（已实测/已读取/待验证/已排除）— 来源（文件:行 + 片段）；路径相对 `UniXNU-dagu/`。
## 结论

- A650 硬件本身正常：Android/HyperOS 下满速运行，`Adreno650v3`、670→305→400 MHz 变频、`gpu_busy 22%→68%` — 已实测 — `_work/archive/gpu-re/00-STATUS.md:13`「Android/HyperOS 下 GPU 完全正常」
- 一句话定性：GPU 硬件是好的，卡在 GPU SMMU 数据通路，它在 XNU 之前就不工作，剩下一步在安全侧 — 已读取 — `_work/archive/gpu-re/00-STATUS.md:7`「卡在 GPU SMMU 的数据通路上」
- UEFI 阶段（我们一行 SMMU 代码都没跑）数据通路就已不工作 — 已实测 — `_work/archive/gpu-re/00-STATUS.md:14`「CX 上电后 TBU ECATS 跑满 100000 次超时」
- GMU 的第一笔外部写在任何配置下都不完成、也不报错 — 已实测 — `_work/archive/gpu-re/00-STATUS.md:15`「TRANS / FAULT / BYPASS+物理地址，`bc` 恒为 `0xA1`」
- XBL/ABL 不碰这块 SMMU — 已读取 — `_work/archive/gpu-re/00-STATUS.md:16`「二进制搜 `0x3da0000`/`0x3dc5000` 零命中」
- SMMU 全局态是引导器留的且各次启动一致 — 已实测 — `_work/archive/gpu-re/00-STATUS.md:17`「`sCR0=0x00260406`、`sACR=0x1C`，冷/热启动都一样」
- 流表/CB 是未初始化 SRAM，`qcom,skip-init` 下属正常 — 已实测 — `_work/archive/gpu-re/00-STATUS.md:18`「同启动内读数稳定、跨启动变化」
- v61 是决定性实验：关掉 context bank、TTBR0=0（都不需页表走查）ECATS 仍超时 — 已实测 — `_work/archive/gpu-re/05-FINDINGS-20261124.md:203`「ECATS **仍然超时**」
- 定性：GPU SMMU 数据通路（TBU→TCU）不完成任何事务，AP 侧可写寄存器全试过均无改变 — 已实测 — `05-FINDINGS-20261124.md:210`
- v69 原始数据：`sCR0=0x00260406`、`sACR=0x1C`、`tbu halt=0x00102000`、`ecats ack=0x00100001`、`spins=100000` — 已实测 — `05-FINDINGS-20261124.md:246`
- sCR0/sACR 是 XBL/ABL 在 UEFI 之前写好的，后来读到的值一字不差 — 已实测 — `05-FINDINGS-20261124.md:258`「我们后来读到的值一字不差」
- 微固件 oracle：`bc=0xa5` 证明 CM3 执行了我们的代码（内部写正常） — 已实测 — `_work/archive/GPU-STATUS.md:597`
- `bc=0xa1` 表示卡在第一条外部 store，第二条都发不出去 — 已实测 — `_work/archive/GPU-STATUS.md:598`
- 没有 `0xbadd`：HardFault 从未执行，不是总线错误而是永远不返回 — 已实测 — `_work/archive/GPU-STATUS.md:599`「不是总线错误，是永远不返回」
- AP 读物理 `0x60000000` 会挂，说明该地址无人应答（写不挂、只有读挂） — 已实测 — `05-FINDINGS-20261124.md:61`
- Android 侧取数通道全部关闭：无 debugfs、无 `/dev/mem`、无 `/proc/kcore`、地址被 `kptr_restrict` 置 0 — 已实测 — `05-FINDINGS-20261124.md:212` 起
- 唯一剩余方向是安全侧（TZ/PIL）：Android 经 `subsys-pil-tz` 加载 `a650_zap`，日志明写 CTTW 被 FW 覆盖 — 已读取 — `05-FINDINGS-20261124.md:308`
- 两处我们够不到的东西：`IDR0.CTTW overridden by FW configuration`、`non-coherent table walk` — 已读取 — `_work/archive/gpu-re/00-STATUS.md:30`
- 已排除 28 个变量，逐个上机验证 — 已排除 — `_work/archive/GPU-STATUS.md:603`「已排除（28 个变量，逐个上机验证）」
- 已排除类别（不逐条）：HFI 队列表与释放语义 · SID 选择/全路由 · S2CR 类型 · AHB fence · CX/GMU 电源时钟与 RSC/PDC ucode · TBU halt-resume 与 CB_RESUME · 页表/ACTLR · TCU 全局 TLB · 微固件写缓冲 · 绕翻译物理 DMA — 已排除 — `_work/archive/gpu-re/00-STATUS.md:22`–`:26`

## GMU 冷启动 / HFI / GX 到达位置

- CM3 冷启动稳定复现：`phase=8 blocks=16 fw_version=0x20010008 ready(fw=1 hfi=1)` — 已实测 — `_work/archive/GPU-STATUS.md:39`
- 八条 HFI 全部 ack，含 `id=14 (core_start)` — 已实测 — `_work/archive/GPU-STATUS.md:53`
- GX 上电成立：`gx_gdscr=0xf8222800 (pwr_on=1)`、`sptprac_pwr_clk=0x00000000` — 已实测 — `_work/archive/GPU-STATUS.md:61`
- 进度线：P2 GX 上电 ✅，终点与参考 `A650Gmu.c:376` 一致；卡在 GX 之后是因为 GMU 拿不到内存 — 已读取 — `_work/archive/GPU-STATUS.md:384`
- 更正：旧说「GPU CSR 访问不稳定、5 次镜像挂 5 处」不成立，10 次运行正常返回 `done (level 2)` — 已实测 — `_work/archive/GPU-STATUS.md:18` 起

## 微固件 oracle（最佳诊断工具）

- `dagu-a650-stub=2` 加载自写微固件（0x64 字节：向量表 SP=0x10007F80/reset=0x40 + 8 条 Thumb-2） — 已读取 — `05-FINDINGS-20261124.md:82`、`:84`
- 一次开机给两个判断量：`bc`（CM3 是否跑到 breadcrumb）、`dummy[0]`（共享内存写是否落地，期望 `0xdeadbeef`） — 已读取 — `05-FINDINGS-20261124.md:86`–`:90`
- 它能把「没跑 / 跑挂 / 出错跳转」分开，是这套硬件上最好用的诊断工具 — 已读取 — `_work/archive/gpu-re/00-STATUS.md:57`
- 真固件在 SMMU 不可用时会冻机（启动早期必读内存），所以默认用 `2` — 已读取 — `_work/archive/gpu-re/00-STATUS.md:47`

## 代码现状与开关

- `package/A650/`：`A650Gmu.*`（上游 kit rev a67a9bf 移植副本）、`A650GmuPower.*`、`DaguA650Platform.cpp`（含全部诊断探针）、`DaguA650GmuEntry.c`（boot-arg 解析） — 已读取 — `_work/archive/gpu-re/00-STATUS.md:33`–`:40`
- 开关在 `board.toml` 的 kernel_args：`dagu-a650=3` 冷启动、`dagu-a650-stub=2`、`dagu-a650-fault=1`、`dagu-a650-bypass=1`、`dagu-a650-dump=1` — 已读取 — `_work/archive/gpu-re/00-STATUS.md:46`–`:50`
- 临时 UEFI 探针已移除（`17c2af7`/`0e90a69`），诊断开关保留并文档化 — 已读取 — `_work/archive/GPU-STATUS.md:629`
- 复现任一实验：刷对应 `dagu-measured/images/boot-v*.img`，`boot-v64`/`v69` 信息量最大 — 已读取（**历史环境**）— `_work/archive/gpu-re/00-STATUS.md:56`

## 桌面是否需要 GPU（对显示的影响）

- GPU 不是「出桌面」的门槛：iOS 窗口服务在 CPU 上合成，把成品像素写进 `IOMobileFramebuffer` 的扫描输出 — 已读取 — `_work/archive/GPU-KERNEL-NOTES.md:45`
- 对「桌面出现」这件事什么都不用做；`board.toml` 已把 dagu 放在 CPU 提交路径上 — 已读取 — `_work/archive/GPU-KERNEL-NOTES.md:165`「对「桌面出现」这件事：什么都不用做」
- GPU 的收益是 Metal/Turnip 渲染能力（App 画面、壁纸、游戏），不是「桌面出现」——桌面在 GPU 之前就已在 — 已读取 — `_work/archive/GPU-KERNEL-NOTES.md:171`
- 因此 GPU 应从「出桌面前置」降级为「桌面之后增强」；当前唯一挡路的是「第一帧之后不再提交」 — 已读取 — `_work/archive/GPU-KERNEL-NOTES.md:165`、`:173`
- 若要复制 GPU，唯一参照是 alioth（同 chipid 0x06050002、同寄存器块），代价：不可上游 + 合成比 CPU 慢 3.5 倍 — 已读取 — `_work/archive/GPU-KERNEL-NOTES.md:168`–`:171`

## 冻结与重开

- 2026-11-25 冻结，转做显示与用户态；AP 侧（UEFI + XNU）已穷尽 — 已读取 — `_work/archive/gpu-re/00-STATUS.md:7`、`05-FINDINGS-20261124.md:304`
- 重开条件（隐含）：拿到安全侧初始化手段，或能在 TZ/hyp 里读出 GPU SMMU 配置；下一步是反汇编 `hyp.mbn`/`tz.mbn` 找 qsmmuv500 初始化 — 待验证 — `_work/archive/gpu-re/00-STATUS.md:55`「反汇编 `hyp.mbn`/`tz.mbn` 找 GPU SMMU 初始化」
- 另一条被点名但成本最高的路：反汇编 `xbl.elf`，直接回答「XBL 到底做了什么」 — 已读取 — `05-FINDINGS-20261124.md:226`
