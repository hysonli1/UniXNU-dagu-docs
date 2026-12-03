# Vendor 启动日志证据（kgsl-boot.log）

> 来源：`UniXNU-dagu/kgsl-boot.log`（用户 2026-12-02 从设备 `/dev/kmsg` 导出，19,223 行）。
> 用途：**运行期**证据，用于交叉验证静态事实。每条给行号。

## A. 电源/时钟供应关系（运行期确认）

| # | 事实 | 日志行 |
|---|---|---|
| A1 | `gpu_cx_gdsc` 由 `pm8150_s3_level` 供电 | 327 |
| A2 | `gpu_gx_gdsc` 由 `pm8150a_s1_level` 供电 | 331 |
| A3 | `pm8150_s3_level` 自身由 `pm8150a_s3_level` 供电 | 257 |
| A4 | `gpu_cc-kona 3d90000.qcom,gpucc: Registered GPU CC clocks` | 377 |
| A5 | GPUCC 是 regulator.4 / regulator.1 的 consumer | 371/374 |

## B. 探测顺序（时间戳，毫秒）

```
t=167 ms   regulator 供应关系注册（gpu_cx_gdsc / gpu_gx_gdsc）
t=199 ms   GPUCC 时钟控制器 probe（Linked regulator → Registered GPU CC clocks）t=204 ms 完成
t=248 ms   arm-smmu 3da0000.kgsl-smmu  probe
t=907 ms   3d6a000.qcom,gmu probe（gmu_user / gmu_kernel 建 iommu group）
t=908 ms   3d00000.qcom,kgsl-3d0 probe（gfx3d_user / gfx3d_secure 建 iommu group）
t=5913 ms  a650_sqe.fw 加载
t=5915 ms  a650_gmu.bin 加载
t=5953 ms  a650_zap 载入到 PA 0xea200000
t=5969 ms  a650_zap: Brought out of reset
```

结论：**SMMU 先于 GMU 先于 KGSL device**；固件与 ZAP 是**首次 open 时惰性加载**，不在 probe 阶段。

## C. SMMU 事实（运行期确认，与静态事实吻合）

| # | 事实 | 日志行 |
|---|---|---|
| C1 | `non-coherent table walk` | 431 |
| C2 | `IDR0.CTTW overridden by FW configuration` → **固件已预配置 SMMU** | 434 |
| C3 | `stream matching with 6 register groups` → 与 `ID0` low byte `0x06`（NUMSMRG=6）一致 | 437 |
| C4 | GPU SMMU 与 apps-smmu（`15000000.apps-smmu`，87 groups）是两个实例 | 445/448 |

## D. GMU / ioMMU 分组（运行期确认 SID 归属）

| # | 事实 | 日志行 |
|---|---|---|
| D1 | `gmu_user` → 挂在 `3da0000.kgsl-smmu`，iommu group **32** | 2399-2402 |
| D2 | `gmu_kernel` → 同一 SMMU，iommu group **33** | 2403-2406 |
| D3 | `gfx3d_user` → group **34** | 2419-2422 |
| D4 | `gfx3d_secure` → group **35** | 2423-2426 |
| D5 | GMU 与 kgsl-3d0 都是 regulator.62/.63 的 consumer | 2393/2396, 2413/2416 |

**含义**：GMU 的两条流（user/kernel）和 GPU 的两条流（user/secure）是**四个独立 iommu group**，共用一个 SMMU 实例的不同 CB。

## E. ZAP / PIL（运行期确认）

| # | 事实 | 日志行 |
|---|---|---|
| E1 | `subsys-pil-tz soc:qcom,kgsl-hyp` 注册，`qcom,firmware-name=a650_zap` | 1022/1025 |
| E2 | `minidump-id not found for a650_zap`（无 minidump 段表） | 1021 |
| E3 | `a650_zap: loading from 0x00000000ea200000 to 0x00000000ea201000` | 8950 |
| E4 | `a650_zap: Brought out of reset` → **ZAP 在 Android 上成功启动** | 8961 |
| E5 | 加载顺序：`.mdt` → `.b02`（日志可见；`.b00/.b01` 未打印） | 8941-8960 |

**含义**：ZAP 走的是 `subsys-pil-tz`（TZ/SCM 鉴权），在 Android 上可用。XNU 侧要复现这条路径必须自己实现 SCM/PIL 调用。

## F. 与静态事实的差异记录

| 项 | 静态（DTS/源码） | 运行期（本日志） | 处理 |
|---|---|---|---|
| SMR group 数 | `ID0=0x4c017e06` → 6 | `6 register groups` | 一致 ✅ |
| SMMU 是否固件预配置 | DTS `qcom,skip-init` | `IDR0.CTTW overridden by FW configuration` | 一致 ✅ |
| ZAP 是否需要 TZ | 源码 `subsystem_get` → `scm_call2` | `Brought out of reset` 经 `subsys-pil-tz` | 一致 ✅ |
| GPU 频率档 | DTB OPP 表 | sysfs `670/587/525/490/441.6/400/305 MHz` | 一致 ✅ |
| GPU 型号 | DTB `chipid=0x6050002` | sysfs `Adreno650v3` | 一致（v3 = minor/patch 编码） ✅ |
