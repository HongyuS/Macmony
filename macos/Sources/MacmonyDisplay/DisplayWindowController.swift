import AppKit
import CoreGraphics
import Metal
import QuartzCore

public extension DisplayCapabilities {
    /// Captures live physical screen geometry, ProMotion refresh rate, P3 gamut support,
    /// and live Apple Silicon XDR/EDR luminance headroom from `screen` (defaulting to `NSScreen.main`).
    @MainActor
    static func capture(
        from screen: NSScreen? = NSScreen.main,
        enableEDR: Bool = true,
        overrideHeadroom: Float? = nil
    ) -> DisplayCapabilities {
        guard let screen = screen ?? NSScreen.main ?? NSScreen.screens.first else {
            let effHeadroom: Float = enableEDR ? max(1.0, overrideHeadroom ?? 1.0) : 1.0
            let edrSupported = effHeadroom > 1.01
            var flags: UInt32 = flagP3Supported
            if edrSupported { flags |= flagEDRSupported }
            if enableEDR && edrSupported { flags |= flagEDREnabled }
            let sdrNits: Float = 203.0
            let peakNits = edrSupported && enableEDR ? min(1600.0, sdrNits * effHeadroom) : sdrNits
            return DisplayCapabilities(
                flags: flags,
                maxRefreshHz: 60,
                physicalWidthMM: 344,
                physicalHeightMM: 215,
                currentEDRHeadroom: enableEDR ? effHeadroom : 1.0,
                potentialEDRHeadroom: edrSupported ? max(effHeadroom, 1.0) : 1.0,
                referenceEDRHeadroom: 0.0,
                sdrWhiteNits: sdrNits,
                peakLuminanceNits: peakNits,
                maxAverageNits: min(peakNits, 1000.0),
                minLuminanceNits: edrSupported ? 0.001 : 0.05,
                backingScale: 2.0
            )
        }

        let dispID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        let physSize = dispID != 0 ? CGDisplayScreenSize(dispID) : CGSize(width: 344, height: 215)
        let physW = UInt32(max(1.0, physSize.width.rounded()))
        let physH = UInt32(max(1.0, physSize.height.rounded()))
        let isBuiltin = dispID != 0 && (CGDisplayIsBuiltin(dispID) != 0)
        let maxHz = UInt32(max(60, screen.maximumFramesPerSecond))
        let scale = Float(max(1.0, screen.backingScaleFactor))
        let supportsP3 = screen.canRepresent(.p3)

        let rawCurrent = max(1.0, Float(screen.maximumExtendedDynamicRangeColorComponentValue))
        let rawPotential = max(rawCurrent, Float(screen.maximumPotentialExtendedDynamicRangeColorComponentValue))
        let rawReference = max(0.0, Float(screen.maximumReferenceExtendedDynamicRangeColorComponentValue))
        let effectivePotential = max(rawPotential, overrideHeadroom ?? 1.0)
        let edrSupported = (effectivePotential > 1.01)
        let edrActive = enableEDR && edrSupported
        let isReference = rawReference > 1.0

        var flags: UInt32 = 0
        if edrActive { flags |= flagEDREnabled }
        if supportsP3 { flags |= flagP3Supported }
        if edrSupported { flags |= flagEDRSupported }
        if isReference { flags |= flagReferenceMode }
        if isBuiltin { flags |= flagBuiltin }

        let currentHeadroom: Float
        let sdrNits: Float
        let peakNits: Float
        let maxAvgNits: Float
        let minNits: Float

        if !edrActive {
            currentHeadroom = 1.0
            sdrNits = 203.0
            peakNits = 203.0
            maxAvgNits = 203.0
            minNits = 0.05
        } else {
            currentHeadroom = min(16.0, max(1.0, overrideHeadroom ?? rawCurrent))
            if effectivePotential >= 8.0 {
                // Apple XDR / Mini-LED / Tandem OLED class (1600 nits peak, 1000 nits sustained)
                if isReference && rawReference > 1.0 {
                    sdrNits = min(max(1600.0 / rawReference, 80.0), 500.0)
                } else {
                    sdrNits = min(max(1600.0 / max(currentHeadroom, 2.667), 100.0), 600.0)
                }
                peakNits = min(1600.0, max(sdrNits, sdrNits * currentHeadroom))
                maxAvgNits = min(peakNits, 1000.0)
                minNits = 0.001
            } else {
                // Standard HDR monitor class (400-1000 nits)
                sdrNits = 203.0
                peakNits = min(1000.0, max(sdrNits, sdrNits * currentHeadroom))
                maxAvgNits = min(peakNits, 600.0)
                minNits = 0.02
            }
        }

        return DisplayCapabilities(
            flags: flags,
            maxRefreshHz: maxHz,
            physicalWidthMM: physW,
            physicalHeightMM: physH,
            currentEDRHeadroom: currentHeadroom,
            potentialEDRHeadroom: min(16.0, effectivePotential),
            referenceEDRHeadroom: rawReference,
            sdrWhiteNits: sdrNits,
            peakLuminanceNits: peakNits,
            maxAverageNits: maxAvgNits,
            minLuminanceNits: minNits,
            backingScale: scale
        )
    }
}

/// Separates indirect Mac trackpad multi-touch scrolling (handled natively by HarmonyOS
/// `libinput` on `MINPUT_DEV_TOUCHPAD`) from discrete mouse scroll wheels (forwarded to
/// `MINPUT_DEV_MOUSE`), eliminating AppKit momentum leakage and mid-scroll freezes.
public struct TrackpadScrollFilter: Sendable {
    public private(set) var activeTouchCount: Int = 0
    public private(set) var touchpadGestureActive: Bool = false
    public private(set) var suppressMomentumForCurrentGesture: Bool = false
    public private(set) var hasSeenIndirectTrackpad: Bool = false

    public init() {}

    public mutating func noteIndirectTouches(activeCount: Int, gestureActive: Bool) {
        if activeCount > 0 {
            hasSeenIndirectTrackpad = true
        }
        activeTouchCount = activeCount
        touchpadGestureActive = gestureActive
        if gestureActive || activeCount >= 2 {
            suppressMomentumForCurrentGesture = true
        }
    }

    public mutating func cancelGesture() {
        activeTouchCount = 0
        touchpadGestureActive = false
        // Keep suppressMomentumForCurrentGesture intact so trailing AppKit momentumPhase
        // events from the just-ended trackpad flick are suppressed until .ended/.cancelled.
    }

    /// Returns `true` when `scrollWheel` should forward `REL_WHEEL` / `REL_WHEEL_HI_RES` onto
    /// `MINPUT_DEV_MOUSE (3)`, and `false` only for genuine indirect Mac trackpad touch/momentum
    /// scroll events already driven natively via `MINPUT_DEV_TOUCHPAD (event4)`.
    ///
    /// Supports both discrete notched wheel mice (`hasPreciseDeltas == false`) AND smooth/hi-res
    /// physical mice (e.g. Logitech MX / Logi Options+, MOS, Bluetooth hi-res wheels, Apple Magic
    /// Mouse) even on a MacBook after the built-in trackpad has been used.
    public mutating func shouldForwardScrollWheelToMouse(
        hasPreciseDeltas: Bool,
        phaseRaw: UInt,
        momentumPhaseRaw: UInt,
        phaseBeganMask: UInt = NSEvent.Phase.began.rawValue,
        phaseEndedOrCancelledMask: UInt = NSEvent.Phase.ended.rawValue | NSEvent.Phase.cancelled.rawValue
    ) -> Bool {
        let hasPhase = (phaseRaw != 0)
        let hasMomentum = (momentumPhaseRaw != 0)

        // 1. Active 2+ finger indirect trackpad gesture is driven natively via event4.
        if touchpadGestureActive || activeTouchCount >= 2 {
            suppressMomentumForCurrentGesture = true
            return false
        }

        // 2. While 1 indirect trackpad finger is lifting off after a gesture, suppress phased
        //    or momentum scroll events so nothing leaks onto mouse wheel.
        if activeTouchCount > 0 && (hasPhase || hasMomentum) {
            suppressMomentumForCurrentGesture = true
            return false
        }

        // 3. No indirect trackpad fingers are down: any unphased mouse wheel event (standard
        //    notched wheel OR smooth/hi-res wheel drivers like Logi Options+ / MOS / HID hi-res)
        //    always forwards immediately and clears stale trackpad momentum suppression.
        if !hasPhase && !hasMomentum {
            suppressMomentumForCurrentGesture = false
            return true
        }

        // 4. AppKit momentum phase: suppress ONLY the trailing momentum tail of a real indirect
        //    trackpad flick (never permanently via hasSeenIndirectTrackpad), so Magic Mouse and
        //    smooth-scroll drivers with their own momentum keep working cleanly on MacBooks.
        if hasMomentum {
            let suppressed = suppressMomentumForCurrentGesture
            if (momentumPhaseRaw & phaseEndedOrCancelledMask) != 0 {
                suppressMomentumForCurrentGesture = false
            }
            return !suppressed
        }

        // 5. Trailing phase == .ended/.cancelled right after trackpad fingers lifted.
        if (phaseRaw & phaseEndedOrCancelledMask) != 0 && suppressMomentumForCurrentGesture {
            return false
        }

        // 6. A fresh phase == .began with zero indirect trackpad fingers touching originates from
        //    a physical mouse (e.g. Apple Magic Mouse or smooth-scroll utility), not the trackpad.
        if (phaseRaw & phaseBeganMask) != 0 {
            suppressMomentumForCurrentGesture = false
            return true
        }

        return !suppressMomentumForCurrentGesture
    }

    /// Accumulates smooth/hi-res mouse scroll deltas into matched discrete `REL_WHEEL` detents
    /// and exact `detent * 120` `REL_WHEEL_HI_RES` pairs required by HarmonyOS `libinput`'s
    /// `LIBINPUT_EVENT_POINTER_AXIS` (`abs(hi_res) >= 60`) gate. Never emits bare `delta == 0`
    /// hi-res-only frames that HarmonyOS `mmi_service` ignores.
    public mutating func resolveMouseScrollDeltas(
        scrollingDeltaY: Double,
        scrollingDeltaX: Double,
        fallbackDeltaY: Double,
        fallbackDeltaX: Double,
        hasPreciseDeltas: Bool,
        nowNs: UInt64 = FrameProfiler.nowNs()
    ) -> (deltaY: Int32, deltaX: Int32, hiResY: Int32, hiResX: Int32) {
        let baseY = scrollingDeltaY != 0 ? scrollingDeltaY : fallbackDeltaY
        let baseX = scrollingDeltaX != 0 ? scrollingDeltaX : fallbackDeltaX
        if !hasPreciseDeltas {
            preciseScrollRemainderY = 0
            preciseScrollRemainderX = 0
            let dy = baseY == 0 ? 0 : (baseY > 0 ? max(1, Int32(baseY.rounded())) : min(-1, Int32(baseY.rounded())))
            let dx = baseX == 0 ? 0 : (baseX > 0 ? max(1, Int32(baseX.rounded())) : min(-1, Int32(baseX.rounded())))
            return (dy, dx, dy &* 120, dx &* 120)
        }

        // Reset fractional remainder after idle pauses or direction reversal.
        if lastPreciseScrollNs > 0 && nowNs > lastPreciseScrollNs && (nowNs - lastPreciseScrollNs) > 250_000_000 {
            preciseScrollRemainderY = 0
            preciseScrollRemainderX = 0
        }
        lastPreciseScrollNs = nowNs

        let scale = 0.15
        let rawY = baseY * scale
        let rawX = baseX * scale
        if (rawY > 0 && preciseScrollRemainderY < 0) || (rawY < 0 && preciseScrollRemainderY > 0) {
            preciseScrollRemainderY = 0
        }
        if (rawX > 0 && preciseScrollRemainderX < 0) || (rawX < 0 && preciseScrollRemainderX > 0) {
            preciseScrollRemainderX = 0
        }
        preciseScrollRemainderY += rawY
        preciseScrollRemainderX += rawX
        let dy = Int32(preciseScrollRemainderY.rounded(.towardZero))
        let dx = Int32(preciseScrollRemainderX.rounded(.towardZero))
        preciseScrollRemainderY -= Double(dy)
        preciseScrollRemainderX -= Double(dx)

        return (dy, dx, dy &* 120, dx &* 120)
    }

    private var preciseScrollRemainderY: Double = 0
    private var preciseScrollRemainderX: Double = 0
    private var lastPreciseScrollNs: UInt64 = 0
}

/// Gates indirect Mac trackpad multi-finger forwarding onto `MINPUT_DEV_TOUCHPAD` (`/dev/input/event4`)
/// so stationary 2-finger taps and 2-finger physical clicks NEVER synthesize a duplicate `BTN_RIGHT`
/// inside HarmonyOS `libinput` alongside macOS AppKit's `rightMouseDown`/`rightMouseUp` on `event3`,
/// while real 2-finger scrolls/pinches and 3+/4-finger gestures engage seamlessly.
public struct IndirectTouchpadRouter: @unchecked Sendable {
    /// Minimum 2-finger travel (in `event4` `40 units/mm` space) before forwarding contacts to `event4`.
    /// `80` units = `2.0 mm`, comfortably above `libinput`'s `1.3 mm` (`52` unit) tap-motion threshold so
    /// once a 2-finger gesture enters `event4`, `libinput` immediately leaves tap state and can never
    /// emit a spurious `BTN_RIGHT` on finger release (even on sloppy taps or trailing grazes).
    public static let twoFingerMotionThresholdUnits: Int32 = 80

    public struct TouchSample {
        public let key: AnyHashable
        public let x: Int32
        public let y: Int32

        public init(key: AnyHashable, x: Int32, y: Int32) {
            self.key = key
            self.x = x
            self.y = y
        }
    }

    private struct TrackedFinger {
        let slot: Int32
        var trackingID: Int32
        var initialX: Int32
        var initialY: Int32
        var x: Int32
        var y: Int32
        var announced: Bool
    }

    private var contacts: [AnyHashable: TrackedFinger] = [:]
    private var nextTrackingID: Int32 = 1
    private var reportedFingerCount: Int = 0
    private var twoFingerAnchorTimestamp: TimeInterval?
    private var lastEmittedTimestamp: TimeInterval?
    public private(set) var gestureEngaged: Bool = false
    public private(set) var suppressedByMouseButton: Bool = false

    public init() {}

    public func isTracking(_ key: AnyHashable) -> Bool {
        contacts[key] != nil
    }

    private func allocateSlot() -> Int32? {
        let used = Set(contacts.values.map(\.slot))
        for slot in 0..<LinuxInputCode.touchpadMaxSlots where !used.contains(slot) {
            return slot
        }
        return nil
    }

    private mutating func allocateTrackingID() -> Int32 {
        let id = nextTrackingID
        nextTrackingID = (nextTrackingID >= 65_535) ? 1 : (nextTrackingID + 1)
        return id
    }

    private mutating func computeDeltaTenthsMs(
        for timestamp: TimeInterval,
        resetAfter: Bool,
        isGestureStart: Bool = false
    ) -> UInt16 {
        defer {
            lastEmittedTimestamp = resetAfter ? nil : timestamp
        }
        guard !isGestureStart, let prev = lastEmittedTimestamp else {
            return 0
        }
        return InputEventBuilder.encodeDeltaTenthsMs(timestamp - prev)
    }

    /// Suppresses 2-finger `event4` activation while a mouse button is pressed on `event3`
    /// (preventing slight finger wiggle during a Force Touch 2-finger click from engaging `event4`),
    /// and cleanly releases any already-engaged `event4` gesture.
    public mutating func noteMouseButtonDown(scrollFilter: inout TrackpadScrollFilter) -> [InputPacket] {
        if !contacts.isEmpty {
            suppressedByMouseButton = true
        }
        guard gestureEngaged else { return [] }
        return releaseEngagedGesture(timestamp: nil, scrollFilter: &scrollFilter, keepTrackedFingers: true)
    }

    /// Clears button-based suppression once no mouse buttons remain pressed and fewer than 2 fingers touch.
    public mutating func noteAllMouseButtonsUp() {
        if contacts.count < 2 {
            suppressedByMouseButton = false
        }
    }

    /// Releases all active `event4` contacts and resets router state.
    public mutating func cancelAll(scrollFilter: inout TrackpadScrollFilter) -> [InputPacket] {
        let packets = releaseEngagedGesture(timestamp: nil, scrollFilter: &scrollFilter, keepTrackedFingers: false)
        contacts.removeAll()
        twoFingerAnchorTimestamp = nil
        lastEmittedTimestamp = nil
        suppressedByMouseButton = false
        scrollFilter.cancelGesture()
        return packets
    }

    private mutating func releaseEngagedGesture(
        timestamp: TimeInterval?,
        scrollFilter: inout TrackpadScrollFilter,
        keepTrackedFingers: Bool
    ) -> [InputPacket] {
        var releasedSlots: [Int32] = []
        for key in contacts.keys {
            if var state = contacts[key], state.announced {
                releasedSlots.append(state.slot)
                state.announced = false
                state.trackingID = allocateTrackingID()
                state.initialX = state.x
                state.initialY = state.y
                if keepTrackedFingers {
                    contacts[key] = state
                }
            }
        }
        let wasEngaged = gestureEngaged
        gestureEngaged = false
        twoFingerAnchorTimestamp = nil
        let prevCount = reportedFingerCount
        reportedFingerCount = 0
        scrollFilter.noteIndirectTouches(activeCount: keepTrackedFingers ? contacts.count : 0, gestureActive: false)
        let delta: UInt16
        if let ts = timestamp {
            delta = computeDeltaTenthsMs(for: ts, resetAfter: true)
        } else {
            lastEmittedTimestamp = nil
            delta = 0
        }
        guard wasEngaged || !releasedSlots.isEmpty || prevCount > 0 else { return [] }
        return InputEventBuilder.touchpadFrame(
            activeContacts: [],
            releasedSlots: releasedSlots.sorted(),
            previousFingerCount: prevCount,
            deltaTenthsMs: delta
        )
    }

    /// Processes a snapshot of active indirect trackpad touches and returns zero or more
    /// `MINPUT_DEV_TOUCHPAD` MT Type-B packet frames to forward.
    public mutating func processTouches(
        _ activeTouches: [TouchSample],
        timestamp: TimeInterval,
        cancelled: Bool,
        hasPressedMouseButton: Bool,
        scrollFilter: inout TrackpadScrollFilter
    ) -> [[InputPacket]] {
        if cancelled || activeTouches.isEmpty {
            let pkt = cancelAll(scrollFilter: &scrollFilter)
            return pkt.isEmpty ? [] : [pkt]
        }

        let prevContactCount = contacts.count
        var activeByKey: [AnyHashable: TouchSample] = [:]
        activeByKey.reserveCapacity(activeTouches.count)
        for sample in activeTouches {
            activeByKey[sample.key] = sample
        }

        var releasedSlots: [Int32] = []
        for (key, state) in contacts where activeByKey[key] == nil {
            if state.announced {
                releasedSlots.append(state.slot)
            }
            contacts.removeValue(forKey: key)
        }

        var anyPositionChanged = false
        for (key, sample) in activeByKey {
            if var existing = contacts[key] {
                if existing.x != sample.x || existing.y != sample.y {
                    anyPositionChanged = true
                    existing.x = sample.x
                    existing.y = sample.y
                    contacts[key] = existing
                }
            } else if let slot = allocateSlot() {
                anyPositionChanged = true
                contacts[key] = TrackedFinger(
                    slot: slot,
                    trackingID: allocateTrackingID(),
                    initialX: sample.x,
                    initialY: sample.y,
                    x: sample.x,
                    y: sample.y,
                    announced: false
                )
            }
        }

        // Keep 1-finger cursor motion pixel-exact on MINPUT_DEV_MOUSE; exit event4 immediately on 2->1 lift.
        if contacts.count < 2 {
            if !hasPressedMouseButton {
                suppressedByMouseButton = false
            }
            twoFingerAnchorTimestamp = nil
            guard gestureEngaged || !releasedSlots.isEmpty || reportedFingerCount > 0 else {
                scrollFilter.noteIndirectTouches(activeCount: contacts.count, gestureActive: false)
                return []
            }
            for key in contacts.keys {
                if var state = contacts[key], state.announced {
                    releasedSlots.append(state.slot)
                    state.announced = false
                    state.trackingID = allocateTrackingID()
                    state.initialX = state.x
                    state.initialY = state.y
                    contacts[key] = state
                }
            }
            gestureEngaged = false
            let prevCount = reportedFingerCount
            reportedFingerCount = 0
            scrollFilter.noteIndirectTouches(activeCount: contacts.count, gestureActive: false)
            let delta = computeDeltaTenthsMs(for: timestamp, resetAfter: true)
            let packets = InputEventBuilder.touchpadFrame(
                activeContacts: [],
                releasedSlots: releasedSlots.sorted(),
                previousFingerCount: prevCount,
                deltaTenthsMs: delta
            )
            return packets.isEmpty ? [] : [packets]
        }

        if suppressedByMouseButton || hasPressedMouseButton {
            suppressedByMouseButton = true
            scrollFilter.noteIndirectTouches(activeCount: contacts.count, gestureActive: false)
            return []
        }

        // When transitioning from 0/1 finger into a 2-finger candidate set (e.g. cursor moved with
        // 1 finger onto a Dock icon, then a 2nd finger landed to right-click), re-anchor BOTH
        // fingers at displacement 0 so prior 1-finger travel cannot falsely trigger scroll mode.
        if !gestureEngaged && contacts.count == 2 && (prevContactCount < 2 || twoFingerAnchorTimestamp == nil) {
            for key in contacts.keys {
                if var state = contacts[key] {
                    state.initialX = state.x
                    state.initialY = state.y
                    contacts[key] = state
                }
            }
            twoFingerAnchorTimestamp = timestamp
            scrollFilter.noteIndirectTouches(activeCount: contacts.count, gestureActive: false)
            return []
        }

        // Gate 2-finger event4 activation behind a 2.0 mm motion threshold (> libinput's 1.3 mm
        // tap threshold). Stationary 2-finger taps/clicks send 0 packets to event4, eliminating
        // duplicate BTN_RIGHT synthesis. 3+ finger gestures engage immediately.
        let thresholdSq = Int64(Self.twoFingerMotionThresholdUnits) * Int64(Self.twoFingerMotionThresholdUnits)
        var justEngagedTwoFingerMotion = false
        if !gestureEngaged {
            if contacts.count >= 3 {
                gestureEngaged = true
            } else {
                var exceeded = false
                for state in contacts.values {
                    let dx = Int64(state.x - state.initialX)
                    let dy = Int64(state.y - state.initialY)
                    if dx * dx + dy * dy >= thresholdSq {
                        exceeded = true
                        break
                    }
                }
                guard exceeded else {
                    scrollFilter.noteIndirectTouches(activeCount: contacts.count, gestureActive: false)
                    return []
                }
                gestureEngaged = true
                justEngagedTwoFingerMotion = true
            }
        }

        scrollFilter.noteIndirectTouches(activeCount: contacts.count, gestureActive: true)

        let sortedKeys = contacts.keys.sorted {
            (contacts[$0]?.slot ?? 0) < (contacts[$1]?.slot ?? 0)
        }

        if justEngagedTwoFingerMotion {
            // Emit Frame 1 at initial anchor positions (isNew=true) followed immediately by
            // Frame 2 at current moved positions (>= 2.0 mm away) so libinput exits tap state
            // on the very first move and can never emit a spurious BTN_RIGHT on finger release.
            var anchorContacts: [InputEventBuilder.TouchpadContact] = []
            var movedContacts: [InputEventBuilder.TouchpadContact] = []
            anchorContacts.reserveCapacity(sortedKeys.count)
            movedContacts.reserveCapacity(sortedKeys.count)
            for key in sortedKeys {
                guard var state = contacts[key] else { continue }
                state.announced = true
                contacts[key] = state
                anchorContacts.append(
                    InputEventBuilder.TouchpadContact(
                        slot: state.slot,
                        trackingID: state.trackingID,
                        x: state.initialX,
                        y: state.initialY,
                        isNew: true
                    )
                )
                movedContacts.append(
                    InputEventBuilder.TouchpadContact(
                        slot: state.slot,
                        trackingID: state.trackingID,
                        x: state.x,
                        y: state.y,
                        isNew: false
                    )
                )
            }
            let anchorFrame = InputEventBuilder.touchpadFrame(
                activeContacts: anchorContacts,
                releasedSlots: releasedSlots.sorted(),
                previousFingerCount: reportedFingerCount,
                deltaTenthsMs: 0
            )
            let dtFromAnchor = twoFingerAnchorTimestamp.map { timestamp - $0 }
            let moveDelta = InputEventBuilder.encodeDeltaTenthsMs(dtFromAnchor)
            lastEmittedTimestamp = timestamp
            reportedFingerCount = movedContacts.count
            let moveFrame = InputEventBuilder.touchpadFrame(
                activeContacts: movedContacts,
                releasedSlots: [],
                previousFingerCount: anchorContacts.count,
                deltaTenthsMs: moveDelta
            )
            var frames: [[InputPacket]] = []
            if !anchorFrame.isEmpty { frames.append(anchorFrame) }
            if !moveFrame.isEmpty { frames.append(moveFrame) }
            return frames
        }

        var frameContacts: [InputEventBuilder.TouchpadContact] = []
        frameContacts.reserveCapacity(sortedKeys.count)
        var anyNewContact = false
        for key in sortedKeys {
            guard var state = contacts[key] else { continue }
            let isNew = !state.announced
            if isNew { anyNewContact = true }
            state.announced = true
            contacts[key] = state
            frameContacts.append(
                InputEventBuilder.TouchpadContact(
                    slot: state.slot,
                    trackingID: state.trackingID,
                    x: state.x,
                    y: state.y,
                    isNew: isNew
                )
            )
        }

        // Skip redundant zero-delta frames when finger set and quantized positions are unchanged
        // so libinput never sees spurious dx=0/dy=0 velocity dips during slow 2-finger scrolling.
        if !anyPositionChanged && !anyNewContact && releasedSlots.isEmpty && reportedFingerCount == frameContacts.count {
            return []
        }

        let deltaTenthsMs = computeDeltaTenthsMs(
            for: timestamp,
            resetAfter: false,
            isGestureStart: (reportedFingerCount == 0)
        )
        let packets = InputEventBuilder.touchpadFrame(
            activeContacts: frameContacts,
            releasedSlots: releasedSlots.sorted(),
            previousFingerCount: reportedFingerCount,
            deltaTenthsMs: deltaTenthsMs
        )
        reportedFingerCount = frameContacts.count
        return packets.isEmpty ? [] : [packets]
    }
}

/// Computes the host-to-guest VSync phase-lead schedule delay so the guest compositor wakes up
/// `phaseLeadMs` before the next `CAMetalDisplayLink` frame rather than immediately after a
/// missed deadline, reducing `presentDelayMs` while keeping steady-state cadence locked to host ProMotion.
public enum VsyncPhaseScheduler {
    public static let defaultPhaseLeadMs: Double = 5.0

    public static func resolvedPhaseLeadMs(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Double {
        if let raw = environment["MACMONY_VSYNC_LEAD_MS"], let parsed = Double(raw), parsed.isFinite {
            return max(0.0, parsed)
        }
        return defaultPhaseLeadMs
    }

    /// Returns the delay in seconds after a `CAMetalDisplayLink` callback at which the guest
    /// VSYNC pulse should fire so it arrives `phaseLeadMs` ahead of the next display-link wakeup.
    /// Returns `0.0` (fire immediately) when `phaseLeadMs <= 0` or `phaseLeadMs` covers the full period.
    public static func computeScheduleDelaySeconds(periodSeconds: Double, phaseLeadMs: Double) -> Double {
        guard periodSeconds.isFinite, periodSeconds > 0.001,
              phaseLeadMs.isFinite, phaseLeadMs > 0.0
        else {
            return 0.0
        }
        let leadSec = phaseLeadMs / 1000.0
        let delay = periodSeconds - leadSec
        return delay > 0.0005 ? delay : 0.0
    }
}

/// Dedicated off-main-thread `CAMetalDisplayLink` renderer presenting zero-copy `MTLTexture`s
/// (via a host-private 6-slot GPU snapshot ring with `MTLEvent` GPU-timeline sync that decouples
/// presentation from KosmicKrisp's untracked `MTLHeap` swapchain without CPU stalls) or CPU
/// fallback `DisplayFrame`s into an EDR-capable `.rgba16Float` / SDR `.bgra8Unorm` `CAMetalLayer`.
private final class MetalDisplayRenderer: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    private static let snapshotRingSize = 6

    private struct SnapshotSlot {
        var texture: MTLTexture
        var logicalWidth: Int
        var logicalHeight: Int
        var forceOpaqueAlpha: Bool
        var edrGain: Float
        var colorSpace: DisplayColorSpace
        var submittedAtNs: UInt64
        var eventValue: UInt64
    }

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let snapshotCommandQueue: MTLCommandQueue
    private let snapshotEvent: MTLEvent?
    private let snapshotEncodeLock = NSLock()
    private var nextSnapshotEventValue: UInt64 = 0
    private let pipelineStateSDR: MTLRenderPipelineState
    private let pipelineStateEDR: MTLRenderPipelineState
    private let cursorPipelineStateSDR: MTLRenderPipelineState
    private let cursorPipelineStateEDR: MTLRenderPipelineState
    private let samplerState: MTLSamplerState
    private let metalLayer: CAMetalLayer

    private struct PendingCursorUpload {
        var width: Int
        var height: Int
        var stride: Int
        var format: DisplayPixelFormat
        var pixels: Data
    }

    private let lock = NSLock()
    private var snapshotSlots: [SnapshotSlot?] = Array(repeating: nil, count: snapshotRingSize)
    private var snapshotInUse: [Int] = Array(repeating: 0, count: snapshotRingSize)
    private var latestSnapshotSlot: Int = -1
    private var cursorTextures: [MTLTexture?] = [nil, nil]
    private var cursorTextureFormats: [MTLPixelFormat] = [.rgba8Unorm, .rgba8Unorm]
    private var activeCursorTextureSlot: Int = 0
    private var pendingCursorUpload: PendingCursorUpload?
    private var cursorVisible: Bool = false
    private var cursorX: Int32 = 0
    private var cursorY: Int32 = 0
    private var cursorWidth: Int = 0
    private var cursorHeight: Int = 0
    private var cursorPremultiplied: Bool = true
    private var activeTexture: MTLTexture?
    private var ownsActiveTexture: Bool = false
    private var activeTextureFormat: MTLPixelFormat = .rgba8Unorm
    private var pendingCPUFrame: DisplayFrame?
    private var frameWidth: Int = 0
    private var frameHeight: Int = 0
    private var forceOpaqueAlpha: Bool = false
    private var activeEDRGain: Float = 1.0
    private var activeColorSpace: DisplayColorSpace = .sRGB
    private var maxEDRHeadroom: Float = 1.0
    private var sdrWhiteNits: Float = 203.0
    private var hasNewContent: Bool = false
    private var hasNewFrameContent: Bool = false
    private var pendingSubmittedAtNs: UInt64 = 0
    private var viewBounds: CGRect = .zero
    private var drawablePixelSize: CGSize = .zero
    private var targetRefreshHz: Int = 120
    private var isRunning: Bool = false
    private var isStopped: Bool = false

    private var renderThread: Thread?
    private var renderRunLoop: CFRunLoop?
    private var displayLink: CAMetalDisplayLink?
    private let vsyncLeadQueue = DispatchQueue(label: "org.macmony.display.vsync-lead", qos: .userInteractive)
    private var vsyncLeadTimer: DispatchSourceTimer?
    private var lastDisplayLinkCallbackSec: CFTimeInterval = 0
    private var estimatedDisplayPeriodSec: Double = 1.0 / 120.0
    private var _vsyncPhaseLeadMs: Double = VsyncPhaseScheduler.resolvedPhaseLeadMs()

    var vsyncPhaseLeadMs: Double {
        get {
            lock.lock(); defer { lock.unlock() }
            return _vsyncPhaseLeadMs
        }
        set {
            let clamped = newValue.isFinite ? max(0.0, newValue) : 0.0
            lock.lock()
            _vsyncPhaseLeadMs = clamped
            lock.unlock()
        }
    }

    var onVsyncTick: (@Sendable (UInt64) -> Void)?
    var onFrameSizeChanged: (@Sendable (Int, Int) -> Void)?
    var frameProfiler: FrameProfiler?

    private struct FragmentUniforms {
        var forceOpaqueAlpha: UInt32
        var outputLinearEDR: UInt32
        var inputIsLinear: UInt32
        var colorSpace: UInt32
        var edrGain: Float
        var maxEDRHeadroom: Float
        var sdrWhiteNits: Float
    }

    private struct CursorVertexUniforms {
        var originNorm: SIMD2<Float>
        var sizeNorm: SIMD2<Float>
    }

    private struct CursorFragmentUniforms {
        var outputLinearEDR: UInt32
        var premultiplied: UInt32
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    struct FragmentUniforms {
        uint forceOpaqueAlpha;
        uint outputLinearEDR;
        uint inputIsLinear;
        uint colorSpace; // 0=sRGB, 1=DisplayP3, 2=BT2020_HLG, 3=BT2020_PQ, 4=BT2020_Linear
        float edrGain;
        float maxEDRHeadroom;
        float sdrWhiteNits;
    };

    static inline float3 srgb_to_linear(float3 c) {
        float3 lo = c / 12.92;
        float3 hi = pow((c + 0.055) / 1.055, float3(2.4));
        return select(hi, lo, c <= float3(0.04045));
    }

    static inline float3 linear_to_srgb(float3 c) {
        float3 lo = c * 12.92;
        float3 hi = 1.055 * pow(max(c, float3(0.0)), float3(1.0 / 2.4)) - 0.055;
        return select(hi, lo, c <= float3(0.0031308));
    }

    // D65 linear sRGB -> Display-P3
    static inline float3 srgb_to_p3(float3 rgb) {
        return float3(
            0.822462 * rgb.r + 0.177538 * rgb.g,
            0.033194 * rgb.r + 0.966806 * rgb.g,
            0.017083 * rgb.r + 0.072397 * rgb.g + 0.910520 * rgb.b
        );
    }

    // D65 linear BT.2020 -> Display-P3
    static inline float3 bt2020_to_p3(float3 rgb) {
        return float3(
             1.343578 * rgb.r - 0.282180 * rgb.g - 0.061399 * rgb.b,
            -0.065297 * rgb.r + 1.075788 * rgb.g - 0.010490 * rgb.b,
             0.002822 * rgb.r - 0.019598 * rgb.g + 1.016777 * rgb.b
        );
    }

    // D65 linear BT.2020 -> sRGB
    static inline float3 bt2020_to_srgb(float3 rgb) {
        return float3(
             1.660491 * rgb.r - 0.587641 * rgb.g - 0.072850 * rgb.b,
            -0.124550 * rgb.r + 1.132900 * rgb.g - 0.008349 * rgb.b,
            -0.018151 * rgb.r - 0.100579 * rgb.g + 1.118730 * rgb.b
        );
    }

    // Hue-preserving soft roll-off into [1.0, maxHeadroom] leaving SDR [0..1] 100% untouched.
    static inline float3 soft_clip_edr(float3 rgb, float maxHeadroom) {
        float peak = max(rgb.r, max(rgb.g, rgb.b));
        if (maxHeadroom <= 1.001) {
            return min(rgb, float3(1.0));
        }
        if (peak <= 1.0) {
            return rgb;
        }
        float knee = max(1.0, maxHeadroom * 0.85);
        if (peak <= knee) {
            return rgb;
        }
        float span = max(maxHeadroom - knee, 1e-4);
        float over = peak - knee;
        float compressed = knee + span * (over / (over + span));
        return rgb * (compressed / peak);
    }

    // ITU-R BT.2100 HLG inverse OETF + OOTF normalized to host SDR white & EDR headroom.
    static inline float3 hlg_to_linear_edr(float3 e, float edrGain, float maxHeadroom, float sdrWhiteNits) {
        constexpr float a = 0.17883277;
        constexpr float b = 0.28466892;
        constexpr float c = 0.55991073;
        float3 ec = clamp(e, float3(0.0), float3(1.0));
        float3 lo = (ec * ec) / 3.0;
        float3 hi = (exp((ec - c) / a) + b) / 12.0;
        float3 scene = select(hi, lo, ec <= float3(0.5));
        float ys = max(dot(scene, float3(0.2627, 0.6780, 0.0593)), 1e-6);
        float sdrRef = max(sdrWhiteNits, 80.0);
        float peak = (edrGain > 1.001) ? edrGain : max(1.0, min(maxHeadroom, 1000.0 / sdrRef));
        return scene * pow(ys, 0.2) * peak;
    }

    // ITU-R BT.2100 ST 2084 PQ EOTF normalized to live host sdrWhiteNits -> 1.0.
    static inline float3 pq_to_linear_edr(float3 e, float sdrWhiteNits) {
        constexpr float m1 = 0.1593017578125;
        constexpr float m2 = 78.84375;
        constexpr float c1 = 0.8359375;
        constexpr float c2 = 18.8515625;
        constexpr float c3 = 18.6875;
        float3 p = pow(clamp(e, float3(0.0), float3(1.0)), float3(1.0 / m2));
        float3 num = max(p - c1, float3(0.0));
        float3 den = max(c2 - c3 * p, float3(1e-6));
        return pow(num / den, float3(1.0 / m1)) * (10000.0 / max(sdrWhiteNits, 80.0));
    }

    vertex VertexOut macmony_display_vertex(uint vid [[vertex_id]]) {
        constexpr float2 positions[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        constexpr float2 uvs[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        VertexOut out;
        out.position = float4(positions[vid], 0.0, 1.0);
        out.uv = uvs[vid];
        return out;
    }

    fragment float4 macmony_display_fragment(
        VertexOut in [[stage_in]],
        texture2d<float> colorTex [[texture(0)]],
        sampler linearSampler [[sampler(0)]],
        constant FragmentUniforms &uniforms [[buffer(0)]]
    ) {
        float4 color = colorTex.sample(linearSampler, in.uv);
        if (uniforms.outputLinearEDR != 0) {
            // Output space is CGColorSpace.extendedLinearDisplayP3 (1.0 = SDR white, >1.0 = XDR EDR).
            float3 outP3;
            if (uniforms.colorSpace == 2u) {
                outP3 = bt2020_to_p3(hlg_to_linear_edr(color.rgb, uniforms.edrGain, uniforms.maxEDRHeadroom, uniforms.sdrWhiteNits));
            } else if (uniforms.colorSpace == 3u) {
                outP3 = bt2020_to_p3(pq_to_linear_edr(color.rgb, uniforms.sdrWhiteNits));
            } else if (uniforms.colorSpace == 4u) {
                float3 lin2020 = (uniforms.inputIsLinear != 0) ? color.rgb : srgb_to_linear(max(color.rgb, float3(0.0)));
                outP3 = bt2020_to_p3(lin2020) * uniforms.edrGain;
            } else if (uniforms.colorSpace == 1u) {
                // When HarmonyOS scales SDR by gamma-2.2 SDRBrightnessRatio (edrGain > 1), pow(c, 2.2) * edrGain recovers SDR white to exact 1.000.
                float3 linP3 = (uniforms.inputIsLinear != 0)
                    ? color.rgb
                    : ((uniforms.edrGain > 1.001) ? pow(max(color.rgb, float3(0.0)), float3(2.2)) : srgb_to_linear(max(color.rgb, float3(0.0))));
                outP3 = linP3 * uniforms.edrGain;
            } else {
                float3 linSRGB = (uniforms.inputIsLinear != 0)
                    ? color.rgb
                    : ((uniforms.edrGain > 1.001) ? pow(max(color.rgb, float3(0.0)), float3(2.2)) : srgb_to_linear(max(color.rgb, float3(0.0))));
                outP3 = srgb_to_p3(linSRGB) * uniforms.edrGain;
            }
            color.rgb = soft_clip_edr(outP3, uniforms.maxEDRHeadroom);
        } else if (uniforms.colorSpace >= 2u || uniforms.inputIsLinear != 0 || uniforms.edrGain > 1.001) {
            float3 linSRGB;
            if (uniforms.colorSpace == 2u) {
                linSRGB = bt2020_to_srgb(hlg_to_linear_edr(color.rgb, uniforms.edrGain, 1.0, uniforms.sdrWhiteNits));
            } else if (uniforms.colorSpace == 3u) {
                linSRGB = bt2020_to_srgb(pq_to_linear_edr(color.rgb, uniforms.sdrWhiteNits));
            } else if (uniforms.colorSpace == 4u) {
                float3 lin2020 = (uniforms.inputIsLinear != 0) ? color.rgb : srgb_to_linear(max(color.rgb, float3(0.0)));
                linSRGB = bt2020_to_srgb(lin2020) * uniforms.edrGain;
            } else {
                float3 lin = (uniforms.inputIsLinear != 0)
                    ? color.rgb
                    : ((uniforms.edrGain > 1.001) ? pow(max(color.rgb, float3(0.0)), float3(2.2)) : srgb_to_linear(max(color.rgb, float3(0.0))));
                linSRGB = lin * uniforms.edrGain;
            }
            color.rgb = linear_to_srgb(clamp(linSRGB, float3(0.0), float3(1.0)));
        }
        if (uniforms.forceOpaqueAlpha != 0) {
            color.a = 1.0;
        }
        return color;
    }

    struct CursorVertexUniforms {
        float2 originNorm;
        float2 sizeNorm;
    };

    struct CursorFragmentUniforms {
        uint outputLinearEDR;
        uint premultiplied;
    };

    vertex VertexOut macmony_cursor_vertex(
        uint vid [[vertex_id]],
        constant CursorVertexUniforms &u [[buffer(0)]]
    ) {
        constexpr float2 quadUVs[4] = {
            float2(0.0, 0.0),
            float2(1.0, 0.0),
            float2(0.0, 1.0),
            float2(1.0, 1.0)
        };
        float2 uv = quadUVs[vid];
        float2 normPos = u.originNorm + uv * u.sizeNorm;
        VertexOut out;
        out.position = float4(normPos.x * 2.0 - 1.0, 1.0 - normPos.y * 2.0, 0.0, 1.0);
        out.uv = uv;
        return out;
    }

    fragment float4 macmony_cursor_fragment(
        VertexOut in [[stage_in]],
        texture2d<float> cursorTex [[texture(0)]],
        sampler linearSampler [[sampler(0)]],
        constant CursorFragmentUniforms &u [[buffer(0)]]
    ) {
        float4 c = cursorTex.sample(linearSampler, in.uv);
        if (u.outputLinearEDR != 0) {
            float3 straight = (u.premultiplied != 0 && c.a > 1e-4)
                ? clamp(c.rgb / c.a, float3(0.0), float3(1.0))
                : clamp(c.rgb, float3(0.0), float3(1.0));
            float3 linP3 = srgb_to_p3(srgb_to_linear(straight));
            return float4(linP3 * c.a, c.a);
        }
        if (u.premultiplied != 0) {
            return c;
        }
        return float4(c.rgb * c.a, c.a);
    }
    """

    init(metalLayer: CAMetalLayer, initialRefreshHz: Int, enableEDR: Bool = true) throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw DisplayMetalError.noMetalDevice
        }
        guard let queue = device.makeCommandQueue(),
              let snapQueue = device.makeCommandQueue()
        else {
            throw DisplayMetalError.commandQueueFailed
        }
        let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        guard let vertexFn = library.makeFunction(name: "macmony_display_vertex"),
              let fragmentFn = library.makeFunction(name: "macmony_display_fragment"),
              let cursorVertexFn = library.makeFunction(name: "macmony_cursor_vertex"),
              let cursorFragmentFn = library.makeFunction(name: "macmony_cursor_fragment")
        else {
            throw DisplayMetalError.shaderFunctionMissing
        }

        let sdrDesc = MTLRenderPipelineDescriptor()
        sdrDesc.vertexFunction = vertexFn
        sdrDesc.fragmentFunction = fragmentFn
        sdrDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        let pipelineSDR = try device.makeRenderPipelineState(descriptor: sdrDesc)

        let edrDesc = MTLRenderPipelineDescriptor()
        edrDesc.vertexFunction = vertexFn
        edrDesc.fragmentFunction = fragmentFn
        edrDesc.colorAttachments[0].pixelFormat = .rgba16Float
        let pipelineEDR = try device.makeRenderPipelineState(descriptor: edrDesc)

        func makeCursorPipeline(pixelFormat: MTLPixelFormat) throws -> MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = cursorVertexFn
            desc.fragmentFunction = cursorFragmentFn
            let att = desc.colorAttachments[0]!
            att.pixelFormat = pixelFormat
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .add
            att.alphaBlendOperation = .add
            att.sourceRGBBlendFactor = .one
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: desc)
        }
        let cursorPipelineSDR = try makeCursorPipeline(pixelFormat: .bgra8Unorm)
        let cursorPipelineEDR = try makeCursorPipeline(pixelFormat: .rgba16Float)

        let samplerDesc = MTLSamplerDescriptor()
        samplerDesc.minFilter = .linear
        samplerDesc.magFilter = .linear
        samplerDesc.sAddressMode = .clampToEdge
        samplerDesc.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: samplerDesc) else {
            throw DisplayMetalError.samplerCreationFailed
        }

        self.device = device
        self.commandQueue = queue
        self.snapshotCommandQueue = snapQueue
        self.snapshotEvent = device.makeEvent()
        self.pipelineStateSDR = pipelineSDR
        self.pipelineStateEDR = pipelineEDR
        self.cursorPipelineStateSDR = cursorPipelineSDR
        self.cursorPipelineStateEDR = cursorPipelineEDR
        self.samplerState = sampler
        self.metalLayer = metalLayer
        self.targetRefreshHz = max(60, initialRefreshHz)
        self.estimatedDisplayPeriodSec = 1.0 / Double(max(60, initialRefreshHz))

        super.init()

        metalLayer.device = device
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.presentsWithTransaction = false
        metalLayer.displaySyncEnabled = true
        applyLayerEDRConfiguration(enableEDR)
    }

    func updateDisplayCapabilities(_ caps: DisplayCapabilities) {
        lock.lock()
        maxEDRHeadroom = caps.effectiveEDRHeadroom
        sdrWhiteNits = max(80.0, caps.sdrWhiteNits)
        if activeTexture != nil || pendingCPUFrame != nil {
            hasNewContent = true
        }
        lock.unlock()
    }

    func applyLayerEDRConfiguration(_ enableEDR: Bool) {
        if enableEDR {
            metalLayer.pixelFormat = .rgba16Float
            metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            metalLayer.wantsExtendedDynamicRangeContent = true
        } else {
            metalLayer.pixelFormat = .bgra8Unorm
            metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            metalLayer.wantsExtendedDynamicRangeContent = false
        }
        lock.lock()
        if activeTexture != nil || pendingCPUFrame != nil {
            hasNewContent = true
        }
        lock.unlock()
    }

    deinit {
        stop()
    }

    func start() {
        lock.lock()
        guard !isRunning && !isStopped else {
            lock.unlock()
            return
        }
        isRunning = true
        let targetHz = targetRefreshHz
        lock.unlock()

        let startedSem = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else {
                startedSem.signal()
                return
            }
            let rl = RunLoop.current
            let cfRL = rl.getCFRunLoop()
            let link = CAMetalDisplayLink(metalLayer: self.metalLayer)
            link.delegate = self
            link.preferredFrameLatency = 1.0
            let maxHz = Float(max(60, targetHz))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60.0, maximum: maxHz, preferred: maxHz)
            link.add(to: rl, forMode: .common)

            self.lock.lock()
            self.renderRunLoop = cfRL
            self.displayLink = link
            let shouldExitImmediately = self.isStopped
            self.lock.unlock()
            startedSem.signal()

            if !shouldExitImmediately {
                CFRunLoopRun()
            }

            link.isPaused = true
            link.invalidate()
            self.lock.lock()
            self.displayLink = nil
            self.renderRunLoop = nil
            self.isRunning = false
            self.lock.unlock()
        }
        thread.name = "org.macmony.display.render"
        thread.qualityOfService = .userInteractive
        self.renderThread = thread
        thread.start()
        _ = startedSem.wait(timeout: .now() + 2.0)
    }

    func stop() {
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }
        isStopped = true
        let rl = renderRunLoop
        let pendingTimer = vsyncLeadTimer
        vsyncLeadTimer = nil
        lock.unlock()

        pendingTimer?.cancel()
        if let rl {
            CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) {
                CFRunLoopStop(rl)
            }
            CFRunLoopWakeUp(rl)
        }
    }

    func setPaused(_ paused: Bool) {
        lock.lock()
        let link = displayLink
        let rl = renderRunLoop
        let pendingTimer = paused ? vsyncLeadTimer : nil
        if paused {
            vsyncLeadTimer = nil
            lastDisplayLinkCallbackSec = 0
        }
        lock.unlock()
        pendingTimer?.cancel()
        guard let link, let rl else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) {
            link.isPaused = paused
        }
        CFRunLoopWakeUp(rl)
    }

    func setPreferredFramesPerSecond(_ fps: Int) {
        let clamped = max(60, fps)
        lock.lock()
        targetRefreshHz = clamped
        let link = displayLink
        let rl = renderRunLoop
        lock.unlock()
        guard let link, let rl else { return }
        let maxHz = Float(clamped)
        CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60.0, maximum: maxHz, preferred: maxHz)
        }
        CFRunLoopWakeUp(rl)
    }

    func updateViewportGeometry(bounds: CGRect, backingScale: CGFloat) {
        let scale = max(1.0, backingScale)
        let pxW = max(1.0, (bounds.width * scale).rounded())
        let pxH = max(1.0, (bounds.height * scale).rounded())
        lock.lock()
        viewBounds = bounds
        drawablePixelSize = CGSize(width: pxW, height: pxH)
        if activeTexture != nil || pendingCPUFrame != nil {
            hasNewContent = true
        }
        lock.unlock()
    }

    var currentFrameDimensions: (width: Int, height: Int) {
        lock.lock(); defer { lock.unlock() }
        return (frameWidth, frameHeight)
    }

    var hasActiveTexture: Bool {
        lock.lock(); defer { lock.unlock() }
        return activeTexture != nil || pendingCPUFrame != nil
    }

    private func releaseSnapshotSlot(_ slot: Int) {
        guard slot >= 0 && slot < Self.snapshotRingSize else { return }
        lock.lock()
        if snapshotInUse[slot] > 0 {
            snapshotInUse[slot] -= 1
        }
        lock.unlock()
    }

    /// Thread-safe zero-copy Metal texture submission callable directly from AF_VSOCK threads
    /// without hopping onto the main thread.
    ///
    /// Blits into a host-private 6-slot snapshot ring (`MTLStorageMode.private`) and binds
    /// `(texture, forceOpaqueAlpha, edrGain, colorSpace)` atomically per slot. When `onCompleted`
    /// is supplied, synchronizes with `CAMetalDisplayLink` via `MTLEvent` on the GPU timeline
    /// without blocking the caller thread and invokes `onCompleted` from the blit's completion
    /// handler so `MDISP_DONE` is strictly deferred until the untracked source heap is safe to reuse.
    func submitTexture(
        _ texture: MTLTexture,
        logicalWidth: Int? = nil,
        logicalHeight: Int? = nil,
        forceOpaqueAlpha: Bool,
        edrGain: Float = 1.0,
        colorSpace: DisplayColorSpace = .sRGB,
        submittedAtNs: UInt64 = FrameProfiler.nowNs(),
        onCompleted: (@Sendable () -> Void)? = nil
    ) {
        let w = texture.width
        let h = texture.height
        let effW = (logicalWidth ?? 0) > 0 ? logicalWidth! : w
        let effH = (logicalHeight ?? 0) > 0 ? logicalHeight! : h
        let fmt = texture.pixelFormat
        guard w > 0, h > 0 else {
            onCompleted?()
            return
        }

        // 1. Reserve a free host-private snapshot slot that is neither the latest ready frame
        //    nor currently pinned by an in-flight blit or CAMetalDisplayLink command buffer.
        lock.lock()
        var writeSlot = -1
        for i in 0..<Self.snapshotRingSize where i != latestSnapshotSlot && snapshotInUse[i] == 0 {
            writeSlot = i
            break
        }
        if writeSlot < 0 {
            for i in 0..<Self.snapshotRingSize where snapshotInUse[i] == 0 {
                writeSlot = i
                break
            }
        }
        var existingSlotTex: MTLTexture? = nil
        if writeSlot >= 0 {
            snapshotInUse[writeSlot] += 1
            existingSlotTex = snapshotSlots[writeSlot]?.texture
        }
        lock.unlock()

        let clampedGain = (edrGain.isFinite && edrGain > 1.001) ? min(edrGain, 16.0) : 1.0
        var committedSnapshot: MTLTexture? = nil
        var signaledEventValue: UInt64 = 0
        var asyncCompletionArmed = false

        if writeSlot >= 0 {
            var dstTex = existingSlotTex
            if dstTex == nil || dstTex!.width != w || dstTex!.height != h || dstTex!.pixelFormat != fmt {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: fmt,
                    width: w,
                    height: h,
                    mipmapped: false
                )
                desc.usage = [.shaderRead]
                desc.storageMode = .private
                dstTex = device.makeTexture(descriptor: desc)
            }
            if let dstTex,
               let cmdBuf = snapshotCommandQueue.makeCommandBuffer(),
               let blit = cmdBuf.makeBlitCommandEncoder()
            {
                blit.copy(
                    from: texture,
                    sourceSlice: 0,
                    sourceLevel: 0,
                    sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                    sourceSize: MTLSize(width: w, height: h, depth: 1),
                    to: dstTex,
                    destinationSlice: 0,
                    destinationLevel: 0,
                    destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
                )
                blit.endEncoding()

                let slotIndex = writeSlot
                let completionCB = onCompleted
                let prof = frameProfiler
                let blitStartNs = (prof?.isEnabled == true) ? FrameProfiler.nowNs() : 0
                cmdBuf.addCompletedHandler { [weak self] cb in
                    if let prof, prof.isEnabled {
                        let doneNs = FrameProfiler.nowNs()
                        if blitStartNs > 0 && doneNs >= blitStartNs {
                            prof.recordStage("snapshotBlitTotal", ms: Double(doneNs - blitStartNs) / 1_000_000.0)
                        }
                        if cb.gpuEndTime > cb.gpuStartTime && cb.gpuStartTime > 0 {
                            prof.recordStage("snapshotBlitGpu", ms: (cb.gpuEndTime - cb.gpuStartTime) * 1000.0)
                        }
                    }
                    self?.releaseSnapshotSlot(slotIndex)
                    completionCB?()
                }
                asyncCompletionArmed = true

                snapshotEncodeLock.lock()
                if let ev = snapshotEvent {
                    nextSnapshotEventValue += 1
                    signaledEventValue = nextSnapshotEventValue
                    cmdBuf.encodeSignalEvent(ev, value: signaledEventValue)
                }
                cmdBuf.commit()
                snapshotEncodeLock.unlock()

                if let prof, prof.isEnabled, blitStartNs > 0 {
                    let encDoneNs = FrameProfiler.nowNs()
                    if encDoneNs >= blitStartNs {
                        prof.recordStage("snapshotBlitEncode", ms: Double(encDoneNs - blitStartNs) / 1_000_000.0)
                    }
                }

                if completionCB == nil {
                    cmdBuf.waitUntilCompleted()
                    if cmdBuf.status == .completed {
                        committedSnapshot = dstTex
                    }
                } else {
                    committedSnapshot = dstTex
                }
            }
        }

        lock.lock()
        let sizeChanged = (frameWidth != effW || frameHeight != effH)
        if writeSlot >= 0 {
            if !asyncCompletionArmed && snapshotInUse[writeSlot] > 0 {
                snapshotInUse[writeSlot] -= 1
            }
            if let snap = committedSnapshot {
                snapshotSlots[writeSlot] = SnapshotSlot(
                    texture: snap,
                    logicalWidth: effW,
                    logicalHeight: effH,
                    forceOpaqueAlpha: forceOpaqueAlpha,
                    edrGain: clampedGain,
                    colorSpace: colorSpace,
                    submittedAtNs: submittedAtNs,
                    eventValue: signaledEventValue
                )
                latestSnapshotSlot = writeSlot
                activeTexture = snap
                ownsActiveTexture = true
            } else {
                latestSnapshotSlot = -1
                activeTexture = texture
                ownsActiveTexture = false
            }
        } else {
            latestSnapshotSlot = -1
            activeTexture = texture
            ownsActiveTexture = false
        }
        pendingCPUFrame = nil
        activeTextureFormat = fmt
        frameWidth = effW
        frameHeight = effH
        self.forceOpaqueAlpha = forceOpaqueAlpha
        self.activeEDRGain = clampedGain
        self.activeColorSpace = colorSpace
        pendingSubmittedAtNs = submittedAtNs
        hasNewContent = true
        hasNewFrameContent = true
        let sizeCB = sizeChanged ? onFrameSizeChanged : nil
        lock.unlock()

        if !asyncCompletionArmed {
            onCompleted?()
        }
        sizeCB?(effW, effH)
    }

    /// Thread-safe CPU framebuffer submission; texture upload runs on the dedicated render thread.
    func submitCPUFrame(_ frame: DisplayFrame, submittedAtNs: UInt64 = FrameProfiler.nowNs()) {
        guard frame.width > 0, frame.height > 0 else { return }
        let effW = frame.logicalWidth > 0 ? frame.logicalWidth : frame.width
        let effH = frame.logicalHeight > 0 ? frame.logicalHeight : frame.height
        let clampedGain = (frame.edrGain.isFinite && frame.edrGain > 1.001) ? min(frame.edrGain, 16.0) : 1.0
        lock.lock()
        let sizeChanged = (frameWidth != effW || frameHeight != effH)
        latestSnapshotSlot = -1
        if !ownsActiveTexture {
            activeTexture = nil
            ownsActiveTexture = true
        }
        pendingCPUFrame = frame
        frameWidth = effW
        frameHeight = effH
        activeEDRGain = clampedGain
        activeColorSpace = frame.colorSpace
        pendingSubmittedAtNs = submittedAtNs
        hasNewContent = true
        hasNewFrameContent = true
        let sizeCB = sizeChanged ? onFrameSizeChanged : nil
        lock.unlock()
        sizeCB?(effW, effH)
    }

    /// Thread-safe hardware cursor overlay update callable directly from AF_VSOCK threads.
    /// Triggers an immediate 120 Hz `CAMetalDisplayLink` re-composite using the exact
    /// authoritative HarmonyOS cursor coordinates so the cursor stays locked to HarmonyOS
    /// system hover/magnetic/glass effects.
    func submitCursor(_ update: DisplayCursorUpdate) {
        lock.lock()
        cursorVisible = update.isVisible
        cursorX = update.x
        cursorY = update.y
        if update.width > 0 && update.height > 0 {
            cursorWidth = Int(update.width)
            cursorHeight = Int(update.height)
        }
        if update.hasPixels {
            cursorPremultiplied = update.isPremultiplied
            pendingCursorUpload = PendingCursorUpload(
                width: Int(update.width),
                height: Int(update.height),
                stride: Int(update.stride),
                format: update.format,
                pixels: update.pixels
            )
        }
        if activeTexture != nil || pendingCPUFrame != nil {
            hasNewContent = true
        }
        lock.unlock()
    }

    // MARK: - CAMetalDisplayLinkDelegate (Runs on Dedicated Render Thread)

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let nowSec = CACurrentMediaTime()
        let vsyncNs = UInt64(max(0.0, update.targetPresentationTimestamp) * 1_000_000_000.0)
        dispatchGuestVsyncWithPhaseLead(nowSec: nowSec, currentPresentationNs: vsyncNs)

        lock.lock()
        let shouldDraw = hasNewContent
        let didReceiveNewFrame = hasNewFrameContent
        let cpuFrame = pendingCPUFrame
        var pinnedSlot = -1
        var texture: MTLTexture?
        var logicalW: Int = frameWidth
        var logicalH: Int = frameHeight
        var opaque = forceOpaqueAlpha
        var edrGain = activeEDRGain
        var colorSpace = activeColorSpace
        var submittedAtNs = pendingSubmittedAtNs
        var waitEventValue: UInt64 = 0
        if shouldDraw && cpuFrame == nil && latestSnapshotSlot >= 0 && latestSnapshotSlot < Self.snapshotRingSize,
           let slot = snapshotSlots[latestSnapshotSlot]
        {
            pinnedSlot = latestSnapshotSlot
            snapshotInUse[pinnedSlot] += 1
            texture = slot.texture
            logicalW = slot.logicalWidth
            logicalH = slot.logicalHeight
            opaque = slot.forceOpaqueAlpha
            edrGain = slot.edrGain
            colorSpace = slot.colorSpace
            submittedAtNs = slot.submittedAtNs
            waitEventValue = slot.eventValue
        } else {
            texture = activeTexture
            if let frame = cpuFrame {
                logicalW = frame.logicalWidth
                logicalH = frame.logicalHeight
            }
        }
        var ownsTex = ownsActiveTexture
        var texFormat = activeTextureFormat
        let headroom = maxEDRHeadroom
        let sdrNits = sdrWhiteNits
        let bounds = viewBounds
        let drawSize = drawablePixelSize
        let drawCursorVisible = cursorVisible
        let drawCursorX = cursorX
        let drawCursorY = cursorY
        let drawCursorW = cursorWidth
        let drawCursorH = cursorHeight
        let drawCursorPremul = cursorPremultiplied
        let cursorUpload = pendingCursorUpload
        if shouldDraw {
            hasNewContent = false
            hasNewFrameContent = false
            pendingCPUFrame = nil
            pendingCursorUpload = nil
        }
        lock.unlock()

        guard shouldDraw else {
            if pinnedSlot >= 0 { releaseSnapshotSlot(pinnedSlot) }
            return
        }

        // Upload pending CPU framebuffer on the render thread if present.
        if let frame = cpuFrame {
            let targetFmt: MTLPixelFormat
            let uploadData: Data
            let uploadStride: Int
            switch frame.format {
            case .rgba8888:
                targetFmt = .rgba8Unorm
                uploadData = frame.pixels
                uploadStride = frame.stride
                opaque = (frame.flags & DisplayWireProtocol.frameFlagOpaque) != 0
            case .rgbx8888:
                targetFmt = .rgba8Unorm
                uploadData = frame.pixels
                uploadStride = frame.stride
                opaque = true
            case .bgra8888:
                targetFmt = .bgra8Unorm
                uploadData = frame.pixels
                uploadStride = frame.stride
                opaque = (frame.flags & DisplayWireProtocol.frameFlagOpaque) != 0
            case .bgrx8888:
                targetFmt = .bgra8Unorm
                uploadData = frame.pixels
                uploadStride = frame.stride
                opaque = true
            case .rgba1010102:
                targetFmt = .rgb10a2Unorm
                uploadData = frame.pixels
                uploadStride = frame.stride
                opaque = (frame.flags & DisplayWireProtocol.frameFlagOpaque) != 0
            case .rgba16Float:
                targetFmt = .rgba16Float
                uploadData = frame.pixels
                uploadStride = frame.stride
                opaque = (frame.flags & DisplayWireProtocol.frameFlagOpaque) != 0
            case .rgb565:
                targetFmt = .rgba8Unorm
                uploadData = frame.toTightRGBA8888()
                uploadStride = frame.width * 4
                opaque = true
            }

            if texture == nil
                || !ownsTex
                || texture?.storageMode != .shared
                || texture?.width != frame.width
                || texture?.height != frame.height
                || texFormat != targetFmt
            {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: targetFmt,
                    width: frame.width,
                    height: frame.height,
                    mipmapped: false
                )
                desc.usage = [.shaderRead]
                desc.storageMode = .shared
                if let newTex = device.makeTexture(descriptor: desc) {
                    texture = newTex
                    ownsTex = true
                    texFormat = targetFmt
                    lock.lock()
                    if pendingCPUFrame == nil && latestSnapshotSlot < 0 && (activeTexture == nil || ownsActiveTexture) {
                        activeTexture = newTex
                        ownsActiveTexture = true
                        activeTextureFormat = targetFmt
                        forceOpaqueAlpha = opaque
                    }
                    lock.unlock()
                }
            }

            if let uploadTex = texture {
                let region = MTLRegionMake2D(0, 0, frame.width, frame.height)
                uploadData.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    uploadTex.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: uploadStride)
                }
            }
        }

        if let upload = cursorUpload, upload.width > 0, upload.height > 0 {
            let targetCursorFmt: MTLPixelFormat
            let uploadBytes: Data
            let uploadStride: Int
            switch upload.format {
            case .bgra8888, .bgrx8888:
                targetCursorFmt = .bgra8Unorm
                uploadBytes = upload.pixels
                uploadStride = upload.stride
            case .rgba8888, .rgbx8888:
                targetCursorFmt = .rgba8Unorm
                uploadBytes = upload.pixels
                uploadStride = upload.stride
            default:
                targetCursorFmt = .rgba8Unorm
                let tmpFrame = DisplayFrame(
                    seq: 0,
                    width: upload.width,
                    height: upload.height,
                    stride: upload.stride,
                    format: upload.format,
                    pixels: upload.pixels
                )
                uploadBytes = tmpFrame.toTightRGBA8888()
                uploadStride = upload.width * 4
            }

            let nextSlot = (activeCursorTextureSlot + 1) & 1
            if cursorTextures[nextSlot] == nil
                || cursorTextures[nextSlot]?.width != upload.width
                || cursorTextures[nextSlot]?.height != upload.height
                || cursorTextureFormats[nextSlot] != targetCursorFmt
            {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: targetCursorFmt,
                    width: upload.width,
                    height: upload.height,
                    mipmapped: false
                )
                desc.usage = [.shaderRead]
                desc.storageMode = .shared
                if let newCursorTex = device.makeTexture(descriptor: desc) {
                    cursorTextures[nextSlot] = newCursorTex
                    cursorTextureFormats[nextSlot] = targetCursorFmt
                }
            }
            if let cTex = cursorTextures[nextSlot] {
                let region = MTLRegionMake2D(0, 0, upload.width, upload.height)
                uploadBytes.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    cTex.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: uploadStride)
                }
                activeCursorTextureSlot = nextSlot
            }
        }

        guard let drawTexture = texture else {
            if pinnedSlot >= 0 { releaseSnapshotSlot(pinnedSlot) }
            return
        }

        if didReceiveNewFrame, let profiler = frameProfiler {
            let nowNs = FrameProfiler.nowNs()
            profiler.recordFrame(atNs: nowNs)
            if submittedAtNs > 0 && nowNs >= submittedAtNs {
                profiler.recordPresentDelay(ms: Double(nowNs - submittedAtNs) / 1_000_000.0)
            }
        }

        let renderStartNs = (frameProfiler?.isEnabled == true) ? FrameProfiler.nowNs() : 0
        let drawable = update.drawable
        let dstTex = drawable.texture
        let dstW = Double(dstTex.width)
        let dstH = Double(dstTex.height)
        guard dstW > 0, dstH > 0, let cmdBuf = commandQueue.makeCommandBuffer() else {
            if pinnedSlot >= 0 { releaseSnapshotSlot(pinnedSlot) }
            return
        }

        if waitEventValue > 0, let ev = snapshotEvent {
            cmdBuf.encodeWaitForEvent(ev, value: waitEventValue)
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dstTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else {
            if pinnedSlot >= 0 { releaseSnapshotSlot(pinnedSlot) }
            return
        }

        let logicalBounds = (bounds.width > 0 && bounds.height > 0)
            ? bounds
            : CGRect(x: 0, y: 0, width: max(1.0, drawSize.width), height: max(1.0, drawSize.height))
        let contentW = logicalW > 0 ? logicalW : drawTexture.width
        let contentH = logicalH > 0 ? logicalH : drawTexture.height
        let contentRect = DisplayMetalView.aspectFitRect(
            contentSize: CGSize(width: contentW, height: contentH),
            in: logicalBounds
        )
        let scaleX = dstW / Double(logicalBounds.width)
        let scaleY = dstH / Double(logicalBounds.height)
        let vpX = Double(contentRect.minX) * scaleX
        let vpW = max(1.0, Double(contentRect.width) * scaleX)
        let vpH = max(1.0, Double(contentRect.height) * scaleY)
        let vpY = Double(logicalBounds.height - contentRect.maxY) * scaleY
        encoder.setViewport(MTLViewport(
            originX: vpX,
            originY: vpY,
            width: vpW,
            height: vpH,
            znear: 0.0,
            zfar: 1.0
        ))

        let dstIsFloat = (dstTex.pixelFormat == .rgba16Float)
        encoder.setRenderPipelineState(dstIsFloat ? pipelineStateEDR : pipelineStateSDR)
        encoder.setFragmentTexture(drawTexture, index: 0)
        encoder.setFragmentSamplerState(samplerState, index: 0)
        var uniforms = FragmentUniforms(
            forceOpaqueAlpha: opaque ? 1 : 0,
            outputLinearEDR: dstIsFloat ? 1 : 0,
            inputIsLinear: drawTexture.pixelFormat == .rgba16Float ? 1 : 0,
            colorSpace: colorSpace.rawValue,
            edrGain: edrGain,
            maxEDRHeadroom: dstIsFloat ? headroom : 1.0,
            sdrWhiteNits: sdrNits
        )
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<FragmentUniforms>.size, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        if drawCursorVisible,
           let cTex = cursorTextures[activeCursorTextureSlot],
           drawCursorW > 0, drawCursorH > 0,
           contentW > 0, contentH > 0
        {
            let fbW = Float(contentW)
            let fbH = Float(contentH)
            var vUniforms = CursorVertexUniforms(
                originNorm: SIMD2<Float>(Float(drawCursorX) / fbW, Float(drawCursorY) / fbH),
                sizeNorm: SIMD2<Float>(Float(drawCursorW) / fbW, Float(drawCursorH) / fbH)
            )
            var fUniforms = CursorFragmentUniforms(
                outputLinearEDR: dstIsFloat ? 1 : 0,
                premultiplied: drawCursorPremul ? 1 : 0
            )
            encoder.setRenderPipelineState(dstIsFloat ? cursorPipelineStateEDR : cursorPipelineStateSDR)
            encoder.setVertexBytes(&vUniforms, length: MemoryLayout<CursorVertexUniforms>.size, index: 0)
            encoder.setFragmentTexture(cTex, index: 0)
            encoder.setFragmentSamplerState(samplerState, index: 0)
            encoder.setFragmentBytes(&fUniforms, length: MemoryLayout<CursorFragmentUniforms>.size, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        encoder.endEncoding()

        let prof = frameProfiler
        if pinnedSlot >= 0 || prof?.isEnabled == true {
            let slotToRelease = pinnedSlot
            cmdBuf.addCompletedHandler { [weak self] cb in
                if let prof, prof.isEnabled, cb.gpuEndTime > cb.gpuStartTime && cb.gpuStartTime > 0 {
                    prof.recordStage("displayRenderGpu", ms: (cb.gpuEndTime - cb.gpuStartTime) * 1000.0)
                }
                if slotToRelease >= 0 {
                    self?.releaseSnapshotSlot(slotToRelease)
                }
            }
        }
        cmdBuf.present(drawable)
        cmdBuf.commit()
        if let prof, prof.isEnabled, renderStartNs > 0 {
            let renderEndNs = FrameProfiler.nowNs()
            if renderEndNs >= renderStartNs {
                prof.recordStage("displayRenderEncode", ms: Double(renderEndNs - renderStartNs) / 1_000_000.0)
            }
        }
    }

    private func dispatchGuestVsyncWithPhaseLead(nowSec: CFTimeInterval, currentPresentationNs: UInt64) {
        lock.lock()
        if lastDisplayLinkCallbackSec > 0 {
            let dt = nowSec - lastDisplayLinkCallbackSec
            if dt >= 0.004 && dt <= 0.025 {
                let blended = estimatedDisplayPeriodSec * 0.8 + dt * 0.2
                estimatedDisplayPeriodSec = min(max(blended, 1.0 / 125.0), 1.0 / 55.0)
            }
        }
        lastDisplayLinkCallbackSec = nowSec
        let periodSec = estimatedDisplayPeriodSec
        let leadMs = _vsyncPhaseLeadMs
        let cb = onVsyncTick
        let stopped = isStopped
        let prevTimer = vsyncLeadTimer
        vsyncLeadTimer = nil
        lock.unlock()

        prevTimer?.cancel()
        guard !stopped, let cb else { return }

        let delaySec = VsyncPhaseScheduler.computeScheduleDelaySeconds(periodSeconds: periodSec, phaseLeadMs: leadMs)
        if delaySec <= 0.0 {
            cb(currentPresentationNs)
            return
        }

        let nextVsyncNs = currentPresentationNs &+ UInt64((periodSec * 1_000_000_000.0).rounded())
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: vsyncLeadQueue)
        timer.schedule(
            deadline: .now() + .nanoseconds(Int((delaySec * 1_000_000_000.0).rounded())),
            repeating: .never,
            leeway: .microseconds(200)
        )
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillActive = !self.isStopped
            if self.vsyncLeadTimer === timer {
                self.vsyncLeadTimer = nil
            }
            self.lock.unlock()
            timer.cancel()
            if stillActive {
                cb(nextVsyncNs)
            }
        }

        lock.lock()
        if !isStopped {
            vsyncLeadTimer = timer
            lock.unlock()
            timer.resume()
        } else {
            lock.unlock()
            timer.cancel()
        }
    }
}

/// Persists and clamps the Display window's outer macOS `NSWindow.frame` when the user enables
/// "Remember Last VM Window State" in Settings.
public enum DisplayWindowFrameStore {
    public static let defaultUserDefaultsKey = "org.macmony.app.displayWindowFrame.v1"

    public static func save(
        _ frame: CGRect,
        to defaults: UserDefaults = .standard,
        key: String = defaultUserDefaultsKey
    ) {
        guard frame.origin.x.isFinite, frame.origin.y.isFinite,
              frame.size.width.isFinite, frame.size.height.isFinite,
              frame.size.width >= 640.0, frame.size.height >= 400.0
        else { return }
        let encoded: [Double] = [
            Double(frame.origin.x),
            Double(frame.origin.y),
            Double(frame.size.width),
            Double(frame.size.height),
        ]
        defaults.set(encoded, forKey: key)
    }

    public static func load(
        from defaults: UserDefaults = .standard,
        key: String = defaultUserDefaultsKey
    ) -> CGRect? {
        guard let arr = defaults.array(forKey: key) as? [NSNumber], arr.count == 4 else {
            return nil
        }
        let rect = CGRect(
            x: arr[0].doubleValue,
            y: arr[1].doubleValue,
            width: arr[2].doubleValue,
            height: arr[3].doubleValue
        )
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width >= 640.0, rect.size.height >= 400.0
        else { return nil }
        return rect
    }

    public static func clear(
        from defaults: UserDefaults = .standard,
        key: String = defaultUserDefaultsKey
    ) {
        defaults.removeObject(forKey: key)
    }

    /// Clamps a persisted window frame onto a connected display's visible frame so disconnecting an
    /// external monitor never leaves the VM window off-screen.
    public static func clampedFrame(
        _ saved: CGRect,
        visibleScreens: [CGRect],
        fallbackScreen: CGRect
    ) -> CGRect {
        let targetScreen = visibleScreens.first(where: { $0.intersects(saved) }) ?? fallbackScreen
        let minW: CGFloat = 800.0
        let minH: CGFloat = 500.0
        let w = min(max(minW, saved.width.rounded()), max(minW, targetScreen.width))
        let h = min(max(minH, saved.height.rounded()), max(minH, targetScreen.height))
        let maxX = max(targetScreen.minX, targetScreen.maxX - w)
        let maxY = max(targetScreen.minY, targetScreen.maxY - h)
        let x = min(max(saved.origin.x.rounded(), targetScreen.minX), maxX)
        let y = min(max(saved.origin.y.rounded(), targetScreen.minY), maxY)
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

/// Metal-backed `NSView` presenting guest framebuffers via off-main-thread `CAMetalDisplayLink`
/// with aspect-fit letterboxing/pillarboxing, exact PC pointer projection, fullscreen focus
/// preservation, chrome-aware sizing, and direct evdev input.
@MainActor
public final class DisplayMetalView: NSView {
    private let metalLayer: CAMetalLayer
    private let renderer: MetalDisplayRenderer
    private var bootGeometry: DisplayGeometry
    private var guestGeometry: DisplayGeometry
    private var nextTrackingID: Int32 = 1
    private var pressedMouseButtons: Set<UInt16> = []
    private var lastPointerLocation: (x: Int32, y: Int32) = (0, 0)
    private var hasLastPointerLocation: Bool = false
    private var isHostCursorHidden: Bool = false
    private var lastHostCursorEnforceNs: UInt64 = 0
    private var pressedKeys: Set<UInt16> = []

    // Indirect Mac trackpad multi-touch state (forwarded to MINPUT_DEV_TOUCHPAD = event4)
    private var touchpadRouter = IndirectTouchpadRouter()
    private var scrollFilter = TrackpadScrollFilter()

    private var trackingArea: NSTrackingArea?
    private let observerBag = WindowObserverBag()
    private var windowDelegateProxy: DisplayWindowDelegateProxy?
    private weak var attachedWindow: NSWindow?
    private var inFullscreenTransition = false
    private var isWindowInLiveResize = false
    private var resizeDebounceWorkItem: DispatchWorkItem?
    private var lastRequestedResize: (UInt32, UInt32, UInt32)?
    private var lastResizeSentAt: Date = .distantPast
    private var suppressAutoResizeUntil: Date = .distantPast
    private var desiredInitialContentSize: NSSize?
    private var restoredWindowFrame: CGRect?
    private var preFullScreenWindowFrame: CGRect?
    private var appliedInitialWindowSize = false

    /// Underlying Metal device used by the off-main-thread display renderer.
    public var device: MTLDevice? { renderer.device }

    /// Transparent 1×1 host cursor used over the active guest display canvas so macOS WindowServer
    /// atomically hides the host pointer inside `contentRect` without fragile global `NSCursor.hide()`
    /// refcount desyncs against SwiftUI toolbars or tracking-area updates.
    private static let invisibleCursor: NSCursor = {
        let img = NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }
        return NSCursor(image: img, hotSpot: .zero)
    }()

    /// Preferred ProMotion display refresh rate (60–120 Hz).
    public var preferredFramesPerSecond: Int = 120 {
        didSet {
            guard oldValue != preferredFramesPerSecond else { return }
            renderer.setPreferredFramesPerSecond(preferredFramesPerSecond)
        }
    }

    /// Optional frame profiler recording off-main-thread presentation intervals and queue delay.
    public var frameProfiler: FrameProfiler? {
        get { renderer.frameProfiler }
        set { renderer.frameProfiler = newValue }
    }

    /// Called on every `CAMetalDisplayLink` vsync tick (off-main-thread) for synchronized guest VSYNC pacing.
    public var onDisplayLinkVsync: (@Sendable (UInt64) -> Void)? {
        get { renderer.onVsyncTick }
        set { renderer.onVsyncTick = newValue }
    }

    /// Guest VSync phase lead in milliseconds before the next `CAMetalDisplayLink` frame (default `5.0 ms`; `0` disables phase lead).
    public var vsyncPhaseLeadMs: Double {
        get { renderer.vsyncPhaseLeadMs }
        set { renderer.vsyncPhaseLeadMs = newValue }
    }

    /// Called when the hosting `NSWindow` is requested to close (e.g. red close button or `⌘W`).
    /// Return `false` to abort closing (such as when confirming shutdown of a running VM).
    /// When `nil`, closing proceeds normally (forwarding to any underlying window delegate).
    public var onWindowShouldClose: (@MainActor () -> Bool)?

    /// Called when the hosting `NSWindow` is about to close (e.g. user clicked the red close button).
    public var onWindowWillClose: (@MainActor () -> Void)?

    /// Called whenever the Display window enters or exits native macOS Space Full Screen.
    public var onFullScreenStateChanged: (@MainActor (Bool) -> Void)?

    /// Called with the non-fullscreen `NSWindow.frame` whenever `rememberWindowState` is enabled
    /// and the user moves, resizes, enters fullscreen from, or closes the Display window.
    public var onWindowFramePersistRequested: (@MainActor (CGRect) -> Void)?

    /// Whether the hosting Display window is currently in native macOS Space Full Screen.
    public private(set) var isFullScreen: Bool = false

    /// Minimum interval between consecutive `MDISP_RESIZE` requests during live drags so
    /// HarmonyOS `render_service` never receives overlapping display hotplug cycles.
    public var minimumResizeCooldownSeconds: TimeInterval = 0.8

    /// When `true` (default), automatically adapts the guest HarmonyOS resolution via `MDISP_RESIZE`
    /// in real time when the Display window is resized or enters/exits native macOS Full Screen.
    public var autoResizeGuestDisplay: Bool = true

    /// When `true` (default), maps core Mac editing shortcuts (`⌘C/V/X/A/Z/⌘⇧Z/S/F`) to Linux
    /// `Ctrl+...` evdev key chords when this view is first responder, without intercepting system,
    /// window, or VM shortcuts (`⌘Q`, `⌘W`, `⌘,`, `⌘H`, `⌘M`, `⌘R`, `⌘.`, `⌘⇧D`, `⌘⇧I`, `⌘⌃F`, `⌘⌥P`).
    public var mapMacEditShortcuts: Bool = true

    /// When `false` (default), disables macOS window restoration (`isRestorable = false`) and opens
    /// the Display window at macOS default placement sized to the configured Settings resolution.
    public var rememberWindowState: Bool = false {
        didSet {
            window?.isRestorable = rememberWindowState
        }
    }

    /// Controls Retina HiDPI backing-scale pixel sizing and DPI reported during dynamic resize.
    public var enableRetinaHiDPI: Bool = false

    /// Controls Extended Dynamic Range (EDR/HDR) `.rgba16Float` presentation on the backing `CAMetalLayer`.
    public var enableEDR: Bool = true {
        didSet {
            guard oldValue != enableEDR else { return }
            renderer.applyLayerEDRConfiguration(enableEDR)
            refreshHostDisplayCapabilities()
        }
    }

    /// Most recent live macOS physical screen & EDR capabilities captured for this view's screen.
    public private(set) var currentDisplayCapabilities: DisplayCapabilities = DisplayCapabilities()

    /// Backing `CAMetalLayer` pixel format (`.rgba16Float` when EDR is enabled, `.bgra8Unorm` in SDR).
    public var backingPixelFormat: MTLPixelFormat { metalLayer.pixelFormat }

    /// Optional override for the guest input coordinate space.
    public var inputCoordinateRangeOverride: (width: Int, height: Int)? = nil

    public var onInputPackets: (@Sendable ([InputPacket]) -> Void)?
    public var onCommitText: (@Sendable (String) -> Void)?
    public var onDisplayResizeRequested: (@Sendable (DisplayGeometry) -> Void)?
    public var onDisplayCapabilitiesChanged: (@Sendable (DisplayCapabilities) -> Void)?

    public init(frameRect: NSRect, geometry: DisplayGeometry = DisplayGeometry()) throws {
        let layer = CAMetalLayer()
        let initialHz = max(60, Int(geometry.refreshHz))
        let displayRenderer = try MetalDisplayRenderer(metalLayer: layer, initialRefreshHz: initialHz, enableEDR: true)

        self.metalLayer = layer
        self.renderer = displayRenderer
        self.bootGeometry = geometry
        self.guestGeometry = geometry
        self.preferredFramesPerSecond = initialHz

        super.init(frame: frameRect)

        self.wantsLayer = true
        self.layer = layer
        self.layerContentsRedrawPolicy = .duringViewResize
        self.allowedTouchTypes = [.indirect]
        self.wantsRestingTouches = false
        displayRenderer.onFrameSizeChanged = { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.window?.invalidateCursorRects(for: self)
                self.syncHostCursorForCurrentMouseLocation()
            }
        }
        updateDrawableGeometry()
        refreshHostDisplayCapabilities()
        renderer.start()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        renderer.stop()
    }

    /// Explicitly stops the off-main-thread `CAMetalDisplayLink` render thread.
    public func stopDisplayLink() {
        renderer.stop()
    }

    /// Updates the boot geometry reported by guest `MDISP_HELLO`.
    public func setBootGeometry(_ geometry: DisplayGeometry) {
        guard geometry.width > 0, geometry.height > 0 else { return }
        bootGeometry = geometry
        guestGeometry = geometry
        lastRequestedResize = (geometry.width, geometry.height, geometry.dpi)
        if autoResizeGuestDisplay && appliedInitialWindowSize {
            scheduleAutoResizeIfNeeded(delaySeconds: 0.2, bypassCooldown: true, allowDuringLiveResize: false)
        }
    }

    // MARK: - Off-Main-Thread Frame Submission

    /// Thread-safe zero-copy Metal texture submission callable directly from AF_VSOCK threads
    /// with zero main-thread hops. Snapshots into a host-private GPU ring; when `onSnapshotCompleted`
    /// is provided, runs asynchronously with GPU-timeline `MTLEvent` sync and invokes the callback
    /// once the blit completes so `MDISP_DONE` never stalls the AF_VSOCK reader thread.
    nonisolated public func submitTexture(
        _ texture: MTLTexture,
        logicalWidth: Int? = nil,
        logicalHeight: Int? = nil,
        forceOpaqueAlpha: Bool = false,
        edrGain: Float = 1.0,
        colorSpace: DisplayColorSpace = .sRGB,
        submittedAtNs: UInt64 = FrameProfiler.nowNs(),
        onSnapshotCompleted: (@Sendable () -> Void)? = nil
    ) {
        renderer.submitTexture(
            texture,
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight,
            forceOpaqueAlpha: forceOpaqueAlpha,
            edrGain: edrGain,
            colorSpace: colorSpace,
            submittedAtNs: submittedAtNs,
            onCompleted: onSnapshotCompleted
        )
    }

    /// Thread-safe CPU framebuffer submission callable from any thread.
    nonisolated public func submitCPUFrame(
        _ frame: DisplayFrame,
        submittedAtNs: UInt64 = FrameProfiler.nowNs()
    ) {
        renderer.submitCPUFrame(frame, submittedAtNs: submittedAtNs)
    }

    /// Thread-safe hardware cursor overlay submission (`MDISP_CURSOR = 14`) callable directly from
    /// AF_VSOCK threads for 120 Hz cursor compositing independent of guest full-screen redraws.
    nonisolated public func submitCursor(_ update: DisplayCursorUpdate) {
        renderer.submitCursor(update)
    }

    /// Main-actor convenience wrapper submitting a CPU `DisplayFrame` to the off-main-thread renderer.
    public func present(_ frame: DisplayFrame) {
        renderer.submitCPUFrame(frame)
    }

    /// Current logical guest frame dimensions `(width, height)` used for aspect-fit & pointer mapping.
    public var currentFrameDimensions: (width: Int, height: Int) {
        renderer.currentFrameDimensions
    }

    /// Main-actor convenience wrapper submitting an externally owned zero-copy `MTLTexture`.
    public func present(
        texture: MTLTexture,
        logicalWidth: Int? = nil,
        logicalHeight: Int? = nil,
        forceOpaqueAlpha: Bool = false,
        edrGain: Float = 1.0,
        colorSpace: DisplayColorSpace = .sRGB
    ) {
        renderer.submitTexture(
            texture,
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight,
            forceOpaqueAlpha: forceOpaqueAlpha,
            edrGain: edrGain,
            colorSpace: colorSpace
        )
    }

    // MARK: - Layer & Window Geometry

    public override func makeBackingLayer() -> CALayer {
        metalLayer
    }

    public override func layout() {
        super.layout()
        updateDrawableGeometry()
        syncHostCursorForCurrentMouseLocation()
        if isWindowInLiveResize || inLiveResize {
            scheduleAutoResizeIfNeeded(delaySeconds: 0.35, bypassCooldown: false, allowDuringLiveResize: true)
        } else {
            scheduleAutoResizeIfNeeded(delaySeconds: 0.25, bypassCooldown: false, allowDuringLiveResize: false)
        }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableGeometry()
        refreshHostDisplayCapabilities()
        scheduleAutoResizeIfNeeded(delaySeconds: 0.2, bypassCooldown: true, allowDuringLiveResize: false)
    }

    /// Captures live macOS screen & EDR headroom parameters and notifies the guest composer if changed.
    @discardableResult
    public func refreshHostDisplayCapabilities() -> DisplayCapabilities {
        let caps = DisplayCapabilities.capture(from: window?.screen ?? NSScreen.main, enableEDR: enableEDR)
        let changed = (caps != currentDisplayCapabilities)
        currentDisplayCapabilities = caps
        renderer.updateDisplayCapabilities(caps)
        if changed {
            onDisplayCapabilitiesChanged?(caps)
        }
        return caps
    }

    private func updateDrawableGeometry() {
        let scale = max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        metalLayer.contentsScale = scale
        let pxW = max(1.0, (bounds.width * scale).rounded())
        let pxH = max(1.0, (bounds.height * scale).rounded())
        if metalLayer.drawableSize.width != pxW || metalLayer.drawableSize.height != pxH {
            metalLayer.drawableSize = CGSize(width: pxW, height: pxH)
        }
        renderer.updateViewportGeometry(bounds: bounds, backingScale: scale)
    }

    // MARK: - Responder & Fullscreen Lifecycle

    public override var acceptsFirstResponder: Bool { true }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Requests that the hosting window size its content area to `logicalSize` (clamped proportionally
    /// to the active screen's `visibleFrame`) once attached, suppressing unsolicited early `MDISP_RESIZE`.
    public func configureInitialWindowContentSize(_ logicalSize: NSSize) {
        desiredInitialContentSize = logicalSize
        restoredWindowFrame = nil
        appliedInitialWindowSize = false
        suppressAutoResizeUntil = Date().addingTimeInterval(1.5)
        applyInitialWindowSizeIfNeeded()
    }

    /// Configures a persisted outer `NSWindow.frame` to restore when `rememberWindowState` is enabled.
    /// Falls back cleanly to `fallbackLogicalSize` when `frame` is `nil`.
    public func configureRestoredWindowFrame(_ frame: CGRect?, fallbackLogicalSize: NSSize) {
        desiredInitialContentSize = fallbackLogicalSize
        restoredWindowFrame = frame
        appliedInitialWindowSize = false
        suppressAutoResizeUntil = Date().addingTimeInterval(frame == nil ? 1.5 : 0.3)
        applyInitialWindowSizeIfNeeded()
    }

    /// Toggles genuine native macOS Space Full Screen on the hosting Display window.
    public func toggleFullScreen() {
        guard let win = window else { return }
        configureNativeFullScreenBehavior(on: win)
        installWindowDelegateProxyIfNeeded(on: win)
        win.toggleFullScreen(nil)
    }

    /// Returns the macOS Space Full Screen presentation options ensuring edge-to-edge vertical space
    /// by auto-hiding the menu bar, Dock, and window toolbar (revealing natively on top/bottom edge hover).
    nonisolated public static func fullScreenPresentationOptions(
        for proposed: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        var options = proposed
        options.remove(.hideMenuBar)
        options.remove(.hideDock)
        options.insert([.fullScreen, .autoHideDock, .autoHideMenuBar, .autoHideToolbar])
        return options
    }

    internal func installWindowDelegateProxyIfNeeded(on targetWindow: NSWindow? = nil) {
        guard let win = targetWindow ?? window else { return }
        if let existingProxy = windowDelegateProxy, win.delegate === existingProxy {
            attachedWindow = win
            return
        }
        let currentDelegate = win.delegate
        let underlying: (any NSWindowDelegate)?
        if let otherProxy = currentDelegate as? DisplayWindowDelegateProxy {
            underlying = otherProxy.forwardedDelegate
        } else {
            underlying = currentDelegate
        }
        let proxy = DisplayWindowDelegateProxy(metalView: self, forwardedDelegate: underlying)
        windowDelegateProxy = proxy
        attachedWindow = win
        win.delegate = proxy
    }

    private func detachWindowDelegateProxy() {
        if let prevWin = attachedWindow,
           let proxy = windowDelegateProxy,
           prevWin.delegate === proxy
        {
            prevWin.delegate = proxy.forwardedDelegate
        }
        windowDelegateProxy = nil
        attachedWindow = nil
    }

    internal func evaluateWindowShouldClose() -> Bool {
        guard let handler = onWindowShouldClose else {
            return true
        }
        restoreHostCursor()
        releaseAllPressedKeys()
        return handler()
    }

    internal func handleFullScreenTransitionFailed() {
        inFullscreenTransition = false
        let nowFullScreen = window?.styleMask.contains(.fullScreen) ?? false
        if isFullScreen != nowFullScreen {
            isFullScreen = nowFullScreen
            onFullScreenStateChanged?(nowFullScreen)
        }
        updateDrawableGeometry()
        syncHostCursorForCurrentMouseLocation()
    }

    /// Configures genuine macOS Space Full Screen (`.fullScreenPrimary`) and restoration state on `win`.
    private func configureNativeFullScreenBehavior(on win: NSWindow) {
        win.isRestorable = rememberWindowState
        if !win.styleMask.contains(.resizable) {
            win.styleMask.insert(.resizable)
        }
        if !win.collectionBehavior.contains(.fullScreenPrimary)
            || win.collectionBehavior.contains(.fullScreenAuxiliary)
            || win.collectionBehavior.contains(.fullScreenNone)
        {
            var behavior = win.collectionBehavior
            behavior.remove(.fullScreenAuxiliary)
            behavior.remove(.fullScreenNone)
            behavior.insert(.fullScreenPrimary)
            win.collectionBehavior = behavior
        }
    }

    /// Computes the outer `NSWindow` frame and resulting inner canvas size so the display canvas
    /// (excluding unified titlebar/toolbar chrome) matches `desiredCanvasSize`'s exact aspect ratio
    /// and fits cleanly within `visibleScreenFrame` with zero pillarbox or letterbox bars.
    nonisolated public static func chromeAwareWindowFrame(
        desiredCanvasSize: CGSize,
        chromeSize: CGSize,
        visibleScreenFrame: CGRect,
        minCanvasSize: CGSize = CGSize(width: 640, height: 400)
    ) -> (windowFrame: CGRect, canvasSize: CGSize) {
        let chromeW = max(0.0, chromeSize.width)
        let chromeH = max(0.0, chromeSize.height)
        let reqW = max(minCanvasSize.width, desiredCanvasSize.width)
        let reqH = max(minCanvasSize.height, desiredCanvasSize.height)

        let availW = max(minCanvasSize.width, visibleScreenFrame.width - chromeW)
        let availH = max(minCanvasSize.height, visibleScreenFrame.height - chromeH)
        let scale = min(1.0, min(availW / reqW, availH / reqH))

        let canvasW = max(minCanvasSize.width, (reqW * scale).rounded())
        let canvasH = max(minCanvasSize.height, (reqH * scale).rounded())
        let frameW = canvasW + chromeW
        let frameH = canvasH + chromeH
        let originX = (visibleScreenFrame.minX + (visibleScreenFrame.width - frameW) * 0.5).rounded()
        let originY = (visibleScreenFrame.minY + (visibleScreenFrame.height - frameH) * 0.5).rounded()

        return (
            windowFrame: CGRect(x: originX, y: originY, width: frameW, height: frameH),
            canvasSize: CGSize(width: canvasW, height: canvasH)
        )
    }

    private func applyInitialWindowSizeIfNeeded(forceReconcile: Bool = false) {
        guard (!appliedInitialWindowSize || forceReconcile),
              let win = window,
              !win.styleMask.contains(.fullScreen)
        else { return }

        if let saved = restoredWindowFrame, rememberWindowState {
            appliedInitialWindowSize = true
            let visibleScreens = NSScreen.screens.map(\.visibleFrame)
            let fallback = (win.screen ?? NSScreen.main)?.visibleFrame ?? saved
            let clamped = DisplayWindowFrameStore.clampedFrame(
                saved,
                visibleScreens: visibleScreens,
                fallbackScreen: fallback
            )
            win.setFrame(clamped, display: true)
            updateDrawableGeometry()
            scheduleAutoResizeIfNeeded(delaySeconds: 0.25, bypassCooldown: true, allowDuringLiveResize: false)
            return
        }

        guard let requested = desiredInitialContentSize,
              requested.width >= 640, requested.height >= 400
        else { return }
        appliedInitialWindowSize = true
        suppressAutoResizeUntil = Date().addingTimeInterval(1.5)

        let chromeW: CGFloat
        let chromeH: CGFloat
        let layoutRect = win.contentLayoutRect
        if layoutRect.height > 0 && win.frame.height >= layoutRect.height {
            chromeW = max(0.0, win.frame.width - layoutRect.width)
            chromeH = max(0.0, win.frame.height - layoutRect.height)
        } else {
            let probe = win.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 1000, height: 600))
            chromeW = max(0.0, probe.width - 1000.0)
            chromeH = max(0.0, probe.height - 600.0)
        }

        let visibleFrame = (win.screen ?? NSScreen.main)?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: requested.width + chromeW, height: requested.height + chromeH)
        let computed = Self.chromeAwareWindowFrame(
            desiredCanvasSize: requested,
            chromeSize: CGSize(width: chromeW, height: chromeH),
            visibleScreenFrame: visibleFrame
        )
        win.setFrame(computed.windowFrame, display: true)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeWindowObservers()
        if attachedWindow !== window {
            detachWindowDelegateProxy()
        }
        guard let win = window else {
            restoreHostCursor()
            renderer.setPaused(true)
            return
        }

        configureNativeFullScreenBehavior(on: win)
        installWindowDelegateProxyIfNeeded(on: win)
        let nowFullScreen = win.styleMask.contains(.fullScreen)
        if isFullScreen != nowFullScreen {
            isFullScreen = nowFullScreen
            onFullScreenStateChanged?(nowFullScreen)
        }

        renderer.setPaused(false)
        updateDrawableGeometry()
        refreshHostDisplayCapabilities()

        let center = NotificationCenter.default
        let names: [(Notification.Name, Any?, @MainActor @Sendable (DisplayMetalView) -> Void)] = [
            (NSWindow.didBecomeKeyNotification, win, {
                $0.installWindowDelegateProxyIfNeeded()
                $0.claimResponderFocus()
                $0.refreshHostDisplayCapabilities()
                $0.window?.invalidateCursorRects(for: $0)
                $0.syncHostCursorForCurrentMouseLocation()
            }),
            (NSApplication.didBecomeActiveNotification, NSApp, {
                $0.window?.invalidateCursorRects(for: $0)
                $0.syncHostCursorForCurrentMouseLocation()
            }),
            (NSWindow.didChangeScreenNotification, win, {
                $0.updateDrawableGeometry()
                $0.refreshHostDisplayCapabilities()
                $0.window?.invalidateCursorRects(for: $0)
                $0.syncHostCursorForCurrentMouseLocation()
                $0.scheduleAutoResizeIfNeeded(delaySeconds: 0.2, bypassCooldown: true, allowDuringLiveResize: false)
            }),
            (NSWindow.didChangeBackingPropertiesNotification, win, {
                $0.updateDrawableGeometry()
                $0.refreshHostDisplayCapabilities()
                $0.window?.invalidateCursorRects(for: $0)
                $0.syncHostCursorForCurrentMouseLocation()
                $0.scheduleAutoResizeIfNeeded(delaySeconds: 0.2, bypassCooldown: true, allowDuringLiveResize: false)
            }),
            (NSApplication.didChangeScreenParametersNotification, NSApp, {
                $0.refreshHostDisplayCapabilities()
            }),
            (NSWindow.didMoveNotification, win, {
                $0.persistWindowFrameIfNeeded()
            }),
            (NSWindow.didResignKeyNotification, win, {
                $0.restoreHostCursor()
                $0.releaseAllPressedKeys()
            }),
            (NSWindow.willCloseNotification, win, { view in
                view.persistWindowFrameIfNeeded()
                view.restoreHostCursor()
                view.releaseAllPressedKeys()
                view.stopDisplayLink()
                view.onWindowWillClose?()
            }),
            (NSWindow.willEnterFullScreenNotification, win, { $0.beginFullScreenEnter() }),
            (NSWindow.didEnterFullScreenNotification, win, { $0.endFullScreenEnter() }),
            (NSWindow.willExitFullScreenNotification, win, { $0.beginFullScreenExit() }),
            (NSWindow.didExitFullScreenNotification, win, { $0.endFullScreenExit() }),
            (NSWindow.willStartLiveResizeNotification, win, { $0.beginLiveResize() }),
            (NSWindow.didEndLiveResizeNotification, win, { $0.endLiveResize() }),
            (NSApplication.didResignActiveNotification, NSApp, {
                $0.restoreHostCursor()
                $0.releaseAllPressedKeys()
            }),
        ]
        for (name, obj, handler) in names {
            let token = center.addObserver(forName: name, object: obj, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    handler(self)
                }
            }
            observerBag.add(token)
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let win = self.window {
                self.configureNativeFullScreenBehavior(on: win)
                self.installWindowDelegateProxyIfNeeded(on: win)
            }
            self.applyInitialWindowSizeIfNeeded()
            self.updateDrawableGeometry()
            self.claimResponderFocus()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            if let win = self.window {
                self.configureNativeFullScreenBehavior(on: win)
                self.installWindowDelegateProxyIfNeeded(on: win)
            }
            if !self.rememberWindowState || self.restoredWindowFrame == nil,
               let requested = self.desiredInitialContentSize,
               self.bounds.height > 0
            {
                let expectedAspect = requested.width / requested.height
                let actualAspect = self.bounds.width / self.bounds.height
                if abs(actualAspect - expectedAspect) > 0.002 {
                    self.applyInitialWindowSizeIfNeeded(forceReconcile: true)
                    self.updateDrawableGeometry()
                }
            }
            self.claimResponderFocus()
        }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
        window?.invalidateCursorRects(for: self)
    }

    public override func resetCursorRects() {
        super.resetCursorRects()
        // Rely exclusively on the view's NSTrackingArea(.cursorUpdate) to avoid competing
        // legacy cursor-rect vs tracking-area cursor resets that can flash the system arrow.
        discardCursorRects()
    }

    public override func cursorUpdate(with event: NSEvent) {
        let mapped = pointerPixelCoordinates(for: event)
        if mapped.insideContent && renderer.hasActiveTexture && window?.isKeyWindow == true && NSApp.isActive {
            hideHostCursorIfNeeded(force: true)
        } else {
            restoreHostCursor()
        }
    }

    /// Whether the transparent 1×1 host cursor is currently active over the guest display canvas.
    public var isHostCursorSuppressed: Bool { isHostCursorHidden }

    /// Re-synchronizes the host cursor against the live pointer location inside the hosting window
    /// (e.g. after closing a popover, returning from another Space, resizing, or fullscreen transition).
    public func syncHostCursorForCurrentMouseLocation() {
        guard let win = window,
              renderer.hasActiveTexture,
              win.isKeyWindow,
              NSApp.isActive
        else {
            restoreHostCursor()
            return
        }
        let local = convert(win.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(local) else {
            restoreHostCursor()
            return
        }
        let frame = activeFrameSize()
        let mapped = Self.mapViewPointToGuest(
            point: local,
            viewBounds: bounds,
            frameSize: frame,
            inputRange: frame
        )
        if mapped.insideContent {
            hideHostCursorIfNeeded(force: true)
        } else {
            restoreHostCursor()
        }
    }

    public func claimResponderFocus() {
        guard let win = window, win.firstResponder !== self else { return }
        _ = win.makeFirstResponder(self)
    }

    private func removeWindowObservers() {
        observerBag.removeAll()
    }

    private func persistWindowFrameIfNeeded() {
        guard rememberWindowState,
              appliedInitialWindowSize,
              !inFullscreenTransition,
              !isFullScreen,
              let win = window,
              !win.styleMask.contains(.fullScreen)
        else { return }
        onWindowFramePersistRequested?(win.frame)
    }

    private func beginFullScreenEnter() {
        if let win = window, !win.styleMask.contains(.fullScreen) {
            preFullScreenWindowFrame = win.frame
            if rememberWindowState {
                onWindowFramePersistRequested?(win.frame)
            }
        }
        inFullscreenTransition = true
        resizeDebounceWorkItem?.cancel()
        resizeDebounceWorkItem = nil
        restoreHostCursor()
        releaseAllPressedKeys()
    }

    private func endFullScreenEnter() {
        inFullscreenTransition = false
        isFullScreen = true
        suppressAutoResizeUntil = .distantPast
        onFullScreenStateChanged?(true)
        window?.layoutIfNeeded()
        layoutSubtreeIfNeeded()
        updateDrawableGeometry()
        updateTrackingAreas()
        window?.invalidateCursorRects(for: self)
        claimResponderFocus()
        refreshHostDisplayCapabilities()
        syncHostCursorForCurrentMouseLocation()
        scheduleAutoResizeIfNeeded(delaySeconds: 0.12, bypassCooldown: true, allowDuringLiveResize: false)
    }

    private func beginFullScreenExit() {
        inFullscreenTransition = true
        resizeDebounceWorkItem?.cancel()
        resizeDebounceWorkItem = nil
        restoreHostCursor()
        releaseAllPressedKeys()
    }

    private func endFullScreenExit() {
        inFullscreenTransition = false
        isFullScreen = false
        suppressAutoResizeUntil = .distantPast
        onFullScreenStateChanged?(false)
        if let win = window, let saved = preFullScreenWindowFrame, !win.styleMask.contains(.fullScreen) {
            let cur = win.frame
            if abs(cur.width - saved.width) > 2.0 || abs(cur.height - saved.height) > 2.0 {
                win.setFrame(saved, display: true)
            }
        }
        window?.layoutIfNeeded()
        layoutSubtreeIfNeeded()
        updateDrawableGeometry()
        updateTrackingAreas()
        window?.invalidateCursorRects(for: self)
        claimResponderFocus()
        refreshHostDisplayCapabilities()
        syncHostCursorForCurrentMouseLocation()
        persistWindowFrameIfNeeded()
        scheduleAutoResizeIfNeeded(delaySeconds: 0.12, bypassCooldown: true, allowDuringLiveResize: false)
    }

    private func beginLiveResize() {
        isWindowInLiveResize = true
    }

    private func endLiveResize() {
        isWindowInLiveResize = false
        updateDrawableGeometry()
        window?.invalidateCursorRects(for: self)
        syncHostCursorForCurrentMouseLocation()
        persistWindowFrameIfNeeded()
        scheduleAutoResizeIfNeeded(delaySeconds: 0.05, bypassCooldown: true, allowDuringLiveResize: false)
    }

    // MARK: - Aspect-Fit Geometry & Coordinate Projection

    /// Computes the centered aspect-fit rectangle for `contentSize` inside `bounds`.
    nonisolated public static func aspectFitRect(contentSize: CGSize, in bounds: CGRect) -> CGRect {
        guard bounds.width > 0, bounds.height > 0, contentSize.width > 0, contentSize.height > 0 else {
            return bounds
        }
        let scale = min(bounds.width / contentSize.width, bounds.height / contentSize.height)
        let drawW = contentSize.width * scale
        let drawH = contentSize.height * scale
        let originX = bounds.minX + (bounds.width - drawW) * 0.5
        let originY = bounds.minY + (bounds.height - drawH) * 0.5
        return CGRect(x: originX, y: originY, width: drawW, height: drawH)
    }

    /// Projects an AppKit view-local point (bottom-left origin) through the aspect-fit content rect
    /// into guest top-left input coordinates `[0, inputRange.width - 1] x [0, inputRange.height - 1]`.
    nonisolated public static func mapViewPointToGuest(
        point: CGPoint,
        viewBounds: CGRect,
        frameSize: CGSize,
        inputRange: CGSize
    ) -> (x: Int32, y: Int32, insideContent: Bool) {
        let contentRect = aspectFitRect(contentSize: frameSize, in: viewBounds)
        let cw = max(1.0, Double(contentRect.width))
        let ch = max(1.0, Double(contentRect.height))
        let relX = (Double(point.x) - Double(contentRect.minX)) / cw
        let relYFromBottom = (Double(point.y) - Double(contentRect.minY)) / ch
        let inside = relX >= 0.0 && relX <= 1.0 && relYFromBottom >= 0.0 && relYFromBottom <= 1.0

        let clampedX = min(max(relX, 0.0), 1.0)
        let clampedY = min(max(1.0 - relYFromBottom, 0.0), 1.0)
        let maxX = max(1.0, Double(inputRange.width) - 1.0)
        let maxY = max(1.0, Double(inputRange.height) - 1.0)
        let gx = Int32(min(max(0.0, (clampedX * maxX).rounded()), maxX))
        let gy = Int32(min(max(0.0, (clampedY * maxY).rounded()), maxY))
        return (gx, gy, inside)
    }

    /// Computes a safe, landscape-only, 8-pixel-aligned guest geometry for a host view size in points.
    /// When `retinaHiDPI` is enabled, scales up to 2× backing pixels (proportionally clamped to
    /// 3840×2400 so native 16" MacBook Pro fullscreen 3456×2160 runs 1:1 with zero black bars).
    nonisolated public static func guardedLandscapeGeometry(
        viewPoints: CGSize,
        refreshHz: UInt32,
        backingScale: CGFloat,
        retinaHiDPI: Bool = false
    ) -> DisplayGeometry? {
        guard viewPoints.width >= 640, viewPoints.height >= 400 else { return nil }
        guard viewPoints.width >= viewPoints.height else { return nil }
        let pixelScale = retinaHiDPI ? min(max(1.0, backingScale), 2.0) : 1.0
        var scaledW = Double(viewPoints.width * pixelScale)
        var scaledH = Double(viewPoints.height * pixelScale)
        let maxW = Double(retinaHiDPI ? 3840 : 2560)
        let maxH = Double(retinaHiDPI ? 2400 : 1600)
        if scaledW > maxW || scaledH > maxH {
            let downscale = min(maxW / scaledW, maxH / scaledH)
            scaledW *= downscale
            scaledH *= downscale
        }
        let alignedW = Int(scaledW.rounded()) & ~7
        let alignedH = Int(scaledH.rounded()) & ~7
        let clampedW = min(max(960, alignedW), Int(maxW))
        let clampedH = min(max(600, alignedH), Int(maxH))
        let dpi: UInt32 = retinaHiDPI
            ? UInt32(min(max(240, Int((160.0 * pixelScale).rounded())), 320))
            : 160
        return DisplayGeometry(width: UInt32(clampedW), height: UInt32(clampedH), refreshHz: refreshHz, dpi: dpi)
    }

    private func activeFrameSize() -> CGSize {
        let dims = renderer.currentFrameDimensions
        let w = dims.width > 0 ? dims.width : Int(guestGeometry.width)
        let h = dims.height > 0 ? dims.height : Int(guestGeometry.height)
        return CGSize(width: max(1, w), height: max(1, h))
    }

    private func pointerPixelCoordinates(for event: NSEvent) -> (x: Int32, y: Int32, insideContent: Bool) {
        let local = convert(event.locationInWindow, from: nil)
        let frame = activeFrameSize()
        return Self.mapViewPointToGuest(
            point: local,
            viewBounds: bounds,
            frameSize: frame,
            inputRange: frame
        )
    }

    private func hideHostCursorIfNeeded(force: Bool = false) {
        guard renderer.hasActiveTexture,
              window?.isKeyWindow == true,
              NSApp.isActive
        else { return }
        let nowNs = FrameProfiler.nowNs()
        // Re-assert the 1×1 transparent cursor immediately on state/focus/cursorUpdate transitions,
        // whenever NSCursor.current diverges, or at most every 100 ms while moving inside contentRect
        // so WindowServer can never remain stuck showing the system arrow after Space/popover changes.
        let periodicRefreshDue = (nowNs >= lastHostCursorEnforceNs) && (nowNs - lastHostCursorEnforceNs >= 100_000_000)
        if force || !isHostCursorHidden || NSCursor.current !== Self.invisibleCursor || periodicRefreshDue {
            Self.invisibleCursor.set()
            isHostCursorHidden = true
            lastHostCursorEnforceNs = nowNs
        }
    }

    public func restoreHostCursor() {
        if isHostCursorHidden || NSCursor.current === Self.invisibleCursor {
            isHostCursorHidden = false
            lastHostCursorEnforceNs = 0
            NSCursor.arrow.set()
        }
    }

    // MARK: - Native PC Mouse Pointer & Keyboard Input

    public override func mouseEntered(with event: NSEvent) {
        let mapped = pointerPixelCoordinates(for: event)
        if mapped.insideContent {
            hideHostCursorIfNeeded(force: true)
            lastPointerLocation = (mapped.x, mapped.y)
            hasLastPointerLocation = true
            onInputPackets?(InputEventBuilder.pointerMove(x: mapped.x, y: mapped.y))
        } else {
            hasLastPointerLocation = false
            restoreHostCursor()
        }
    }

    public override func mouseExited(with event: NSEvent) {
        hasLastPointerLocation = false
        restoreHostCursor()
    }

    public override func mouseMoved(with event: NSEvent) {
        guard !scrollFilter.touchpadGestureActive else { return }
        let mapped = pointerPixelCoordinates(for: event)
        if mapped.insideContent {
            hideHostCursorIfNeeded(force: false)
            if hasLastPointerLocation && lastPointerLocation.x == mapped.x && lastPointerLocation.y == mapped.y {
                return
            }
            lastPointerLocation = (mapped.x, mapped.y)
            hasLastPointerLocation = true
            onInputPackets?(InputEventBuilder.pointerMove(x: mapped.x, y: mapped.y))
        } else {
            hasLastPointerLocation = false
            restoreHostCursor()
        }
    }

    public override func mouseDown(with event: NSEvent) {
        claimResponderFocus()
        let mapped = pointerPixelCoordinates(for: event)
        guard mapped.insideContent else { return }
        hideHostCursorIfNeeded(force: true)
        let cancelPackets = touchpadRouter.noteMouseButtonDown(scrollFilter: &scrollFilter)
        if !cancelPackets.isEmpty {
            onInputPackets?(cancelPackets)
        }
        lastPointerLocation = (mapped.x, mapped.y)
        hasLastPointerLocation = true
        pressedMouseButtons.insert(LinuxInputCode.btnLeft)
        onInputPackets?(InputEventBuilder.pointerButton(x: mapped.x, y: mapped.y, code: LinuxInputCode.btnLeft, pressed: true))
    }

    public override func mouseDragged(with event: NSEvent) {
        let mapped = pointerPixelCoordinates(for: event)
        if mapped.insideContent {
            hideHostCursorIfNeeded(force: false)
        }
        if hasLastPointerLocation && lastPointerLocation.x == mapped.x && lastPointerLocation.y == mapped.y {
            return
        }
        lastPointerLocation = (mapped.x, mapped.y)
        hasLastPointerLocation = true
        onInputPackets?(InputEventBuilder.pointerMove(x: mapped.x, y: mapped.y))
    }

    public override func mouseUp(with event: NSEvent) {
        let mapped = pointerPixelCoordinates(for: event)
        lastPointerLocation = (mapped.x, mapped.y)
        hasLastPointerLocation = true
        pressedMouseButtons.remove(LinuxInputCode.btnLeft)
        if pressedMouseButtons.isEmpty {
            touchpadRouter.noteAllMouseButtonsUp()
        }
        onInputPackets?(InputEventBuilder.pointerButton(x: mapped.x, y: mapped.y, code: LinuxInputCode.btnLeft, pressed: false))
    }

    public override func rightMouseDown(with event: NSEvent) {
        claimResponderFocus()
        let mapped = pointerPixelCoordinates(for: event)
        guard mapped.insideContent else { return }
        hideHostCursorIfNeeded(force: true)
        let cancelPackets = touchpadRouter.noteMouseButtonDown(scrollFilter: &scrollFilter)
        if !cancelPackets.isEmpty {
            onInputPackets?(cancelPackets)
        }
        lastPointerLocation = (mapped.x, mapped.y)
        hasLastPointerLocation = true
        pressedMouseButtons.insert(LinuxInputCode.btnRight)
        onInputPackets?(InputEventBuilder.pointerButton(x: mapped.x, y: mapped.y, code: LinuxInputCode.btnRight, pressed: true))
    }

    public override func rightMouseDragged(with event: NSEvent) {
        let mapped = pointerPixelCoordinates(for: event)
        if mapped.insideContent {
            hideHostCursorIfNeeded(force: false)
        }
        if hasLastPointerLocation && lastPointerLocation.x == mapped.x && lastPointerLocation.y == mapped.y {
            return
        }
        lastPointerLocation = (mapped.x, mapped.y)
        hasLastPointerLocation = true
        onInputPackets?(InputEventBuilder.pointerMove(x: mapped.x, y: mapped.y))
    }

    public override func rightMouseUp(with event: NSEvent) {
        let mapped = pointerPixelCoordinates(for: event)
        lastPointerLocation = (mapped.x, mapped.y)
        hasLastPointerLocation = true
        pressedMouseButtons.remove(LinuxInputCode.btnRight)
        if pressedMouseButtons.isEmpty {
            touchpadRouter.noteAllMouseButtonsUp()
        }
        onInputPackets?(InputEventBuilder.pointerButton(x: mapped.x, y: mapped.y, code: LinuxInputCode.btnRight, pressed: false))
    }

    private func linuxMouseCode(forButtonNumber buttonNumber: Int) -> UInt16 {
        switch buttonNumber {
        case 2: return LinuxInputCode.btnMiddle
        case 3: return LinuxInputCode.btnSide
        case 4: return LinuxInputCode.btnExtra
        default: return LinuxInputCode.btnMiddle
        }
    }

    public override func otherMouseDown(with event: NSEvent) {
        claimResponderFocus()
        let mapped = pointerPixelCoordinates(for: event)
        guard mapped.insideContent else { return }
        hideHostCursorIfNeeded(force: true)
        let cancelPackets = touchpadRouter.noteMouseButtonDown(scrollFilter: &scrollFilter)
        if !cancelPackets.isEmpty {
            onInputPackets?(cancelPackets)
        }
        let code = linuxMouseCode(forButtonNumber: event.buttonNumber)
        lastPointerLocation = (mapped.x, mapped.y)
        hasLastPointerLocation = true
        pressedMouseButtons.insert(code)
        onInputPackets?(InputEventBuilder.pointerButton(x: mapped.x, y: mapped.y, code: code, pressed: true))
    }

    public override func otherMouseDragged(with event: NSEvent) {
        let mapped = pointerPixelCoordinates(for: event)
        if mapped.insideContent {
            hideHostCursorIfNeeded(force: false)
        }
        if hasLastPointerLocation && lastPointerLocation.x == mapped.x && lastPointerLocation.y == mapped.y {
            return
        }
        lastPointerLocation = (mapped.x, mapped.y)
        hasLastPointerLocation = true
        onInputPackets?(InputEventBuilder.pointerMove(x: mapped.x, y: mapped.y))
    }

    public override func otherMouseUp(with event: NSEvent) {
        let mapped = pointerPixelCoordinates(for: event)
        let code = linuxMouseCode(forButtonNumber: event.buttonNumber)
        lastPointerLocation = (mapped.x, mapped.y)
        hasLastPointerLocation = true
        pressedMouseButtons.remove(code)
        if pressedMouseButtons.isEmpty {
            touchpadRouter.noteAllMouseButtonsUp()
        }
        onInputPackets?(InputEventBuilder.pointerButton(x: mapped.x, y: mapped.y, code: code, pressed: false))
    }

    public override func scrollWheel(with event: NSEvent) {
        // Suppress only genuine indirect Mac trackpad scroll & momentum phases (handled natively
        // via event4), while forwarding both discrete notched wheels and smooth/hi-res physical
        // mice (Logitech / MOS / Magic Mouse) onto MINPUT_DEV_MOUSE (event3).
        guard scrollFilter.shouldForwardScrollWheelToMouse(
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            phaseRaw: event.phase.rawValue,
            momentumPhaseRaw: event.momentumPhase.rawValue
        ) else {
            return
        }
        let mapped = pointerPixelCoordinates(for: event)
        lastPointerLocation = (mapped.x, mapped.y)
        hasLastPointerLocation = true
        let resolved = scrollFilter.resolveMouseScrollDeltas(
            scrollingDeltaY: event.scrollingDeltaY,
            scrollingDeltaX: event.scrollingDeltaX,
            fallbackDeltaY: event.deltaY,
            fallbackDeltaX: event.deltaX,
            hasPreciseDeltas: event.hasPreciseScrollingDeltas
        )
        let packets = InputEventBuilder.pointerScroll(
            x: mapped.x,
            y: mapped.y,
            deltaY: resolved.deltaY,
            deltaX: resolved.deltaX,
            hiResY: resolved.hiResY,
            hiResX: resolved.hiResX
        )
        if !packets.isEmpty {
            onInputPackets?(packets)
        }
    }

    // MARK: - Native Indirect Mac Trackpad Multi-Finger Forwarding (MINPUT_DEV_TOUCHPAD = event4)

    public override func touchesBegan(with event: NSEvent) {
        handleIndirectTrackpadTouches(with: event, cancelled: false)
    }

    public override func touchesMoved(with event: NSEvent) {
        handleIndirectTrackpadTouches(with: event, cancelled: false)
    }

    public override func touchesEnded(with event: NSEvent) {
        handleIndirectTrackpadTouches(with: event, cancelled: false)
    }

    public override func touchesCancelled(with event: NSEvent) {
        handleIndirectTrackpadTouches(with: event, cancelled: true)
    }

    private func handleIndirectTrackpadTouches(with event: NSEvent, cancelled: Bool) {
        if cancelled {
            cancelActiveTouchpadTouches()
            return
        }

        // Do not drop already-tracked active contacts if isResting flickers near trackpad edges.
        let touching = event.touches(matching: .touching, in: self).filter { touch in
            guard touch.type == .indirect else { return false }
            if !touch.isResting { return true }
            if let obj = touch.identity as? NSObject {
                return touchpadRouter.isTracking(AnyHashable(obj))
            }
            return false
        }
        var samples: [IndirectTouchpadRouter.TouchSample] = []
        samples.reserveCapacity(touching.count)
        for touch in touching {
            if let obj = touch.identity as? NSObject {
                let pos = InputEventBuilder.normalizedToTouchpad(
                    x: Double(touch.normalizedPosition.x),
                    y: Double(touch.normalizedPosition.y)
                )
                samples.append(.init(key: AnyHashable(obj), x: pos.x, y: pos.y))
            }
        }

        let frames = touchpadRouter.processTouches(
            samples,
            timestamp: event.timestamp,
            cancelled: false,
            hasPressedMouseButton: !pressedMouseButtons.isEmpty,
            scrollFilter: &scrollFilter
        )
        for packets in frames where !packets.isEmpty {
            onInputPackets?(packets)
        }
    }

    private func cancelActiveTouchpadTouches() {
        let packets = touchpadRouter.cancelAll(scrollFilter: &scrollFilter)
        if !packets.isEmpty {
            onInputPackets?(packets)
        }
    }

    /// Maps safe core Mac Command editing shortcuts (`⌘C/V/X/A/Z/⌘⇧Z/S/F`) to Linux `KEY_*` codes
    /// when `enabled` is `true`, `.command` is pressed, and neither `.control` nor `.option` is held.
    /// Never matches system, window, or VM shortcuts (`⌘Q`, `⌘W`, `⌘,`, `⌘H`, `⌘M`, `⌘R`, `⌘.`,
    /// `⌘⇧D`, `⌘⇧I`, `⌘⌃F`, `⌘⌥P`).
    nonisolated public static func mappedControlKeyCodeForCommandShortcut(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        enabled: Bool
    ) -> UInt16? {
        guard enabled else { return nil }
        let mods = modifiers.intersection([.command, .control, .option])
        guard mods == .command else { return nil }
        switch keyCode {
        case 0x08: return 46 // C -> KEY_C
        case 0x09: return 47 // V -> KEY_V
        case 0x07: return 45 // X -> KEY_X
        case 0x00: return 30 // A -> KEY_A
        case 0x06: return 44 // Z -> KEY_Z (⌘Z Undo & ⌘⇧Z Redo)
        case 0x01: return 31 // S -> KEY_S
        case 0x03: return 33 // F -> KEY_F
        default: return nil
        }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        if event.type == .keyDown,
           let targetLinuxCode = Self.mappedControlKeyCodeForCommandShortcut(
               keyCode: event.keyCode,
               modifiers: event.modifierFlags,
               enabled: mapMacEditShortcuts
           )
        {
            var packets: [InputPacket] = []
            // Release any held Command/Meta key on the guest first so HarmonyOS receives a clean
            // Ctrl+[Shift]+<key> shortcut rather than Meta+Ctrl+<key>.
            if pressedKeys.remove(125) != nil {
                packets.append(contentsOf: InputEventBuilder.key(linuxCode: 125, pressed: false))
            }
            if pressedKeys.remove(126) != nil {
                packets.append(contentsOf: InputEventBuilder.key(linuxCode: 126, pressed: false))
            }
            let includeShift = event.modifierFlags.contains(.shift)
            packets.append(contentsOf: InputEventBuilder.key(linuxCode: 29, pressed: true)) // KEY_LEFTCTRL down
            if includeShift {
                packets.append(contentsOf: InputEventBuilder.key(linuxCode: 42, pressed: true)) // KEY_LEFTSHIFT down
            }
            packets.append(contentsOf: InputEventBuilder.key(linuxCode: targetLinuxCode, pressed: true))
            packets.append(contentsOf: InputEventBuilder.key(linuxCode: targetLinuxCode, pressed: false))
            if includeShift {
                packets.append(contentsOf: InputEventBuilder.key(linuxCode: 42, pressed: false)) // KEY_LEFTSHIFT up
                pressedKeys.remove(42)
            }
            packets.append(contentsOf: InputEventBuilder.key(linuxCode: 29, pressed: false)) // KEY_LEFTCTRL up
            onInputPackets?(packets)
            return true
        }
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        if mods.contains(.control) && !mods.contains(.command) {
            keyDown(with: event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Mac virtual key codes for non-printable navigation, editing, and function keys that MUST
    /// always travel as raw Linux `EV_KEY` events and NEVER be routed through IME text injection.
    nonisolated private static let nonTextKeyCodes: Set<UInt16> = [
        0x24, // Return
        0x30, // Tab
        0x33, // Backspace
        0x35, // Escape
        0x4C, // Keypad Enter
        0x60, 0x61, 0x62, 0x63, 0x64, 0x65, 0x67, 0x6D, 0x6F, // F3, F5..F12
        0x72, // Help / Insert
        0x73, // Home
        0x74, // Page Up
        0x75, // Forward Delete
        0x76, // F4
        0x77, // End
        0x78, // F2
        0x79, // Page Down
        0x7A, // F1
        0x7B, // Left Arrow
        0x7C, // Right Arrow
        0x7D, // Down Arrow
        0x7E, // Up Arrow
    ]

    /// Returns `true` ONLY for genuine printable non-ASCII text commits (e.g. CJK IME characters,
    /// accented letters, emoji), strictly rejecting AppKit Private Use Area function keys
    /// (`U+F700..U+F8FF`, such as Left/Right/Up/Down Arrow, Home, End, F1–F12) and control chars.
    nonisolated public static func shouldCommitCharactersAsIME(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        characters: String?
    ) -> Bool {
        let disallowedMods = modifiers.intersection([.command, .control, .option])
        guard disallowedMods.isEmpty else { return false }
        guard !nonTextKeyCodes.contains(keyCode) else { return false }
        guard let chars = characters, !chars.isEmpty else { return false }

        var hasPrintableNonASCII = false
        for scalar in chars.unicodeScalars {
            let v = scalar.value
            // Reject ASCII control characters, DEL, C1 controls, and ALL Unicode Private Use Areas
            // (which include AppKit NSUpArrowFunctionKey..NSF35FunctionKey U+F700..U+F8FF).
            if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F)
                || (v >= 0xE000 && v <= 0xF8FF) || v >= 0xF0000
            {
                return false
            }
            if v >= 0xA0 {
                hasPrintableNonASCII = true
            }
        }
        return hasPrintableNonASCII
    }

    public override func keyDown(with event: NSEvent) {
        if Self.shouldCommitCharactersAsIME(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags,
            characters: event.characters
        ), let chars = event.characters {
            onCommitText?(chars)
            return
        }
        guard let linuxCode = InputEventBuilder.linuxKeyCode(forMacKeyCode: event.keyCode) else { return }
        pressedKeys.insert(linuxCode)
        onInputPackets?(InputEventBuilder.key(linuxCode: linuxCode, pressed: true))
    }

    public override func keyUp(with event: NSEvent) {
        guard let linuxCode = InputEventBuilder.linuxKeyCode(forMacKeyCode: event.keyCode) else { return }
        pressedKeys.remove(linuxCode)
        onInputPackets?(InputEventBuilder.key(linuxCode: linuxCode, pressed: false))
    }

    public override func flagsChanged(with event: NSEvent) {
        guard let linuxCode = InputEventBuilder.linuxKeyCode(forMacKeyCode: event.keyCode) else { return }
        let pressed: Bool
        switch linuxCode {
        case 42, 54: pressed = event.modifierFlags.contains(.shift)
        case 29, 97: pressed = event.modifierFlags.contains(.control)
        case 56, 100: pressed = event.modifierFlags.contains(.option)
        case 125, 126: pressed = event.modifierFlags.contains(.command)
        case 58: pressed = event.modifierFlags.contains(.capsLock)
        default: return
        }
        if pressed {
            pressedKeys.insert(linuxCode)
        } else {
            pressedKeys.remove(linuxCode)
        }
        onInputPackets?(InputEventBuilder.key(linuxCode: linuxCode, pressed: pressed))
    }

    public func releaseAllPressedKeys() {
        restoreHostCursor()
        cancelActiveTouchpadTouches()
        if !pressedMouseButtons.isEmpty {
            var releaseMouse: [InputPacket] = []
            for code in pressedMouseButtons {
                releaseMouse.append(contentsOf: InputEventBuilder.pointerButton(
                    x: lastPointerLocation.x,
                    y: lastPointerLocation.y,
                    code: code,
                    pressed: false
                ))
            }
            pressedMouseButtons.removeAll()
            onInputPackets?(releaseMouse)
        }
        guard !pressedKeys.isEmpty else { return }
        var releasePackets: [InputPacket] = []
        for code in pressedKeys {
            releasePackets.append(contentsOf: InputEventBuilder.key(linuxCode: code, pressed: false))
        }
        pressedKeys.removeAll()
        onInputPackets?(releasePackets)
    }

    // MARK: - Dynamic Resize

    /// Explicitly requests a guarded landscape resize matching the current view bounds.
    @discardableResult
    public func requestGuestResizeToFitWindow() -> DisplayGeometry? {
        let scale = max(1.0, window?.backingScaleFactor ?? 1.0)
        guard let target = Self.guardedLandscapeGeometry(
            viewPoints: bounds.size,
            refreshHz: guestGeometry.refreshHz,
            backingScale: scale,
            retinaHiDPI: enableRetinaHiDPI
        ) else {
            return nil
        }
        lastRequestedResize = (target.width, target.height, target.dpi)
        lastResizeSentAt = Date()
        guestGeometry = target
        onDisplayResizeRequested?(target)
        return target
    }

    private func scheduleAutoResizeIfNeeded(
        delaySeconds: Double,
        bypassCooldown: Bool = false,
        allowDuringLiveResize: Bool = false
    ) {
        guard autoResizeGuestDisplay,
              onDisplayResizeRequested != nil,
              !inFullscreenTransition,
              (allowDuringLiveResize || (!isWindowInLiveResize && !inLiveResize)),
              (bypassCooldown || Date() >= suppressAutoResizeUntil)
        else { return }

        let scale = max(1.0, window?.backingScaleFactor ?? 1.0)
        guard let target = Self.guardedLandscapeGeometry(
            viewPoints: bounds.size,
            refreshHz: guestGeometry.refreshHz,
            backingScale: scale,
            retinaHiDPI: enableRetinaHiDPI
        ) else {
            return
        }
        if let last = lastRequestedResize, last == (target.width, target.height, target.dpi) {
            return
        }
        let elapsedSinceLast = Date().timeIntervalSince(lastResizeSentAt)
        let cooldownWait = bypassCooldown ? 0.0 : max(0.0, minimumResizeCooldownSeconds - elapsedSinceLast)
        let effectiveDelay = max(delaySeconds, cooldownWait)
        resizeDebounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.autoResizeGuestDisplay,
                  !self.inFullscreenTransition,
                  (allowDuringLiveResize || (!self.isWindowInLiveResize && !self.inLiveResize))
            else { return }
            let liveScale = max(1.0, self.window?.backingScaleFactor ?? 1.0)
            guard let currentTarget = Self.guardedLandscapeGeometry(
                viewPoints: self.bounds.size,
                refreshHz: self.guestGeometry.refreshHz,
                backingScale: liveScale,
                retinaHiDPI: self.enableRetinaHiDPI
            ) else { return }
            if let last = self.lastRequestedResize,
               last == (currentTarget.width, currentTarget.height, currentTarget.dpi)
            {
                return
            }
            self.lastRequestedResize = (currentTarget.width, currentTarget.height, currentTarget.dpi)
            self.lastResizeSentAt = Date()
            self.guestGeometry = currentTarget
            self.onDisplayResizeRequested?(currentTarget)
        }
        resizeDebounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + effectiveDelay, execute: work)
    }
}

/// Native macOS window controller hosting a `DisplayMetalView`.
@MainActor
public final class DisplayWindowController: NSWindowController, NSWindowDelegate {
    public let metalView: DisplayMetalView
    public var onWindowWillClose: (() -> Void)?
    public var onInputPackets: (@Sendable ([InputPacket]) -> Void)? {
        get { metalView.onInputPackets }
        set { metalView.onInputPackets = newValue }
    }

    public init(title: String = "Macmony", geometry: DisplayGeometry = DisplayGeometry()) throws {
        let initialWidth = min(CGFloat(geometry.width), 1440.0)
        let initialHeight = min(CGFloat(geometry.height), 900.0)
        let rect = NSRect(x: 0, y: 0, width: max(800, initialWidth), height: max(500, initialHeight))
        let view = try DisplayMetalView(frameRect: rect, geometry: geometry)
        let window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.minSize = NSSize(width: 800, height: 500)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentView = view
        window.center()

        self.metalView = view
        super.init(window: window)
        window.delegate = self
        view.installWindowDelegateProxyIfNeeded(on: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public func present(_ frame: DisplayFrame) {
        metalView.present(frame)
    }

    public func present(texture: MTLTexture, forceOpaqueAlpha: Bool = false) {
        metalView.present(texture: texture, forceOpaqueAlpha: forceOpaqueAlpha)
    }

    public func window(
        _ window: NSWindow,
        willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        DisplayMetalView.fullScreenPresentationOptions(for: proposedOptions)
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        metalView.evaluateWindowShouldClose()
    }

    public func windowWillClose(_ notification: Notification) {
        metalView.releaseAllPressedKeys()
        metalView.stopDisplayLink()
        onWindowWillClose?()
    }
}

private final class WeakNSWindowDelegateBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var _object: (any NSWindowDelegate)?

    var object: (any NSWindowDelegate)? {
        get {
            lock.lock(); defer { lock.unlock() }
            return _object
        }
        set {
            lock.lock()
            _object = newValue
            lock.unlock()
        }
    }
}

/// Safe no-op fallback target for `DisplayWindowDelegateProxy` if `forwardedDelegate` deallocates
/// after `NSWindow.setDelegate(_:)` has already registered notification observers or cached
/// `responds(to:)` bitmasks, preventing `NSInvalidArgumentException` unrecognized-selector crashes.
@MainActor
private final class NullWindowNotificationSink: NSObject, NSWindowDelegate {
    nonisolated override init() {
        super.init()
    }

    func windowDidResize(_ notification: Notification) {}
    func windowDidExpose(_ notification: Notification) {}
    func windowWillMove(_ notification: Notification) {}
    func windowDidMove(_ notification: Notification) {}
    func windowDidBecomeKey(_ notification: Notification) {}
    func windowDidResignKey(_ notification: Notification) {}
    func windowDidBecomeMain(_ notification: Notification) {}
    func windowDidResignMain(_ notification: Notification) {}
    func windowWillClose(_ notification: Notification) {}
    func windowWillMiniaturize(_ notification: Notification) {}
    func windowDidMiniaturize(_ notification: Notification) {}
    func windowDidDeminiaturize(_ notification: Notification) {}
    func windowDidUpdate(_ notification: Notification) {}
    func windowDidChangeScreen(_ notification: Notification) {}
    func windowDidChangeScreenProfile(_ notification: Notification) {}
    func windowDidChangeBackingProperties(_ notification: Notification) {}
    func windowWillBeginSheet(_ notification: Notification) {}
    func windowDidEndSheet(_ notification: Notification) {}
    func windowWillStartLiveResize(_ notification: Notification) {}
    func windowDidEndLiveResize(_ notification: Notification) {}
    func windowWillEnterFullScreen(_ notification: Notification) {}
    func windowDidEnterFullScreen(_ notification: Notification) {}
    func windowWillExitFullScreen(_ notification: Notification) {}
    func windowDidExitFullScreen(_ notification: Notification) {}
    func windowWillEnterVersionBrowser(_ notification: Notification) {}
    func windowDidEnterVersionBrowser(_ notification: Notification) {}
    func windowWillExitVersionBrowser(_ notification: Notification) {}
    func windowDidExitVersionBrowser(_ notification: Notification) {}
    func windowDidChangeOcclusionState(_ notification: Notification) {}
    func window(_ window: NSWindow, willEncodeRestorableState state: NSCoder) {}
    func window(_ window: NSWindow, didDecodeRestorableState state: NSCoder) {}
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize { frameSize }
    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect { newFrame }
    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool { true }
    func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? { nil }
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { nil }
    func window(_ window: NSWindow, willPositionSheet sheet: NSWindow, using rect: NSRect) -> NSRect { rect }
    func window(_ window: NSWindow, shouldPopUpDocumentPathMenu menu: NSMenu) -> Bool { true }
    func window(_ window: NSWindow, shouldDragDocumentWith event: NSEvent, from dragImageLocation: NSPoint, with pasteboard: NSPasteboard) -> Bool { true }
    func window(_ window: NSWindow, willUseFullScreenContentSize proposedSize: NSSize) -> NSSize { proposedSize }
    func window(_ window: NSWindow, willResizeForVersionBrowserWithMaxPreferredSize maxPreferredFrameSize: NSSize, maxAllowedSize: NSSize) -> NSSize { maxPreferredFrameSize }
    func customWindowsToEnterFullScreen(for window: NSWindow) -> [NSWindow]? { nil }
    func customWindowsToEnterFullScreen(for window: NSWindow, on screen: NSScreen) -> [NSWindow]? { nil }
    func customWindowsToExitFullScreen(for window: NSWindow) -> [NSWindow]? { nil }
}

/// Transparent `NSWindowDelegate` forwarding proxy installed by `DisplayMetalView` so full-screen
/// auto-hiding toolbar options and `onWindowShouldClose` work identically in SwiftUI `WindowGroup`
/// and standalone AppKit windows without replacing or breaking SwiftUI's own window delegate.
@MainActor
private final class DisplayWindowDelegateProxy: NSObject, NSWindowDelegate {
    weak var metalView: DisplayMetalView?
    private let forwardedBox = WeakNSWindowDelegateBox()
    nonisolated private let nullNotificationSink = NullWindowNotificationSink()

    var forwardedDelegate: (any NSWindowDelegate)? {
        get { forwardedBox.object }
        set {
            if let newValue, (newValue as AnyObject) === self {
                return
            }
            forwardedBox.object = newValue
        }
    }

    init(metalView: DisplayMetalView, forwardedDelegate: (any NSWindowDelegate)?) {
        self.metalView = metalView
        super.init()
        self.forwardedDelegate = forwardedDelegate
    }

    nonisolated override func responds(to aSelector: Selector!) -> Bool {
        guard let aSelector else { return false }
        if super.responds(to: aSelector) {
            return true
        }
        if let target = forwardedBox.object, (target as AnyObject) !== self {
            return target.responds(to: aSelector)
        }
        return false
    }

    nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? {
        guard let aSelector else { return super.forwardingTarget(for: aSelector) }
        if let target = forwardedBox.object {
            if (target as AnyObject) !== self, target.responds(to: aSelector) {
                return target
            }
            return super.forwardingTarget(for: aSelector)
        }
        if nullNotificationSink.responds(to: aSelector) {
            return nullNotificationSink
        }
        return super.forwardingTarget(for: aSelector)
    }

    nonisolated override func conforms(to aProtocol: Protocol) -> Bool {
        if super.conforms(to: aProtocol) {
            return true
        }
        if let target = forwardedBox.object, (target as AnyObject) !== self {
            return target.conforms(to: aProtocol)
        }
        return false
    }

    func window(
        _ window: NSWindow,
        willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        let base: NSApplication.PresentationOptions
        if let forwarded = forwardedDelegate,
           (forwarded as AnyObject) !== self,
           !(forwarded is DisplayWindowController),
           let custom = forwarded.window?(window, willUseFullScreenPresentationOptions: proposedOptions)
        {
            base = custom
        } else {
            base = proposedOptions
        }
        return DisplayMetalView.fullScreenPresentationOptions(for: base)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let metalView, !metalView.evaluateWindowShouldClose() {
            return false
        }
        if let forwarded = forwardedDelegate,
           (forwarded as AnyObject) !== self,
           !(forwarded is DisplayWindowController),
           let allow = forwarded.windowShouldClose?(sender)
        {
            return allow
        }
        return true
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        metalView?.handleFullScreenTransitionFailed()
        if let forwarded = forwardedDelegate, (forwarded as AnyObject) !== self {
            forwarded.windowDidFailToEnterFullScreen?(window)
        }
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        metalView?.handleFullScreenTransitionFailed()
        if let forwarded = forwardedDelegate, (forwarded as AnyObject) !== self {
            forwarded.windowDidFailToExitFullScreen?(window)
        }
    }
}

public enum DisplayMetalError: Error, LocalizedError, Sendable {
    case noMetalDevice
    case commandQueueFailed
    case shaderFunctionMissing
    case samplerCreationFailed

    public var errorDescription: String? {
        switch self {
        case .noMetalDevice: return "No system Metal GPU device available"
        case .commandQueueFailed: return "Failed to create Metal command queue"
        case .shaderFunctionMissing: return "Display Metal shader entrypoints missing"
        case .samplerCreationFailed: return "Failed to create Metal sampler state"
        }
    }
}

private final class WindowObserverBag: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []

    func add(_ token: NSObjectProtocol) {
        lock.lock()
        tokens.append(token)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let old = tokens
        tokens.removeAll()
        lock.unlock()
        for token in old {
            NotificationCenter.default.removeObserver(token)
        }
    }

    deinit {
        removeAll()
    }
}
