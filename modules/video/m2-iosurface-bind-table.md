# M2 绑定表：`IOSurface` KPI（21H461 dagu `kernel.macho`，逐字节实证）

> 归档日期 2026-12-13。本文是 M2 Wave 1（`m2-iosurface-bridge`）的**唯一地址口径**。
> 所有条目都在本机 `out/dagu/ipados-17.7.11-21H461/dagu/kernel/kernel.macho` 内用
> `llvm-objdump -D --start-address=<dagu VA> --stop-address=<dagu VA+0x..>` 读出**真实首指令**，
> 序言与函数体语义同时核对；不采信任何"按名字链接"的路子（该镜像 **0 个** `IOSurface*` 导出，见
> `m4-iosurface-nv12-spec.md` §1）。

## 0. 地址口径（必须分清的三层）

| 层 | 值 | 说明 |
|---|---|---|
| 工厂 kernelcache VA | `dagu VA + 0x1000000` | 例如 `0xfffffff004b9ed10` ⇒ 工厂 `0xfffffff005b9ed10` |
| dagu `kernel.macho` 链接 VA | 见下表 | 段 `__PLK_TEXT_EXEC,__text` 起址 `0xfffffff004920000`（`llvm-objdump` 直接认这个地址） |
| 运行时地址 | `dagu VA + vm_kernel_slide` | `vm_kernel_slide` **是导出的**：`nm` ⇒ `fffffff00721e138 S _vm_kernel_slide`（`__DATA_CONST,__const`，8 字节 `vm_offset_t`） |

- 绑定纪律：**先读 8 字节序言 `memcmp`，不符即拒绝并返回 `kSurfaceErrPrologueMismatch`**，绝不裸跳。
  本仓先例：`_native_legacy_vsync_notify` 的 6/6 字节校验（`_work/modules/display/notes.md` §2.1）。
- `DaguVideoSurface.cpp` 的核内实现取地址顺序：`dagu_va + slide` → `dagu_va`（两个候选都过序言校验才用；
  本板曾按"链接 VA 即运行时 VA"调试，因此保留第二候选，仍然是 fail-closed）。

## 1. 12 项已验证绑定（dagu VA + 8 字节序言）

| # | 名字 | dagu VA | 8 字节序言 | 签名 / 返回 | 证据 |
|---|---|---|---|---|---|
| 1 | `IOSurfaceRoot::lookupSurface` | `0xfffffff004baa72c` | `f6 57 bd a9 f4 4f 01 a9` | `void* (root, UINT32 id, void* task)`，`+1` retained，失败 `nullptr` | `stp x22,x21,[sp,#-0x30]!; stp x20,x19,[sp,#0x10]`，`x1→x22`、`x2→x21` |
| 2 | `IOSurface::deviceLockSurface` | `0xfffffff004ba0f70` | `f4 4f be a9 fd 7b 01 a9` | `INT32 (surface, UINT32 options)`，`options=0` | `stp x20,x19,[sp,#-0x20]!; stp x29,x30,[sp,#0x10]` |
| 3 | `IOSurface::deviceUnlockSurface` | `0xfffffff004ba0fc8` | `f4 4f be a9 fd 7b 01 a9` | `INT32 (surface, UINT32 options)`，`options=0` | 同上；**标脏**：全局写计数 +1、`surface+0x3b0 \|= 0x1c` |
| 4 | `IOSurface::getMemoryObject` | `0xfffffff004b9ead0` | `00 18 40 f9 c0 03 5f d6` | `void* (surface)`，**借用** `[surface+0x30]` | `ldr x0,[x0,#0x30]; ret`（`0x4b9eac8` 是同体别名） |
| 5 | `IOSurface::getID` | `0xfffffff004b9ebb4` | `00 10 40 b9 c0 03 5f d6` | `UINT32 (surface)` = `[+0x10]` | `ldr w0,[x0,#0x10]; ret` |
| 6 | `IOSurface::getSeed` | `0xfffffff004b9ec14` | `00 9c 40 b9 c0 03 5f d6` | `UINT32 (surface)` = `[+0x9c]` | `ldr w0,[x0,#0x9c]; ret` |
| 7 | `getPixelFormat` | `0xfffffff004b9ebac` | `00 80 40 b9 c0 03 5f d6` | `UINT32` = `[+0x80]` | `ldr w0,[x0,#0x80]; ret` |
| 8 | `getPlaneCount` | `0xfffffff004b9ebf4` | `00 98 40 b9 c0 03 5f d6` | `UINT32` = `[+0x98]` | `ldr w0,[x0,#0x98]; ret` |
| 9 | **G1** `getPlaneOffset` | `0xfffffff004b9ed10` | `fd 7b bf a9 fd 03 00 91` | `UINT64 (surface, UINT32 plane)` | plane0 `add x8,x0,#0x78`；条目 `add x8,x8,#0x18`；`ldr x0,[x8]` |
| 10 | **G2** `getAllocSizeOfPlane` | `0xfffffff004b9ede4` | `fd 7b bf a9 fd 03 00 91` | `UINT64 (surface, UINT32 plane)` | plane0 `add x8,x0,#0x90`；条目 `+#0x28`；`ldr x0,[x8]` |
| 11 | **G3** `getWidthOfPlane` | `0xfffffff004b9eeb8` | `fd 7b bf a9 fd 03 00 91` | `UINT64 (surface, UINT32 plane)` | plane0 `add x8,x0,#0x58`；条目 `+#0x00`；`ldr x0,[x8]` |
| 12 | **G4** `getHeightOfPlane` | `0xfffffff004b9ef84` | `fd 7b bf a9 fd 03 00 91` | `UINT64 (surface, UINT32 plane)` | plane0 `add x8,x0,#0x60`；条目 `+#0x08`；`ldr x0,[x8]` |
| 13 | **G5** `getBytesPerRowOfPlane` | `0xfffffff004b9f1fc` | `fd 7b bf a9 fd 03 00 91` | `UINT64 (surface, UINT32 plane)` | plane0 `add x8,x0,#0x68`；条目 `+#0x20`；`ldr x0,[x8]` |

（表宽 "12 项" 指 6 个标量/对象 + 5 个 plane getter + `lookupSurface`；上表 1–13 编号是为了排版，
`DaguVideoSurface.cpp` 的 `kBindTable[]` 共 **13** 条。）

### 1.1 G3/G4/G5 的入口形态（重要）

`G1..G5` 的 `plane == 0` 走**对象内联字段**（不进 plane 数组），只有 `plane != 0` 才走 `[surface+0x180]`
的数组；五者序言完全一致（`fd 7b bf a9 fd 03 00 91`），因此**必须靠第 9 项以后的 `add x8,...` 立即数区分**，
不能只比序言。已逐条反汇编确认：`0x78 / 0x90 / 0x58 / 0x60 / 0x68` 五个立即数分别对应
offset / allocSize / width / height / bytesPerRow，与 `m4-iosurface-nv12-spec.md` §3 的字段表**完全一致**。

- 越界行为：`plane >= planeCount` 或 `[+0x180] == 0` 且 `plane != 0` ⇒ 返回 0（有 slog 分支，不发 panic）。
- 返回宽度：五者都是 `ldr x0`（**64 位**），不是 `ldr w0`。头文件里 `SurfacePlaneGetter` 因此声明为
  `UINT64 (*)(VOID *, UINT32)`；调用方截断到 `UINT32` 前先做边界校验（本桥接层就是这么做的）。

## 2. `allocateKernelMemory` 的真实序列（用户态建 surface ⇒ 内核取设备地址）

`AppleD5500.kext` 的 `allocateKernelMemoryInternal`（工厂 `0x63635d234`，`sel0` 处理器
`0xfffffff006363700` 调用，证据见 `m2-apple-d5500-spec.md` §1.2）逐字复刻为：

```
ctx+0x2780        = IOSurfaceRoot 服务对象（start() 里 waitForService 取得）
lookupSurface(root, surfaceID, task)      -> IOSurface*（+1 retained；失败串 "kAllocMapTypeIOSurface - lookupSurface failed"）
deviceLockSurface(surf, 0)                -> 失败串 "deviceLockSurface returned %d"
getMemoryObject(surf)                     -> 借用 IOMemoryDescriptor*（[surf+0x30]）
prepare(md, kIODirectionInOut); md->map() -> IOMemoryMap*：getVirtualAddress() / getLength()
…（Apple：AddMemDescToGart；本仓：Iris2Smmu 散页导入）
deviceUnlockSurface(surf, 0)              -> 发布/标脏（见 §3）
```

- **不需要** `IOConnectMapMemory64` 语义：共享协议只是"用户态建 IOSurface，只传 ID"。
- 我们的对应实现：`SurfaceBridge::MapById()`（host 可单测）+ `MakeKernelSurfaceOps()`
  （核内 5 跳，见 `services/DaguVideoSurface.cpp`）。顺序、失败回退层次一一对应：
  任一步失败 ⇒ `unlock → unmap(mem_map/mem_desc) → release(surface)`，零泄漏。
- 映射成功后才 `query_geometry`（用 G1–G5 而非裸偏移读，避开"野指针读 `[+0x180]`"风险）。

## 3. `+0x10`(ID) / `+0x9c`(seed) / `0x410` 记录 `+0x9c`(ringOffset)

| 对象 | 偏移 | 语义 | 纪律 |
|---|---|---|---|
| `IOSurface` | `+0x10` | **ID**（`getID`） | 只读；`lookupSurface` 的入参就是它 |
| `IOSurface` | `+0x9c` | **seed**（`getSeed`） | **绝不裸写**：`0` 是未初始化哨兵，`0x100/0x400/0x700` 是特殊值 |
| 记录区 | `base + ringSize + 0x410*slot` 的 `+0x9c` | **ringOffset**（每帧输入环写偏移） | 与上一行**是不同对象**，`0x9c` 只是巧合；混写会毁掉 seed |

- **seed 的唯一安全改法**：`deviceLockSurface(s, 0)` + `deviceUnlockSurface(s, 0)`——这正是
  `AppleD5500.kext` 自己做的（unlock 内部抬全局写计数并置 `surface+0x3b0 |= 0x1c`）。
  本桥接层把它收敛成 `SurfaceBridge::MarkDirty()`，并在写像素/写 ring 记录之后调用。
- seed 闸门：`OfflineMetalFrontend.mm:311`、`NativeMetalYCbCr.rs:283` 只看 seed；
  **seed 不变 = 整帧早退**。所以"写完最后一字节 + `dc civac` + `dsb sy` + MarkDirty"是一个原子发布步骤，
  顺序不能反（先 MarkDirty 会让 DPU 扫到半发布帧）。
- 记录区容量：`ringSize + 0x410*(slot+1) <= surface 映射尺寸`，`slot = frameIndex & 0xF`（16 槽，尾部 64 KiB）。

## 4. 对象布局（本表用到的那部分）

```
IOSurface:
  +0x10  u32   id            (getID)
  +0x30  ptr   memory object (getMemoryObject, 借用)
  +0x58  u64   width         (G3, plane 0)
  +0x60  u64   height        (G4, plane 0)
  +0x68  u64   bytesPerRow   (G5, plane 0)
  +0x78  u64   planeOffset   (G1, plane 0)
  +0x80  u32   pixelFormat   ('420v'/'420f' 等)
  +0x90  u64   allocSize     (G2, plane 0)
  +0x98  u32   planeCount
  +0x9c  u32   seed          (getSeed)
  +0x180 ptr   plane array   (条目 stride 0x38)
  +0x188 u32   plane array capacity
plane 条目:  +0x00 height? -> 见下表
```

| 字段 | plane 0 内联 | 条目内偏移 | 宽度 |
|---|---|---|---|
| width | `+0x58` | `+0x00` | u64 |
| height | `+0x60` | `+0x08` | u64 |
| planeOffset | `+0x78` | `+0x18` | u64 |
| bytesPerRow | `+0x68` | `+0x20` | u64 |
| allocSize | `+0x90` | `+0x28` | u64 |

（条目 stride `0x38`，容量字段 `+0x188`；越界返回 0。）

## 5. 使用纪律（写代码时照着做）

1. **只走本表**：任何"猜一个 `+0x…` 偏移"的读都要先过 `metaCast("IOSurface")` + 指针窗口校验；
   能用 G1–G5 的地方不要裸读。
2. **fail-closed**：序言不符 ⇒ 不绑定、不跳转、返回 `kSurfaceErrPrologueMismatch` 并打印
   `name / dagu VA / expected / actual`。
3. **一行一 memcpy**：IRIS2 线性 NV12 是 512 对齐（`y_stride=ALIGN(w,512)`、`y_scanlines=ALIGN(h,512)`），
   surface `bpr` 通常 < 512 ⇒ 逐行拷（`core/Iris2BufferCalc.h` §1）。
4. **cache**：`dc civac` + `dsb sy`（`ctr_el0` 取行宽），与 `A650BoCache::MaintainPhysicalRange` 同纪律。
5. **发布顺序**：像素/记录写完 → `dc civac` → `dsb sy` → `MarkDirty`（= lock+unlock）→ 再 swap。

## 6. 复核命令

```bash
K=out/dagu/ipados-17.7.11-21H461/dagu/kernel/kernel.macho
D=/opt/local/libexec/llvm-20/bin/llvm-objdump
$D -D --start-address=0xfffffff004b9ed10 --stop-address=0xfffffff004b9ed60 $K   # G1
$D -D --start-address=0xfffffff004b9eeb8 --stop-address=0xfffffff004b9ef20 $K   # G3
nm -a $K | grep _vm_kernel_slide        # => fffffff00721e138 S _vm_kernel_slide
```
