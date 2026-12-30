import Foundation

/// Lightweight host-side frame-interval and stage-latency profiler.
///
/// Designed for near-zero overhead: when `isEnabled == false`, all recording methods return
/// immediately without locking or allocating.
public struct FrameProfileSummary: Sendable, Equatable {
    public let sampleCount: Int
    public let intervalCount: Int
    public let p50IntervalMs: Double
    public let p95IntervalMs: Double
    public let p99IntervalMs: Double
    public let meanIntervalMs: Double
    public let maxIntervalMs: Double
    public let dropGt20MsCount: Int
    public let dropGt20MsPct: Double
    public let dropGt33MsCount: Int
    public let dropGt33MsPct: Double
    public let presentDelaySampleCount: Int
    public let p50PresentDelayMs: Double
    public let p95PresentDelayMs: Double
    public let p99PresentDelayMs: Double
    public let stageLatenciesMs: [String: [String: Double]]

    public init(
        sampleCount: Int = 0,
        intervalCount: Int = 0,
        p50IntervalMs: Double = 0,
        p95IntervalMs: Double = 0,
        p99IntervalMs: Double = 0,
        meanIntervalMs: Double = 0,
        maxIntervalMs: Double = 0,
        dropGt20MsCount: Int = 0,
        dropGt20MsPct: Double = 0,
        dropGt33MsCount: Int = 0,
        dropGt33MsPct: Double = 0,
        presentDelaySampleCount: Int = 0,
        p50PresentDelayMs: Double = 0,
        p95PresentDelayMs: Double = 0,
        p99PresentDelayMs: Double = 0,
        stageLatenciesMs: [String: [String: Double]] = [:]
    ) {
        self.sampleCount = sampleCount
        self.intervalCount = intervalCount
        self.p50IntervalMs = p50IntervalMs
        self.p95IntervalMs = p95IntervalMs
        self.p99IntervalMs = p99IntervalMs
        self.meanIntervalMs = meanIntervalMs
        self.maxIntervalMs = maxIntervalMs
        self.dropGt20MsCount = dropGt20MsCount
        self.dropGt20MsPct = dropGt20MsPct
        self.dropGt33MsCount = dropGt33MsCount
        self.dropGt33MsPct = dropGt33MsPct
        self.presentDelaySampleCount = presentDelaySampleCount
        self.p50PresentDelayMs = p50PresentDelayMs
        self.p95PresentDelayMs = p95PresentDelayMs
        self.p99PresentDelayMs = p99PresentDelayMs
        self.stageLatenciesMs = stageLatenciesMs
    }

    /// Exports a JSON-serializable dictionary for `macmony-cli` summary output.
    public func toDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "sampleCount": sampleCount,
            "intervalCount": intervalCount,
            "p50IntervalMs": p50IntervalMs,
            "p95IntervalMs": p95IntervalMs,
            "p99IntervalMs": p99IntervalMs,
            "meanIntervalMs": meanIntervalMs,
            "maxIntervalMs": maxIntervalMs,
            "dropGt20MsCount": dropGt20MsCount,
            "dropGt20MsPct": dropGt20MsPct,
            "dropGt33MsCount": dropGt33MsCount,
            "dropGt33MsPct": dropGt33MsPct,
            "presentDelaySampleCount": presentDelaySampleCount,
            "p50PresentDelayMs": p50PresentDelayMs,
            "p95PresentDelayMs": p95PresentDelayMs,
            "p99PresentDelayMs": p99PresentDelayMs,
        ]
        if !stageLatenciesMs.isEmpty {
            dict["stages"] = stageLatenciesMs
        }
        return dict
    }
}

/// Thread-safe monotonic frame-time sampler producing P50/P95/P99 latency and frame-drop statistics.
public final class FrameProfiler: @unchecked Sendable {
    public let isEnabled: Bool
    private let maxSamples: Int
    private let lock = NSLock()
    private var lastFrameNs: UInt64 = 0
    private var frameCount: Int = 0
    private var intervalsMs: [Double] = []
    private var presentDelaysMs: [Double] = []
    private var stageSamplesMs: [String: [Double]] = [:]

    public init(enabled: Bool, maxSamples: Int = 20_000) {
        self.isEnabled = enabled
        self.maxSamples = max(64, maxSamples)
        if enabled {
            intervalsMs.reserveCapacity(min(2048, self.maxSamples))
            presentDelaysMs.reserveCapacity(min(2048, self.maxSamples))
        }
    }

    /// Current monotonic uptime timestamp in nanoseconds (`CLOCK_UPTIME_RAW`).
    public static func nowNs() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    /// Records a frame presentation timestamp (defaults to `FrameProfiler.nowNs()`).
    public func recordFrame(atNs timestampNs: UInt64 = FrameProfiler.nowNs()) {
        guard isEnabled else { return }
        lock.lock()
        defer { lock.unlock() }
        frameCount += 1
        if lastFrameNs != 0 && timestampNs >= lastFrameNs {
            let dtMs = Double(timestampNs - lastFrameNs) / 1_000_000.0
            if intervalsMs.count < maxSamples {
                intervalsMs.append(dtMs)
            }
        }
        lastFrameNs = timestampNs
    }

    /// Records enqueue-to-present delay in milliseconds (e.g. host dispatch queue -> Metal draw).
    public func recordPresentDelay(ms: Double) {
        guard isEnabled, ms >= 0 else { return }
        lock.lock()
        if presentDelaysMs.count < maxSamples {
            presentDelaysMs.append(ms)
        }
        lock.unlock()
    }

    /// Records a named pipeline stage latency in milliseconds (zero cost when `isEnabled == false`).
    public func recordStage(_ name: String, ms: Double) {
        guard isEnabled, ms >= 0, ms.isFinite else { return }
        lock.lock()
        var arr = stageSamplesMs[name] ?? []
        if arr.count < maxSamples {
            arr.append(ms)
            stageSamplesMs[name] = arr
        }
        lock.unlock()
    }

    /// Resets collected intervals (for example, right after boot completes so steady-state metrics
    /// exclude cold-boot startup gaps).
    public func reset() {
        guard isEnabled else { return }
        lock.lock()
        lastFrameNs = 0
        frameCount = 0
        intervalsMs.removeAll(keepingCapacity: true)
        presentDelaysMs.removeAll(keepingCapacity: true)
        stageSamplesMs.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    /// Computes exact P50/P95/P99 latency percentiles and frame-drop percentages.
    public func snapshot() -> FrameProfileSummary {
        lock.lock()
        let count = frameCount
        let intervals = intervalsMs
        let delays = presentDelaysMs
        let stages = stageSamplesMs
        lock.unlock()

        return Self.summarize(
            sampleCount: count,
            intervalsMs: intervals,
            presentDelaysMs: delays,
            stageSamplesMs: stages
        )
    }

    /// Pure deterministic summary computation (suitable for unit testing).
    public static func summarize(
        sampleCount: Int,
        intervalsMs: [Double],
        presentDelaysMs: [Double] = [],
        stageSamplesMs: [String: [Double]] = [:]
    ) -> FrameProfileSummary {
        let sortedIntervals = intervalsMs.sorted()
        let intervalCount = sortedIntervals.count
        let p50 = round2(percentile(sortedIntervals, p: 0.50))
        let p95 = round2(percentile(sortedIntervals, p: 0.95))
        let p99 = round2(percentile(sortedIntervals, p: 0.99))
        let mean = intervalCount > 0
            ? round2(sortedIntervals.reduce(0.0, +) / Double(intervalCount))
            : 0.0
        let maxVal = round2(sortedIntervals.last ?? 0.0)

        let drop20 = sortedIntervals.filter { $0 > 20.0 }.count
        let drop33 = sortedIntervals.filter { $0 > 33.333 }.count
        let drop20Pct = intervalCount > 0 ? round2((Double(drop20) / Double(intervalCount)) * 100.0) : 0.0
        let drop33Pct = intervalCount > 0 ? round2((Double(drop33) / Double(intervalCount)) * 100.0) : 0.0

        let sortedDelays = presentDelaysMs.sorted()
        let p50Delay = round2(percentile(sortedDelays, p: 0.50))
        let p95Delay = round2(percentile(sortedDelays, p: 0.95))
        let p99Delay = round2(percentile(sortedDelays, p: 0.99))

        var stageSummary: [String: [String: Double]] = [:]
        for (name, samples) in stageSamplesMs where !samples.isEmpty {
            let s = samples.sorted()
            let meanStage = s.reduce(0.0, +) / Double(s.count)
            stageSummary[name] = [
                "count": Double(s.count),
                "p50Ms": round3(percentile(s, p: 0.50)),
                "p95Ms": round3(percentile(s, p: 0.95)),
                "p99Ms": round3(percentile(s, p: 0.99)),
                "meanMs": round3(meanStage),
                "maxMs": round3(s.last ?? 0.0),
            ]
        }

        return FrameProfileSummary(
            sampleCount: sampleCount,
            intervalCount: intervalCount,
            p50IntervalMs: p50,
            p95IntervalMs: p95,
            p99IntervalMs: p99,
            meanIntervalMs: mean,
            maxIntervalMs: maxVal,
            dropGt20MsCount: drop20,
            dropGt20MsPct: drop20Pct,
            dropGt33MsCount: drop33,
            dropGt33MsPct: drop33Pct,
            presentDelaySampleCount: sortedDelays.count,
            p50PresentDelayMs: p50Delay,
            p95PresentDelayMs: p95Delay,
            p99PresentDelayMs: p99Delay,
            stageLatenciesMs: stageSummary
        )
    }

    private static func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0.0 }
        let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[idx]
    }

    private static func round2(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }

    private static func round3(_ value: Double) -> Double {
        (value * 1000.0).rounded() / 1000.0
    }
}
