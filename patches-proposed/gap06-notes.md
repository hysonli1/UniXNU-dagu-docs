# GAP-06（P1）AHB FENCE_RANGE 写入值 —— 补丁说明

- 补丁：`gap06-fence-range.patch`
- 目标：`package/Gpu/gmu/A650GmuColdStart.cpp`，1 个 hunk，**+11 / −2**
- 对应行动项：**FL-03**（`_work/reports/gpu-audit-master.md:189`）
- 应用面：当前 HEAD（`git apply --check` 通过）
- **结论先说**：0x80A008A0 的算术被我逐位核对了（= vendor msm 宏），**但"哪个值才正确"不能由 msm 一行断定**——mainline drm/msm 写的是**我们原来的值 0x802800A0**，且有真机 dump 佐证。本补丁按"同 SoC vendor 分支为准"改，风险等级比审计报告描述的更高，必须单独一轮真机（§4/§6）。这是本次三个补丁里唯一一个**建议 lead 二次确认后再合**的。

---

## 1. 改了什么

### 1.1 旧代码（HEAD `A650GmuColdStart.cpp:76-77`）

```cpp
/* a6xx_gmu.c:1024 GMU_FENCE_RANGE_MASK，vendor 二进制确认立即数 0x80A008A0。 */
constexpr UINT32 kFenceRange = (1u << 31) | (0xau << 18) | (0xa0u);
```
→ 注释说 0x80A008A0，代码算出 **0x802800A0**（注释与代码自相矛盾，这才是确凿的缺陷）。

### 1.2 新代码（补丁后 `:76-86`）

```cpp
constexpr UINT32 kFenceRange = (1u << 31) | ((0xau << 2) << 18) | 0x8a0u;   /* 0x80A008A0 */
```
表达式**逐字同构于 msm 宏**（`((0xA << 2) << 18)` 保持原样，不自己化简），这样代码与基准一眼可比；并补全注释，把两个上游的值都写进去。

使用点未动：`BootCm3` 的 boot 寄存器表 `:422-432`（`kGmuAhbFenceRange0` 在 `:424`，值在 `:429`），写的是同 SoC vendor 的 `A6XX_GMU_AHB_FENCE_RANGE_0`（窗口内 `0x9311`，`A650GmuColdStart.cpp:50`）。

---

## 2. 位域核对（要求项，逐位算过）

### 2.1 msm 那一行

`refs/dagu/Xiaomi_Kernel_OpenSource/drivers/gpu/msm/adreno_a6xx_gmu.c:1024`（code_fact，亲自读到）：

```c
/* A6xx GMU FENCE RANGE MASK */
#define GMU_FENCE_RANGE_MASK	((0x1 << 31) | ((0xA << 2) << 18) | (0x8A0))
```

拆成三段：

| 段 | 表达式 | 实际落到哪 | 值 |
|---|---|---|---|
| 高 | `(0x1 << 31)` | **bit 31** | 1 |
| 中 | `((0xA << 2) << 18)` = `0xA << 20` | **bit 23:20**（4 位） | **0xA** |
| 低 | `(0x8A0)` | **bit 11:0**（12 位） | 0x8A0（= bit11 + bit7 + bit5） |

合计 = `0x80000000 | 0x00A00000 | 0x000008A0` = **0x80A008A0**（python 验算：`hex((0x1<<31)|((0xA<<2)<<18)|(0x8A0)) == '0x80a008a0'`）。

**关键点**：中段是 `(0xA << 2) << 18`，先左移 2 再左移 18 —— 也就是说这个字段**基址在 bit20**，不是 bit18。
我们旧代码写的是 `(0xau << 18)`，少了那个 `<< 2`，于是 0xA 落在 **bit 21:18**（成了 bit21 + bit19），这才是"算错"的真正位置。
低段我们写了 `0xa0`，比 msm 少 bit11。

三处差异（XOR）：`0x802800A0 ^ 0x80A008A0 = 0x00880800` = **bit23（缺）+ bit19（多）+ bit11（缺）**。
（凭此订正审计报告：`gmu-hfi.md:177` 与 `power-clock.md:114` 写的 `XOR=0x00880020` 算错了——0x20 是 bit5，而 bit5 在两个值里都有（0xA0 与 0x8A0 都含 bit5）；也建议把"缺 bit23/bit11"补成"缺 bit23/bit11，多 bit19"。）

### 2.2 这个寄存器**没有公开位域**

- `msm/a6xx_reg.h:1112`：`#define A6XX_GMU_AHB_FENCE_RANGE_0		0x23B11` —— 只有地址。
- mesa `freedreno/registers/adreno/a6xx_gmu.xml:235`：`<reg32 offset="0x23b11" name="GMU_AHB_FENCE_RANGE_0"/>` —— 无 `<bitfield>` 子节点。

⇒ **"bit23:20 / bit11:0 叫什么名字"我无法给出**（无任何公开字段表），§2.1 的"高/中/低"只是**算术分解**，不是字段语义。这也意味着：不能靠"位域含义"推出正确值，只能以上游立即数为准 —— 而上游之间是矛盾的（§2.3）。

### 2.3 两个上游互相矛盾（这是本节最重要的发现）

| 来源 | 写的值 | 证据 |
|---|---|---|
| 同 SoC vendor kgsl（审计的流程基准） | **0x80A008A0** | `adreno_a6xx_gmu.c:1024` 宏 + `:1109-1110` `gmu_core_regwrite(device, A6XX_GMU_AHB_FENCE_RANGE_0, GMU_FENCE_RANGE_MASK)` |
| mainline drm/msm | **0x802800A0** | `a6xx_gmu_fw_start()` 里 `gmu_write(gmu, REG_A6XX_GMU_AHB_FENCE_RANGE_0, (1 << 31) | (0xa << 18) | (0xa0));` —— [xanmod/linux 镜像](https://github.com/xanmod/linux/blob/f9bff0e31881d03badf191d3b0005839391f5f2b/drivers/gpu/drm/msm/adreno/a6xx_gmu.c#3)、[LKML 补丁 v2](https://lkml.iu.edu/hypermail/linux/kernel/2305.2/05115.html) 引用同一行 |
| 真机 dump（mainline 5.8，a630） | 读回 **0x802800a0** | `.cache/mesa-work/src/freedreno/tests/reference/crash.log:2094`：`802800a0	GMU_AHB_FENCE_RANGE_0: 0x802800a0` |

即：**我们原来的值 == mainline 的值**，而且 mainline 真机读回就是它。审计说"与 msm 不符"时，比的是 **vendor** msm（这没错，`gpu-audit-context.md:31` 把 Xiaomi 内核定为流程基准），但报告没有提到 mainline 是另一方。

external 证据（网检，非本机文件，按纪律标注为**外部未校验数据**）：Konrad Dybcio 的 [PATCH v2 4/6](https://lkml.iu.edu/hypermail/linux/kernel/2305.2/05115.html) 给这行加的说明是——"there is some sort of a fault handler implemented in the GMU firmware which triggers when a certain bit is set, resulting in the M3 core not booting up the way we expect it to. **Write a magic value to a magic register** to hopefully prevent that from happening."
⇒ 这个寄存器在 mainline 眼里就是 **magic**，不是可推导的配置字段。这与 §2.2（无位域表）一致。

**所以"0x80A008A0 是否正确"的诚实回答是**：作为 vendor 分支的立即数，它**算术上正确**（我的表达式确实等于 msm 宏的值，python 验算通过）；作为"硬件唯一正确的 magic"，**未确认**——两个上游各用一个值，且都宣称在真机上能用。

---

## 3. 为什么仍然按 vendor 改

1. 审计的流程基准明确是 **同 SoC 的 vendor kgsl**（`gpu-audit-context.md:31`），本板 GMU 固件（`a650_gmu.bin`，`.cache/device-dump-20261201/`）来自 vendor 分支，vendor 与自家固件配套写的 magic 更可能对得上；
2. 现在的**注释与代码自相矛盾**，无论取值如何都必须修（本补丁两件事一起做，注释里两个值都留档）；
3. 表达式与 msm 逐字同构，未来对照不再走样。

---

## 4. 风险（本补丁最高）

| 风险 | 评估 |
|---|---|
| **改坏冷启动** | 这是 boot 关键 magic。但失败**是响亮的**：`BootCm3` 写完 12 个 boot 寄存器后立即逐个读回校验（`:440-448`），不匹配就打 `gmu: p5: reg 0x%x got 0x%x want 0x%x` 并 `return Result::Argument` → 冷启动失败、设备不发布，不会静默带病运行。 |
| **静默行为变化** | 若硬件对两个值都照单全收（旧值已在真机 `fw_init=0x100` 通过，说明 HW 接受 0x802800A0），那么改动的影响只体现在 GMU 的 AHB fence 范围行为（slumber/IFPC 期的 AHB 访问放行窗口）。当前**没有** IFPC/slumber（`power-clock.md:21` 的 P1 判定即建立在此），预期无可观察影响；一旦以后启用 IFPC，这个值才开始真正起作用。 |
| **回滚成本** | 一行常量；真机一轮即可判定。 |
| 与 kit 不一致 | kit `refs/dagu/UniXNU-sm8250-common/kits/Sm8250Platform/A650Gmu.c:33` 有**同一个错**（`#define FENCE_RANGE ((1u << 31) | (0xau << 18) | (0xa0u))`，用在 `:232`）。kit 属 `refs/`（只读、零修改），本补丁**不碰**；若要让 kernel 与 kit 一致，得走上游/feed 侧修改。这也是"两个上游并存"的第三个副本：**真机跑通的那套（kit）用的是 0x802800A0**。 |

---

## 5. 验证方法

### host

`A650GmuColdStart.cpp` 的 `kFenceRange` 是匿名 namespace 里的 `constexpr`，host 侧无法直接取。可行的 host 判据是**编译期常量检查**（随补丁一起加也行，本补丁未加）：

```cpp
static_assert(((1u << 31) | ((0xau << 2) << 18) | 0x8a0u) == 0x80A008A0u, "kFenceRange");
```

不建议在 host 上跑 `BootCm3`（它要真寄存器）。**本补丁的 host 验证就是语法/常量检查**：
已实测 `clang++ -fsyntax-only`（同 host 测试 flags，含 `-DDEBUGUTIL_HOSTED`）编译 `gmu/A650GmuColdStart.cpp` 通过；纯常量改动，无类型/告警风险。

### 真机（唯一有效验证）

单独一轮冷启动，按顺序看三条日志：

1. **写后读回**：不应出现 `gmu: p5: reg 0x9311 got 0x... want 0x80a008a0`（`:444-445`）。出现即"硬件不接受这个值" → 立刻回滚。
2. **fw_init**：`:455-456` 的 `gmu: p5: fw_version=0x...` 与随后 SYSRESET 释放；判据是审计基线 `fw_init = 0x100`（`gpu-audit-context.md:42`）。
3. **HFI 正常**：HFI 握手/投票日志无 `HFI` 错误；随后 `VF-01`（master `:227`）全链到插件连接成功。

若 1、2 都过但插件连接/渲染异常，说明 magic 值选错了分支（vendor vs mainline）→ 回滚本 hunk，只保留注释修正。

---

## 6. 集成节点

- 位置：`phase=fill`，**但不与 FL-01/FL-02 同批进同一次真机**——master `:189` 已明确"改动有风险，单独一轮真机"。
- 行动项：**FL-03**（master `:189`，`depends_on = —`）；模块报告侧对应 `power-clock` #1、`gmu-hfi` P1-2。
- 建议顺序：`FL-01+FL-02 → VF-01/VF-02` 通过后，再上 `FL-03 → 单独一轮 VF-01`。这样任何冷启动回归都能唯一归因到常量改动。
- FL-03 文本里"kit 侧同改或注释说明为何不改"：本补丁选择**不改 kit**（`refs/` 只读，且 `A650Gmu.c:33` 是参考项目真机在跑的值，改了会污染对照基线），在注释与本文里说明。

## 7. 疑点 / 未确认

1. **"哪个值是硬件真正要的"未确认**（§2.3）。本补丁选 vendor，理由是"同 SoC + 配套固件 + 审计基准"，但这仍是**推断**，不是读到的硬件事实。
2. **硬件是否对某些位做掩码未确认**：mainline dump 读回 0x802800a0 只能证明"写 0x802800a0 读回 0x802800a0"，不能证明"写 0x80A008A0 会读回什么"。真机 §5 第 1 条就是用来回答这个问题的。
3. **审计 XOR 数字有误**（0x00880020 → 应为 0x00880800），见 §2.1；建议 master `:130` 与 `gmu-hfi.md:177`、`power-clock.md:114` 一并订正。这不影响结论方向，但会影响"差在哪几位"的讨论。
4. 本补丁**不包含** `A650GmuAdapter.h:5-6` 那句"顺序与寄存器值均与两者核对过"的头注释修正（属 SK-05/FL-34 的注释清理），避免与本补丁的真机归因混淆。
