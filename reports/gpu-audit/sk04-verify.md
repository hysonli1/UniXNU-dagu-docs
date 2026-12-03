# SK-04 真机回归验证（2026-12-04）

- 镜像 `boot-sk04-20261204-0325.img` sha256 `5bde66bd8b1460b9baad8e2aa1b9cc75b75e072d1af0027e5b1e8c5dd151dfac`
- 日志 `gen/bootlog/boot-sk04-20261204-0325/untagged-031343/msgbuf.txt`（boot_id=605277289，跑到 112.1s）

## bring-up 段对比（对照 SK-03，屏蔽 file:line/PA/硬件读数）

两侧 309 / 308 行，差异 **3 行**：
1. `published AGXAccelerator` 行序交错（线程）；
2. **`accelerator instance registered manually (no driver would)` 在 SK-04 中未出现** —— 已查清，非回归。

## 关于第 2 条差异的判定（关键）

`A650Publish.cpp:390-412` 是**兜底路径**：先查 `IOService::serviceMatching("AGXAccelerator")` 是否已能查到实例；
只有 `tracked == false` 时才手动 `addInstance` 兜底。

| 日志 | tracked 状态 | 走的路径 |
|---|---|---|
| SK-03 | false | 手动 `addInstance` 兜底 |
| SK-04 | **true**（personality 驱动的实例已被匹配登记） | 跳过兜底（**这才是期望路径**） |

两侧最终判据完全一致：
```
[45.06] accelerator personality registered (IOClass=AGXAccelerator…)
[45.09] matching IOAcceleratorES -> 1 service(s), first=AGXAccelerator
[45.18] === published: NativeAdrenoGpu (abi=2, open type=0x4147 …) ===
```
⇒ Metal 的发现链路仍然通，差异只是"兜底是否被触发"这一时序现象。

## 结论

**SK-04 PASS**：删空壳死代码未改变任何寄存器序列、发布结果与发现链路。
