# display 状态

更新：2026-11-30（从 _work/archive 原稿重建；最后实测 2026-11-20，历史环境）

阶段：内核驱动链路全通，卡在用户态 UI 合成；P4-A（进 SpringBoard）进行中，P4-B/C 未开始。
目标：dagu（SM8250-AC，1600×2560）裸机由固件 GOP 帧缓冲显示到苹果 logo，并最终进 SpringBoard 桌面，与 Android 双系统共存。

在做：
- 帧已能上屏并显示苹果 logo，内核文字控制台已释放（`dagu_video_console_active=0`），131 进程、稳定 284 秒零崩溃。
- 链路逐项对齐：固件 GOP `0x9c000000 / stride 6400 / 32bpp` → `GopFramebuffer` 链进内核 → 180 个 `IOMobileFramebufferLegacy` 方法靠 vtable 重定位绑定（无符号表）→ `stage=10` 发布 → presenter `attached=1 started=1` → swap `accepted=1 reason=0` → copy/retire。
- `/chosen/display-scale=2` 已定为 SpringBoard `sig=5` 崩溃根因的修法。

卡住：
- **不进桌面/SpringBoard**：停在苹果 logo，无欢迎界面；`accepted=4` 次 copy，对应参考板 e5「有 swap 无 copy」的早期状态（e5 出可见 UI 需 32 次真实 copy）。
- 崩溃点已定位到 `FrontBoardServices +0xf744` 的 `brk #0`（`__builtin_trap` 类落点），但未取到断言原文/selector。
- 明确未做：背光 KTZ8866 @ I2C 0x11（面板走默认亮度）、触控 Himax SPI（进桌面后必需）。

下一步：
  1) 按 `--skip-setup` + `skip_setup_args=["--no-auto-dim"]` + `lite=2` 重做 Data seed，并写入 `CAEnableDeepFramebuffer=false`（需重做 prebuilt `data-21H461.dbr`）。
  2) 确认 `[adt.chosen.u32] "display-scale" = 2` 已生效，并复核 FrontBoardServices 崩溃是否随之消失。
  3) 读 e5 的 `gpu-r390-evidence.json`：判定 21H461 桌面是否必须 GPU 合成，再决定「继续查 UI 会话」还是「攻 Adreno 650」。

最近验证：`accepted=1 reason=0`、`verify_swap failed` 从 506 → 0；`metaclass 0xfffffff006b35940` 与 `classSize 0x18a0` 精确匹配；四色带 + 苹果 logo 实际显示。

已排除：iOS 27 线 sheng 的行为不可作 21H461 依据；7 个 LEAF 槽实现（tripwire）；iOS 17 无默认 surface 机制；跨版本搬 `0x2100/0x2118` 偏移（越界 0x878）；BGRA→RGB565 转换；fence/ownership（无 GPU）。
