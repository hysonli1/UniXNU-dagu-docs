# GPU 信息收集清单（GMU cold start / AGX 前置）

更新：2026-12-01
原则：能从未启动的硬件/分区/设备树读到的，先收集；不要等到写代码时再猜。

| # | 信息 | 用途 | 获取方式（TWRP/宿主） | 状态 |
|---|---|---|---|---|
| 1 | 设备原生 `a650_gmu.bin`、`a650_sqe.fw` 的 sha256 | 确认参考固件是否与设备一致；FIRMWARE.md 现用 Debian 参考版 + 设备 ZAP | 从 `/vendor/firmware_mnt/image/` 导出；对比 `package/A650/firmware/FIRMWARE.md` | 待做（只提取了 ZAP） |
| 2 | 设备 DTB 的 GPU 节点：`reg`、`reg-names`、`clocks`、`power-domains`、`iommus`、`qcom,gmu`、`opp-table` | 确认 8 个窗口基址/大小、SMMU stream ID、时钟/电源域 | TWRP：`adb pull /sys/firmware/fdt`，宿主 `dtc -I dtb -O dts` | 待做 |
| 3 | AOP command DB（0x80860000，0x20000）内容 | `gfx/mx/cx` OPP 表 + SH0/MC0/ACV/CN0 BCM 地址，`A650GmuColdStart` 必需 | TWRP 读保留内存（`/dev/mem` 或 AOP 分区）后按 `A650GpuCommandDbParse` 验证 | 待做 |
| 4 | GPU SMMU 的 stream ID / SMR 配置基线 | 避免“取指 fault vs 数据 fault”误判 | 旧路径 `dagu-a650-dump=1` 的 SMMU/TBU 输出已有一份；补一份更大范围 | 部分 |
| 5 | GPUCC/GCC 时钟树与当前频率、GDSC 状态 | M2 时钟投票要对齐 vendor 值 | 旧路径 `M3/M5/D1` 日志已记录；需要 vendor 侧（Android 开机日志）对照 | 部分 |
| 6 | GPU_ID / RBBM / 芯片 speed bin / features | 判断 A650 变体、CP 特性、Metal 能力 | GPU 上电后读寄存器（新框架 M1/M2 只读） | 待做 |
| 7 | CP/SQE 固件与 ZAP 的签名/加载要求 | M5 CP init | ZAP 已从设备导出；SQE 需设备版对比 | 部分 |
| 8 | Apple AGX/IOGPU 驱动期望的服务名与属性 | M6 Metal 能创建 device | 逆向 `IOAccelerator`/`AGXAccelerator` kext 的匹配属性与 userclient 表 | 待做 |
| 9 | Linux msm a650 参考：`a6xx_gmu.c`、`a6xx.xml.h`、`gpucc-sm8250.c`、`cmd-db.c` | 寄存器/时序对照 | 本机/上游 kernel 源码（已有 kit 注释引用） | 已有部分 |
| 10 | 设备原厂开机日志中 GPU 相关行（Android 侧） | 对照 vendor 的初始化顺序与投票值 | 从 Android `dmesg`/logcat 抓一份正常启动 | 待做 |

## 优先顺序

1. **#2 DTB** + **#3 cmd-db**：直接决定 P2/P3 能否跑通；
2. **#1 固件 hash**：#6 芯片信息：决定用哪套固件与特性；
3. **#8 AGX 期望**：M6 的设计输入，可以晚做，但越早越能避免 publish 出“对不上”的服务。
