import Foundation

/// Ordered, strictly monotonic boot progress phases for a running `MacmonyVirtualMachine`.
public enum VMBootPhase: Int, CaseIterable, Equatable, Sendable, Comparable {
    case startingVM = 0
    case bootingKernel
    case mountingRootfs
    case startingRuntime
    case startingHarmonyOS
    case startingDisplay
    case waitingFirstFrame
    case ready

    public static func < (lhs: VMBootPhase, rhs: VMBootPhase) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Weighted base progress fraction for each boot phase, reserving the upper half of the bar
    /// for HarmonyOS desktop initialization and first-frame composition.
    public var progressFraction: Double {
        switch self {
        case .startingVM:
            return 0.04
        case .bootingKernel:
            return 0.10
        case .mountingRootfs:
            return 0.16
        case .startingRuntime:
            return 0.22
        case .startingHarmonyOS:
            return 0.30
        case .startingDisplay:
            return 0.42
        case .waitingFirstFrame:
            return 0.52
        case .ready:
            return 1.0
        }
    }

    /// Computes a realistic, monotonically paced boot progress fraction in `[0.04, 1.0]`.
    ///
    /// - Returns `1.0` only once `hasReceivedFirstFrame` is `true`.
    /// - Caps `.ready` without a rendered frame at `0.94`.
    /// - Smoothly eases `.startingHarmonyOS`, `.startingDisplay`, and `.waitingFirstFrame`
    ///   asymptotically from their phase base fraction toward `0.94` over `secondsInWaitingPhase`
    ///   with a shared time constant (`tau = 7.0s`), guaranteeing strict forward progress across
    ///   phase transitions without jumping prematurely or stalling during HarmonyOS bringup.
    public static func pacedBootProgress(
        phase: VMBootPhase,
        secondsInWaitingPhase: TimeInterval,
        hasReceivedFirstFrame: Bool
    ) -> Double {
        if hasReceivedFirstFrame {
            return 1.0
        }

        let ceiling = 0.94
        if phase == .ready {
            return ceiling
        }

        let base = phase.progressFraction
        switch phase {
        case .startingHarmonyOS, .startingDisplay, .waitingFirstFrame:
            let elapsed = secondsInWaitingPhase.isNaN ? 0.0 : max(0.0, secondsInWaitingPhase)
            let eased = base + (ceiling - base) * (1.0 - Foundation.exp(-elapsed / 7.0))
            guard eased.isFinite else {
                return ceiling
            }
            return min(ceiling, max(base, eased))
        case .startingVM, .bootingKernel, .mountingRootfs, .startingRuntime, .ready:
            return base
        }
    }
}

/// Thread-safe, strictly monotonic tracker translating guest serial boot markers and display
/// transport milestones into `VMBootPhase` transitions.
public final class BootProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var _currentPhase: VMBootPhase
    private var _onPhaseChanged: (@Sendable (VMBootPhase) -> Void)?

    public init(
        initialPhase: VMBootPhase = .startingVM,
        onPhaseChanged: (@Sendable (VMBootPhase) -> Void)? = nil
    ) {
        self._currentPhase = initialPhase
        self._onPhaseChanged = onPhaseChanged
    }

    public var currentPhase: VMBootPhase {
        lock.lock(); defer { lock.unlock() }
        return _currentPhase
    }

    public var onPhaseChanged: (@Sendable (VMBootPhase) -> Void)? {
        get {
            lock.lock(); defer { lock.unlock() }
            return _onPhaseChanged
        }
        set {
            lock.lock()
            _onPhaseChanged = newValue
            lock.unlock()
        }
    }

    /// Maps a single guest serial output line to the highest matching `VMBootPhase`, if any.
    public static func phase(forSerialLine line: String) -> VMBootPhase? {
        if line.contains("MACMONY_BOOT_COMPLETED") {
            return .ready
        }
        if line.contains("MACMONY_COMPOSER_HOST_ALIVE") || line.contains("MACMONY_RENDER_SERVICE_ALIVE") {
            return .startingDisplay
        }
        if line.contains("MACMONY_OHOS_INIT_START") {
            return .startingHarmonyOS
        }
        if line.contains("MACMONY_MSH_DAEMON_START") || line.contains("MACMONY_MSH_DAEMON_READY") {
            return .startingRuntime
        }
        if line.contains("MACMONY_ROOT_MOUNTED") {
            return .mountingRootfs
        }
        if line.contains("MACMONY_INIT_START") {
            return .bootingKernel
        }
        return nil
    }

    /// Parses a single serial line and advances the tracker monotonically if it reaches a later phase.
    /// Returns the new phase when a transition occurred, otherwise `nil`.
    @discardableResult
    public func processLine(_ line: String) -> VMBootPhase? {
        guard let matched = Self.phase(forSerialLine: line) else {
            return nil
        }
        return advance(to: matched) ? matched : nil
    }

    /// Advances the boot phase strictly monotonically. Returns `true` if the phase increased.
    @discardableResult
    public func advance(to phase: VMBootPhase) -> Bool {
        lock.lock()
        guard phase > _currentPhase else {
            lock.unlock()
            return false
        }
        _currentPhase = phase
        let callback = _onPhaseChanged
        lock.unlock()
        callback?(phase)
        return true
    }

    /// Resets the tracker back to an initial phase (for tests or reuse across VM restarts).
    public func reset(to phase: VMBootPhase = .startingVM) {
        lock.lock()
        _currentPhase = phase
        lock.unlock()
    }

    /// Convenience forwarding to `VMBootPhase.pacedBootProgress(phase:secondsInWaitingPhase:hasReceivedFirstFrame:)`.
    public static func pacedBootProgress(
        phase: VMBootPhase,
        secondsInWaitingPhase: TimeInterval,
        hasReceivedFirstFrame: Bool
    ) -> Double {
        VMBootPhase.pacedBootProgress(
            phase: phase,
            secondsInWaitingPhase: secondsInWaitingPhase,
            hasReceivedFirstFrame: hasReceivedFirstFrame
        )
    }
}
