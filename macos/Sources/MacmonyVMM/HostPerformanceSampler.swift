import Darwin
import Foundation

/// Point-in-time host process & VM resource utilization snapshot.
public struct VMPerformanceSnapshot: Equatable, Sendable {
    /// Normalized CPU utilization in `[0.0, 100.0]`, scaled against configured `vcpuCount`.
    public let cpuUsagePercent: Double
    /// Physical memory footprint (`task_vm_info.phys_footprint`, plus accessible Virtualization helper footprint).
    public let memoryFootprintBytes: UInt64
    /// Configured VM memory ceiling in bytes.
    public let allocatedMemoryBytes: UInt64

    /// Ratio of `memoryFootprintBytes` to `allocatedMemoryBytes`, clamped to `[0.0, 1.0]`.
    public var memoryFraction: Double {
        let ceiling = Double(max(UInt64(1), allocatedMemoryBytes))
        let ratio = Double(memoryFootprintBytes) / ceiling
        guard ratio.isFinite else { return 0.0 }
        return min(1.0, max(0.0, ratio))
    }

    public init(
        cpuUsagePercent: Double,
        memoryFootprintBytes: UInt64,
        allocatedMemoryBytes: UInt64
    ) {
        if cpuUsagePercent.isFinite {
            self.cpuUsagePercent = min(100.0, max(0.0, cpuUsagePercent))
        } else {
            self.cpuUsagePercent = 0.0
        }
        self.memoryFootprintBytes = memoryFootprintBytes
        self.allocatedMemoryBytes = allocatedMemoryBytes
    }
}

/// Thread-safe sampler reporting real macOS host process + accessible Virtualization helper
/// CPU utilization and physical memory footprint via Mach `task_info` and `libproc`.
public final class HostPerformanceSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var lastSampleUptimeNanos: UInt64?
    private var lastCPUNanosByPID: [pid_t: UInt64] = [:]

    private static let machTimebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t(numer: 1, denom: 1)
        if mach_timebase_info(&info) != KERN_SUCCESS || info.denom == 0 {
            return mach_timebase_info_data_t(numer: 1, denom: 1)
        }
        return info
    }()

    public init() {}

    /// Clears stored previous CPU deltas so the next `sample(...)` establishes a fresh baseline.
    public func reset() {
        lock.lock()
        lastSampleUptimeNanos = nil
        lastCPUNanosByPID.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    /// Captures a live `VMPerformanceSnapshot` for the current process and any readable direct
    /// Virtualization child processes.
    ///
    /// Returns `cpuUsagePercent == 0.0` on the initial baseline call; subsequent calls compute
    /// wall-clock CPU delta normalized by `max(1, vcpuCount)` and clamped to `[0.0, 100.0]`.
    public func sample(allocatedMemoryBytes: UInt64, vcpuCount: Int) -> VMPerformanceSnapshot {
        lock.lock()
        defer { lock.unlock() }

        let nowNanos = Self.currentMonotonicUptimeNanos()
        let selfPID = Darwin.getpid()

        var totalMemoryBytes = Self.readSelfMemoryFootprintBytes()
        var currentCPUNanosByPID: [pid_t: UInt64] = [
            selfPID: Self.readSelfCumulativeCPUNanos()
        ]

        for childPID in Self.discoverVirtualizationChildPIDs(parentPID: selfPID) {
            if let childStats = Self.readProcessStats(pid: childPID) {
                let (sum, overflow) = totalMemoryBytes.addingReportingOverflow(childStats.memoryBytes)
                totalMemoryBytes = overflow ? UInt64.max : sum
                currentCPUNanosByPID[childPID] = childStats.cpuNanos
            }
        }

        guard let previousNanos = lastSampleUptimeNanos else {
            lastSampleUptimeNanos = nowNanos
            lastCPUNanosByPID = currentCPUNanosByPID
            return VMPerformanceSnapshot(
                cpuUsagePercent: 0.0,
                memoryFootprintBytes: totalMemoryBytes,
                allocatedMemoryBytes: allocatedMemoryBytes
            )
        }

        let wallDeltaNanos = nowNanos > previousNanos ? (nowNanos - previousNanos) : 0
        var totalCPUDeltaNanos: UInt64 = 0
        var nextCPUNanosByPID: [pid_t: UInt64] = Dictionary(minimumCapacity: currentCPUNanosByPID.count)

        for (pid, currentCPU) in currentCPUNanosByPID {
            if let previousCPU = lastCPUNanosByPID[pid] {
                if currentCPU > previousCPU {
                    let delta = currentCPU - previousCPU
                    let (sum, overflow) = totalCPUDeltaNanos.addingReportingOverflow(delta)
                    totalCPUDeltaNanos = overflow ? UInt64.max : sum
                }
                // Preserve monotonic watermark per PID against transient thread-exit races.
                nextCPUNanosByPID[pid] = max(previousCPU, currentCPU)
            } else {
                // Brand-new child PID: record baseline without spiking CPU% with prior lifetime ticks.
                nextCPUNanosByPID[pid] = currentCPU
            }
        }

        lastSampleUptimeNanos = nowNanos
        lastCPUNanosByPID = nextCPUNanosByPID

        let cpuPercent = Self.computeCPUUsagePercent(
            cpuDeltaNanos: totalCPUDeltaNanos,
            wallDeltaNanos: wallDeltaNanos,
            vcpuCount: vcpuCount
        )

        return VMPerformanceSnapshot(
            cpuUsagePercent: cpuPercent,
            memoryFootprintBytes: totalMemoryBytes,
            allocatedMemoryBytes: allocatedMemoryBytes
        )
    }

    // MARK: - Calculations (Internal for Deterministic Unit Testing)

    internal static func computeCPUUsagePercent(
        cpuDeltaNanos: UInt64,
        wallDeltaNanos: UInt64,
        vcpuCount: Int
    ) -> Double {
        guard wallDeltaNanos > 0, cpuDeltaNanos > 0 else {
            return 0.0
        }
        let cores = Double(max(1, vcpuCount))
        let rawPercent = (Double(cpuDeltaNanos) / Double(wallDeltaNanos)) * 100.0 / cores
        guard rawPercent.isFinite else {
            return 0.0
        }
        return min(100.0, max(0.0, rawPercent))
    }

    internal static func machTicksToNanoseconds(_ ticks: UInt64, numer: UInt32, denom: UInt32) -> UInt64 {
        guard denom > 0, numer > 0 else { return ticks }
        let n = UInt64(numer)
        let d = UInt64(denom)
        let quotient = ticks / d
        let remainder = ticks % d
        let (hi, overflow1) = quotient.multipliedReportingOverflow(by: n)
        if overflow1 { return UInt64.max }
        let (remScaled, overflow2) = remainder.multipliedReportingOverflow(by: n)
        let lo = overflow2 ? (UInt64.max / d) : (remScaled / d)
        let (sum, overflow3) = hi.addingReportingOverflow(lo)
        return overflow3 ? UInt64.max : sum
    }

    // MARK: - Mach & libproc Introspection

    private static func currentMonotonicUptimeNanos() -> UInt64 {
        let raw = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if raw > 0 {
            return raw
        }
        return DispatchTime.now().uptimeNanoseconds
    }

    private static func readSelfMemoryFootprintBytes() -> UInt64 {
        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride
        )
        let vmKR = withUnsafeMutablePointer(to: &vmInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &vmCount)
            }
        }
        if vmKR == KERN_SUCCESS && vmInfo.phys_footprint > 0 {
            return vmInfo.phys_footprint
        }

        var basicInfo = mach_task_basic_info_data_t()
        var basicCount = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info_data_t>.stride / MemoryLayout<natural_t>.stride
        )
        let basicKR = withUnsafeMutablePointer(to: &basicInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &basicCount)
            }
        }
        if basicKR == KERN_SUCCESS {
            return basicInfo.resident_size
        }
        return 0
    }

    private static func readSelfCumulativeCPUNanos() -> UInt64 {
        var totalNanos: UInt64 = 0

        // Terminated threads user + system CPU time.
        var basicInfo = mach_task_basic_info_data_t()
        var basicCount = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info_data_t>.stride / MemoryLayout<natural_t>.stride
        )
        let basicKR = withUnsafeMutablePointer(to: &basicInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &basicCount)
            }
        }
        if basicKR == KERN_SUCCESS {
            totalNanos = totalNanos &+ timeValueToNanoseconds(basicInfo.user_time)
            totalNanos = totalNanos &+ timeValueToNanoseconds(basicInfo.system_time)
        }

        // Currently live threads user + system CPU time.
        var threadTimes = task_thread_times_info_data_t()
        var threadCount = mach_msg_type_number_t(
            MemoryLayout<task_thread_times_info_data_t>.stride / MemoryLayout<natural_t>.stride
        )
        let threadKR = withUnsafeMutablePointer(to: &threadTimes) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(threadCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_THREAD_TIMES_INFO), intPtr, &threadCount)
            }
        }
        if threadKR == KERN_SUCCESS {
            totalNanos = totalNanos &+ timeValueToNanoseconds(threadTimes.user_time)
            totalNanos = totalNanos &+ timeValueToNanoseconds(threadTimes.system_time)
        }

        return totalNanos
    }

    private static func timeValueToNanoseconds(_ tv: time_value_t) -> UInt64 {
        let secs = UInt64(max(0, tv.seconds))
        let usecs = UInt64(max(0, tv.microseconds))
        let (secNanos, overflow1) = secs.multipliedReportingOverflow(by: 1_000_000_000)
        if overflow1 { return UInt64.max }
        let usecNanos = usecs &* 1_000
        let (sum, overflow2) = secNanos.addingReportingOverflow(usecNanos)
        return overflow2 ? UInt64.max : sum
    }

    private static func discoverVirtualizationChildPIDs(parentPID: pid_t) -> [pid_t] {
        let estimated = proc_listchildpids(parentPID, nil, 0)
        guard estimated > 0 else { return [] }

        let capacity = min(max(Int(estimated) + 8, 16), 4096)
        var pids = [pid_t](repeating: 0, count: capacity)
        let actualCount = pids.withUnsafeMutableBytes { rawBuf in
            proc_listchildpids(parentPID, rawBuf.baseAddress, Int32(rawBuf.count))
        }
        guard actualCount > 0 else { return [] }

        let validCount = min(Int(actualCount), pids.count)
        var matched: [pid_t] = []
        for idx in 0..<validCount {
            let childPID = pids[idx]
            guard childPID > 0 && childPID != parentPID else { continue }
            if isVirtualizationProcess(pid: childPID) {
                matched.append(childPID)
            }
        }
        return matched
    }

    private static func isVirtualizationProcess(pid: pid_t) -> Bool {
        var nameBuf = [CChar](repeating: 0, count: 256)
        let nameLen = proc_name(pid, &nameBuf, UInt32(nameBuf.count))
        if nameLen > 0 {
            let name = nameBuf.withUnsafeBufferPointer { buf -> String in
                let raw = UnsafeRawBufferPointer(buf)
                let end = raw.firstIndex(of: 0) ?? Int(min(Int(nameLen), buf.count))
                return String(decoding: raw[0..<end], as: UTF8.self).lowercased()
            }
            if name.contains("virtualization") || name.contains("virtualmachine") {
                return true
            }
        }

        // `PROC_PIDPATHINFO_MAXSIZE` is `4 * MAXPATHLEN` (4096).
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        if pathLen > 0 {
            let path = pathBuf.withUnsafeBufferPointer { buf -> String in
                let raw = UnsafeRawBufferPointer(buf)
                let end = raw.firstIndex(of: 0) ?? Int(min(Int(pathLen), buf.count))
                return String(decoding: raw[0..<end], as: UTF8.self).lowercased()
            }
            if path.contains("virtualization") || path.contains("virtualmachine") {
                return true
            }
        }
        return false
    }

    private static func readProcessStats(pid: pid_t) -> (memoryBytes: UInt64, cpuNanos: UInt64)? {
        let tb = machTimebase

        var rusage = rusage_info_v4()
        let rusageRC = withUnsafeMutablePointer(to: &rusage) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rebound)
            }
        }
        if rusageRC == 0 {
            let mem = rusage.ri_phys_footprint > 0 ? rusage.ri_phys_footprint : rusage.ri_resident_size
            let ticks = rusage.ri_user_time &+ rusage.ri_system_time
            let cpuNanos = machTicksToNanoseconds(ticks, numer: tb.numer, denom: tb.denom)
            return (mem, cpuNanos)
        }

        var taskInfo = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        let infoRC = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, size)
        if infoRC >= size {
            let ticks = taskInfo.pti_total_user &+ taskInfo.pti_total_system
            let cpuNanos = machTicksToNanoseconds(ticks, numer: tb.numer, denom: tb.denom)
            return (taskInfo.pti_resident_size, cpuNanos)
        }

        // Sandbox/EPERM or exited process — degrade gracefully without error.
        return nil
    }
}
