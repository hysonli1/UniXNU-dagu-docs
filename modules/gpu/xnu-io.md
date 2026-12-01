# XNU IOKit 接缝静态调研（S4/S5/S6，2026-12-01）

来源：本机构建树里的 XNU 头文件
`out/dagu/ipados-17.7.11-21H461/dagu/tree/.cache/xnu-work/iokit/IOKit/`；
本仓库内未找到 GPU 之外的 IOKit 事件源使用示例（已搜索 `package/`）。

## S4 中断：IOInterruptEventSource（✅ API 存在）

`IOInterruptEventSource.h`：

- 类：`IOInterruptEventSource : IOEventSource`；
- 工厂：
  ```cpp
  static IOInterruptEventSource *
  interruptEventSource(OSObject *owner,
                       Action action,
                       IOService *provider,
                       int intIndex = 0);
  ```
- **创建时默认 disabled**（头文件注释明确）；
- `virtual void enable()` / `disable()`；
- level-triggered 时 primary interrupt 自动 disable，回调后自动 enable；
- 需要 `IOWorkLoop::addEventSource()` 注册。

GPU 用法（计划）：
- `A650KernelIrq::Configure(data, request_only=true)`：创建 4 个 source（GPU 0x12c、HFI 0x130、GMU 0x131、SMMU）但不 enable；
- `Enable()`：逐个 `enable()`；
- action 里只做最小状态置位，具体处理跑在 workloop。

## S5 定时：IOTimerEventSource（✅ API 存在）

`IOTimerEventSource.h`：

```cpp
static IOTimerEventSource *timerEventSource(OSObject *owner, Action action);
IOTimerEventSource(uint32_t options, OSObject *owner, Action action);
virtual IOReturn setTimeoutUS(UInt32 us);
virtual IOReturn setTimeoutMS(UInt32 ms);
virtual void enable(); virtual void disable();
```

用途：GMU `FW_INIT` 轮询超时（Linux 100 ms）、HFI 命令超时（100 ms）。
注意：需要 workloop；不能在中断上下文调用。

`IODelay(us)` 仍可用于短延时（P0 已接到 `A650KernelIo::DelayUs`）。

## S6 workloop / command gate（✅ API 存在）

`IOWorkLoop.h`：

```cpp
static IOWorkLoop *workLoop();
virtual IOReturn addEventSource(IOEventSource *);
virtual IOReturn removeEventSource(IOEventSource *);
virtual IOReturn runAction(Action action, OSObject *target, void *a0, ...);
```

`IOCommandGate.h`：

```cpp
static IOCommandGate *commandGate(OSObject *owner, Action action = nullptr);
virtual IOReturn runAction(Action action, OSObject *target, void *a0, ...);
```

设计：
- `GpuDevice` 由 IOService 壳持有后，workloop 由 IOService 提供；
- GMU/HFI 的状态机放在 workloop action 里，`GpuContext`/`GpuDevice` 只做同步调用；
- `IOCommandGate` 用于保护 stage 状态和寄存器序列，防止与中断并发。

## 接入点（按现有接口）

| 现有接口 | XNU 实现 |
|---|---|
| `GpuIrq::Configure/Enable/FaultDetectInit` | `IOInterruptEventSource` + workloop |
| `Gmu::WaitFwInit` / HFI 超时 | `IOTimerEventSource::setTimeoutUS` + `IODelay` |
| `Gmu::HfiProtocolStart` 异步回包 | workloop + HFI 中断 action |
| `GpuDevice::Start/Stop` | IOService `start/stop` 壳（P6） |

## 阻断/未确认

- 本仓库没有可参考的 IOKit 事件源用法（只有头文件），需要新写；
- `IOService` provider 的 interrupt 资源来自设备树；XNU 侧 GIC SPI 路由尚未验证；
- workloop/命令门与 `GpuContext` 单线程假设的并发边界未定义；
- 这些项在 P6/M6 前保持“未确认”，不影响当前的接口编译。
