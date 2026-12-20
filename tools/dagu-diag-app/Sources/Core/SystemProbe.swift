// DaguDiag v3 — pure system fallback probe (used when dagu-diagd is unreachable).
//
// CPU per-core load: Mach host_processor_info(PROCESSOR_CPU_LOAD_INFO), delta since the last call.
// Memory: host_statistics64(HOST_VM_INFO64). Thermal: ProcessInfo.thermalState.
// Battery: iOS UIDevice only (macOS leaves it nil; hardware values then come from dagu-diagd/mock).

import Foundation
import Darwin

#if os(iOS)
import UIKit
#endif

public final class SystemProbe {
    public struct Snapshot: Equatable {
        public var cpuLoads: [Double] = []
        public var memoryUsedBytes: UInt64 = 0
        public var memoryTotalBytes: UInt64 = 0
        public var thermalState: String = "—"
        public var batteryPercent: Int?
        public var batteryState: String?

        public var coreCount: Int { cpuLoads.count }

        public init(cpuLoads: [Double] = [], memoryUsedBytes: UInt64 = 0,
                    memoryTotalBytes: UInt64 = 0, thermalState: String = "—",
                    batteryPercent: Int? = nil, batteryState: String? = nil) {
            self.cpuLoads = cpuLoads
            self.memoryUsedBytes = memoryUsedBytes
            self.memoryTotalBytes = memoryTotalBytes
            self.thermalState = thermalState
            self.batteryPercent = batteryPercent
            self.batteryState = batteryState
        }
    }

    private var previous: [(total: UInt64, busy: UInt64)] = []

    public init() {}

    public func sample() -> Snapshot {
        var snapshot = Snapshot()
        snapshot.cpuLoads = readCPULoads()
        let memory = readMemory()
        snapshot.memoryUsedBytes = memory.used
        snapshot.memoryTotalBytes = memory.total
        snapshot.thermalState = thermalText(ProcessInfo.processInfo.thermalState)
        #if os(iOS)
        let battery = readBattery()
        snapshot.batteryPercent = battery.percent
        snapshot.batteryState = battery.state
        #endif
        return snapshot
    }

    // MARK: CPU

    private func readCPULoads() -> [Double] {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let result = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                         &cpuCount, &info, &infoCount)
        guard result == KERN_SUCCESS, let info = info else { return [] }
        defer {
            let size = vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)), size)
        }
        let count = Int(cpuCount)
        let states = Int(CPU_STATE_MAX)
        let user = Int(CPU_STATE_USER)
        let system = Int(CPU_STATE_SYSTEM)
        let idle = Int(CPU_STATE_IDLE)
        let nice = Int(CPU_STATE_NICE)
        var loads: [Double] = []
        var next: [(total: UInt64, busy: UInt64)] = []
        for core in 0..<count {
            let base = core * states
            let u = UInt64(info[base + user])
            let s = UInt64(info[base + system])
            let i = UInt64(info[base + idle])
            let n = UInt64(info[base + nice])
            let busy = u + s + n
            let total = busy + i
            var load = 0.0
            if core < previous.count {
                let prevTotal = previous[core].total
                let prevBusy = previous[core].busy
                let deltaTotal = total >= prevTotal ? total - prevTotal : 0
                let deltaBusy = busy >= prevBusy ? busy - prevBusy : 0
                if deltaTotal > 0 {
                    load = Double(deltaBusy) / Double(deltaTotal) * 100
                } else {
                    load = total > 0 ? Double(busy) / Double(total) * 100 : 0
                }
            } else {
                load = total > 0 ? Double(busy) / Double(total) * 100 : 0
            }
            loads.append(min(100, max(0, load)))
            next.append((total, busy))
        }
        previous = next
        return loads
    }

    // MARK: Memory

    private func readMemory() -> (used: UInt64, total: UInt64) {
        let total = ProcessInfo.processInfo.physicalMemory
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride
            / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, total) }
        let pageSize = UInt64(vm_kernel_page_size)
        let usedPages = UInt64(stats.active_count) + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)
        let used = min(total, usedPages * pageSize)
        return (used, total)
    }

    // MARK: Thermal / battery text

    private func thermalText(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "正常"
        case .fair: return "偏热"
        case .serious: return "过热"
        case .critical: return "临界"
        @unknown default: return "未知"
        }
    }

    #if os(iOS)
    private func readBattery() -> (percent: Int?, state: String?) {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let level = device.batteryLevel
        let percent = level >= 0 ? Int((level * 100).rounded()) : nil
        let state: String
        switch device.batteryState {
        case .charging: state = "充电中"
        case .full: state = "已充满"
        case .unplugged: state = "放电中"
        case .unknown: state = "未知"
        @unknown default: state = "未知"
        }
        return (percent, state)
    }
    #endif
}
