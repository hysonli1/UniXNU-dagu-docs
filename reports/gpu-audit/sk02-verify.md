# SK-02 真机回归验证（2026-12-04）

- 新镜像 `gen/img/boot-sk02-20261204-0255.img` sha256 `0d8bb784680716b42641dd751260efc8b5137acc36e891b9a2c5c50894ea5dde`
- 新日志 `gen/bootlog/boot-sk02-20261204-0255/untagged-025728/msgbuf.txt`（boot_id=760551590，跑到 166.7s）
- 对照 SK-01：`gen/bootlog/boot-sk01-20261204-0235/untagged-023009/msgbuf.txt`（跑到 77.5s）

## 判据一：四行关键标记

| 标记 | SK-01 | SK-02 |
|---|---|---|
| `Kext registered class DaguGpuBringUpService` | 53.696s | 34.519s |
| `dagu_platform_late_init() registered=1` | 57.797s | 38.619s |
| `start(provider=IOResources)` | 58.044s | 38.876s |
| `published: NativeAdrenoGpu` | 72.498s | 53.336s（`A650Publish.cpp:566`，行号已随拆分变化） |

## 判据二：bring-up 段语义对比（屏蔽 file:line/PA/elapsed/硬件读数）

两侧 308 / 309 行，差异 **11 行**，全部可解释：

1. `Kext registered class AGXDeviceUserClient` 与 `AGXAccelerator` 两行**跨行交错**（注册顺序随机）；
2. `sCR0 wrote=0xe71c36`（SK-01）vs `0xe61c36`（SK-02）—— 与 p1b↔SK-01 完全相同的 bit16 波动，**证明这是启动间硬件复位态差异**，不是代码；
3. `registry property read[3]: IOBusyInterest` 位置交错；
4. `accelerator metaclass=0xfffffff00c175330` → `...3a8` —— **内核代码布局变化导致元类地址不同**（拆分后 TU 顺序变了，预期）；
5. `accelerator instance registered manually (no driver would)` 位置交错。

**CP 消费序列、SMMU 路由、GMU 冷启动（fw_init=0x100）逐行完全一致。**

## 结论

**SK-02 PASS**。差异仅剩：行号重排（预期）、元类地址（预期）、线程交错（预期）、硬件读数抖动（已证实与代码无关）。
