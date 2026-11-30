# gpu notes（证据与变量矩阵）

更新：2026-11-30 23:55

## 当前基线（stub=2，micro 固件）

- 日志：`boot-canoaccel3-smp0-20261130-2245` → `DAGU-ADRENO` 段
- `phase=69`，`LoadAndStartHfi -> Timeout`，`returned 6`
- `fw_init=0x00000000`，`hfi=0x00000000`，`fw_ver=0x818c78cc`
- `blocks=2 memory_changed=1 reset_verified=1`
- `micro check stub=2 dummy[0]=0x0 dummy[1]=0x0 bc=0x000000a1`

## 变量矩阵（每次只改一个）

| stub | bypass | fault | bp | 目的 | 结果 |
|---|---|---|---|---|---|
| 2 | 0 | 0 | 0 | 基线（已有） | Timeout phase 69 |
| 0 | 0 | 0 | 0 | 真固件首次 | 待测 |
| 0 | 0 | 0 | 69 | 真固件停在 FW_INIT 前 | 待测 |
| 0 | 1 | 0 | 69 | GMU 走物理地址 | 待测 |
| 0 | 0 | 1 | 69 | SMMU stream 用 FAULT 路由 | 待测 |

## 待记录寄存器

- `CM3_SYSRESET`、`CM3_CFG`、`CM3_FW_INIT_RESULT`、`CM3_FW_VERSION`
- `GMU_AO_*` fault、`GMU_CM3_*` fault
- `SPTPRAC_PWR_CLK_STATUS`
- icache/dummy 区前 16 字节

## 已知事实

- `dagu-a650-stub=0` 真固件、`1` 4 字节 `b .` stub、`2` 0x60 字节 micro 固件（`DaguA650Platform.cpp:591-689`）
- `dagu-a650-bp=<phase>` 进入该 phase 时 spin（断电恢复）
- kit 冷启动代码与 host 测试：`A650Gmu.c`、`tests/A650GmuTests.c`
