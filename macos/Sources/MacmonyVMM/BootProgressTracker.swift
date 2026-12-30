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
}
