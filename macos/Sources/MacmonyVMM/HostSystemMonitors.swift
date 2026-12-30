import AppKit
import CoreLocation
import CoreWLAN
import Foundation
import IOKit.ps
import Network
import os

/// Controls which host system signals are synchronized to the guest via `macmony_sysd`.
public struct HostSystemSyncPolicy: Sendable, Equatable {
    public var syncBattery: Bool
    public var syncNetwork: Bool
    public var syncTimezoneAndAppearance: Bool
    public var syncLocation: Bool

    public init(
        syncBattery: Bool = true,
        syncNetwork: Bool = true,
        syncTimezoneAndAppearance: Bool = true,
        syncLocation: Bool = false
    ) {
        self.syncBattery = syncBattery
        self.syncNetwork = syncNetwork
        self.syncTimezoneAndAppearance = syncTimezoneAndAppearance
        self.syncLocation = syncLocation
    }
}

/// Monitors macOS host battery & AC power state via `IOKit.ps` (`IOPSCopyPowerSourcesInfo` +
/// `IOPSNotificationCreateRunLoopSource`). Automatically degrades to AC-only desktop mode on
/// Desktop Macs (Mac Studio / Mac mini / iMac / Mac Pro) and clamps MacBook battery percentage
/// to `>= 2%` so HarmonyOS never triggers a spurious critical-battery shutdown.
public final class HostBatteryMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var runLoopSource: CFRunLoopSource?
    private var lastSnapshot: BatterySnapshot
    private var isStarted = false
    private var callback: (@Sendable (BatterySnapshot) -> Void)?

    public init() {
        self.lastSnapshot = Self.readCurrentSnapshot()
    }

    deinit {
        stop()
    }

    public var currentSnapshot: BatterySnapshot {
        let fresh = Self.readCurrentSnapshot()
        lock.lock()
        lastSnapshot = fresh
        lock.unlock()
        return fresh
    }

    public func start(onUpdate: @escaping @Sendable (BatterySnapshot) -> Void) {
        lock.lock()
        callback = onUpdate
        guard !isStarted else {
            let snap = lastSnapshot
            lock.unlock()
            onUpdate(snap)
            return
        }
        isStarted = true
        let initial = Self.readCurrentSnapshot()
        lastSnapshot = initial
        lock.unlock()

        onUpdate(initial)

        let context = Unmanaged.passUnretained(self).toOpaque()
        let source = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let monitor = Unmanaged<HostBatteryMonitor>.fromOpaque(ctx).takeUnretainedValue()
            monitor.handlePowerSourceNotification()
        }, context)?.takeRetainedValue()

        if let source {
            lock.lock()
            if isStarted {
                runLoopSource = source
                lock.unlock()
                CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            } else {
                lock.unlock()
            }
        }
    }

    public func stop() {
        lock.lock()
        isStarted = false
        let source = runLoopSource
        runLoopSource = nil
        callback = nil
        lock.unlock()
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    private func handlePowerSourceNotification() {
        let fresh = Self.readCurrentSnapshot()
        lock.lock()
        let changed = (fresh != lastSnapshot)
        lastSnapshot = fresh
        let cb = callback
        lock.unlock()
        if changed {
            cb?(fresh)
        }
    }

    public static func readCurrentSnapshot() -> BatterySnapshot {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
        else {
            return .desktopAC
        }
        var dicts: [[String: Any]] = []
        dicts.reserveCapacity(list.count)
        for item in list {
            if let desc = IOPSGetPowerSourceDescription(blob, item)?.takeUnretainedValue() as? [String: Any] {
                dicts.append(desc)
            }
        }
        return parsePowerSources(dicts)
    }

    /// Pure parser for IOKit power source dictionaries, enabling deterministic unit tests for
    /// MacBook charging/discharging/full/low-battery clamping and Desktop Mac fallback.
    public static func parsePowerSources(_ sources: [[String: Any]]) -> BatterySnapshot {
        guard let internalBattery = sources.first(where: { dict in
            let type = dict[kIOPSTypeKey as String] as? String
            return type == (kIOPSInternalBatteryType as String)
        }) else {
            return .desktopAC
        }

        let isPresent = (internalBattery[kIOPSIsPresentKey as String] as? Bool) ?? true
        guard isPresent else {
            return .desktopAC
        }

        let currentCap = (internalBattery[kIOPSCurrentCapacityKey as String] as? NSNumber)?.doubleValue ?? 100.0
        let maxCap = max(1.0, (internalBattery[kIOPSMaxCapacityKey as String] as? NSNumber)?.doubleValue ?? 100.0)
        let rawPct = Int(((currentCap / maxCap) * 100.0).rounded())
        let clampedPct = min(100, max(2, rawPct))

        let powerSourceState = (internalBattery[kIOPSPowerSourceStateKey as String] as? String) ?? ""
        let isAC = (powerSourceState == (kIOPSACPowerValue as String))
        let isCharging = (internalBattery[kIOPSIsChargingKey as String] as? Bool) ?? false
        let isCharged = (internalBattery[kIOPSIsChargedKey as String] as? Bool) ?? false

        let status: BatteryChargingStatus
        if isCharged || (isAC && clampedPct >= 100) {
            status = .full
        } else if isCharging {
            status = .charging
        } else if isAC {
            status = .notCharging
        } else {
            status = .discharging
        }

        let tempTenthsC: Int
        if let rawTemp = (internalBattery["Temperature"] as? NSNumber)?.intValue, rawTemp > 0 {
            tempTenthsC = rawTemp > 1000 ? rawTemp / 10 : rawTemp
        } else {
            tempTenthsC = 250
        }

        let voltageMv: Int
        if let rawV = (internalBattery["Voltage"] as? NSNumber)?.intValue, rawV > 0 {
            voltageMv = rawV
        } else {
            voltageMv = 12000
        }

        return BatterySnapshot(
            present: 1,
            capacity: clampedPct,
            status: status,
            ac: isAC ? 1 : 0,
            temp: tempTenthsC,
            voltage: voltageMv
        )
    }
}

/// Monitors macOS host network state (`NWPathMonitor`) and live Wi-Fi metadata (`CoreWLAN`
/// `CWEventDelegate` + periodic 5 s RF refresh), distinguishing Wi-Fi vs wired Ethernet vs offline
/// and gracefully falling back to `"Mac Wi-Fi"` only when Location Services authorization is not yet granted.
public final class HostNetworkMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.macmony.vmm.net-monitor", qos: .utility)
    private let lock = NSLock()
    private let wifiClient = CWWiFiClient()
    private var wifiEventBridge: CoreWLANEventBridge?
    private var monitor: NWPathMonitor?
    private var pollTimer: DispatchSourceTimer?
    private var lastPath: NWPath?
    private var lastSnapshot: NetworkSnapshot = .offline
    private var hasEmittedInitial = false
    private var vmNetworkAllowed: Bool = true
    private var callback: (@Sendable (NetworkSnapshot) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public var currentSnapshot: NetworkSnapshot {
        lock.lock()
        let allowed = vmNetworkAllowed
        let path = lastPath
        lock.unlock()
        guard allowed else { return .offline }
        if let path {
            return buildSnapshot(for: path)
        }
        return probeCurrentSnapshotWithoutPath()
    }

    public func setVMNetworkAllowed(_ allowed: Bool) {
        lock.lock()
        let changed = (vmNetworkAllowed != allowed)
        vmNetworkAllowed = allowed
        lock.unlock()
        if changed {
            refreshNow(force: true)
        }
    }

    public func start(vmNetworkAllowed: Bool = true, onUpdate: @escaping @Sendable (NetworkSnapshot) -> Void) {
        lock.lock()
        self.vmNetworkAllowed = vmNetworkAllowed
        self.callback = onUpdate
        if monitor != nil {
            let snap = lastSnapshot
            lock.unlock()
            onUpdate(snap)
            return
        }
        let pathMonitor = NWPathMonitor()
        self.monitor = pathMonitor
        let bridge = CoreWLANEventBridge { [weak self] in
            self?.refreshNow(force: false)
        }
        self.wifiEventBridge = bridge
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(5), repeating: .seconds(5), leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            self?.pollWiFiIfActive()
        }
        self.pollTimer = timer
        lock.unlock()

        wifiClient.delegate = bridge
        for eventType: CWEventType in [
            .ssidDidChange,
            .bssidDidChange,
            .linkDidChange,
            .linkQualityDidChange,
            .powerDidChange,
        ] {
            try? wifiClient.startMonitoringEvent(with: eventType)
        }

        pathMonitor.pathUpdateHandler = { [weak self] path in
            self?.handlePathUpdate(path)
        }
        pathMonitor.start(queue: queue)
        timer.resume()
    }

    public func refreshNow(force: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let path = self.lastPath
            let allowed = self.vmNetworkAllowed
            let cb = self.callback
            self.lock.unlock()

            let snap: NetworkSnapshot
            if !allowed {
                snap = .offline
            } else if let path {
                snap = self.buildSnapshot(for: path)
            } else {
                snap = self.probeCurrentSnapshotWithoutPath()
            }
            self.emitIfNeeded(snap, force: force, callback: cb)
        }
    }

    public func stop() {
        lock.lock()
        let existing = monitor
        let timer = pollTimer
        monitor = nil
        pollTimer = nil
        wifiEventBridge = nil
        callback = nil
        hasEmittedInitial = false
        lock.unlock()
        existing?.cancel()
        timer?.cancel()
        try? wifiClient.stopMonitoringAllEvents()
        wifiClient.delegate = nil
    }

    private func pollWiFiIfActive() {
        lock.lock()
        let allowed = vmNetworkAllowed
        let path = lastPath
        let cb = callback
        lock.unlock()
        guard allowed else { return }
        let snap: NetworkSnapshot
        if let path {
            snap = buildSnapshot(for: path)
        } else {
            snap = probeCurrentSnapshotWithoutPath()
        }
        emitIfNeeded(snap, force: false, callback: cb)
    }

    private func handlePathUpdate(_ path: NWPath) {
        lock.lock()
        lastPath = path
        let allowed = vmNetworkAllowed
        let cb = callback
        lock.unlock()
        let snap = allowed ? buildSnapshot(for: path) : .offline
        emitIfNeeded(snap, force: false, callback: cb)
    }

    private func emitIfNeeded(_ snap: NetworkSnapshot, force: Bool, callback: (@Sendable (NetworkSnapshot) -> Void)?) {
        lock.lock()
        let shouldEmit = force || !hasEmittedInitial || NetworkSnapshot.shouldEmitUpdate(from: lastSnapshot, to: snap)
        if shouldEmit {
            lastSnapshot = snap
            hasEmittedInitial = true
        }
        lock.unlock()
        if shouldEmit {
            callback?(snap)
        }
    }

    private func probeCurrentSnapshotWithoutPath() -> NetworkSnapshot {
        if let iface = wifiClient.interface(), iface.powerOn(), iface.wlanChannel() != nil {
            return Self.buildWiFiSnapshot(interface: iface)
        }
        return .ethernet(speedMbps: 1000)
    }

    private func buildSnapshot(for path: NWPath) -> NetworkSnapshot {
        guard path.status == .satisfied else {
            return .offline
        }
        if path.usesInterfaceType(.wiredEthernet) {
            return .ethernet(speedMbps: 1000)
        }
        if path.usesInterfaceType(.wifi) {
            return Self.buildWiFiSnapshot(interface: wifiClient.interface())
        }
        // When a full-tunnel VPN (utun) is active over MacBook Wi-Fi, NWPath can report `.other`
        // while CoreWLAN still exposes the active associated Wi-Fi interface.
        if let iface = wifiClient.interface(),
           iface.powerOn(),
           iface.wlanChannel() != nil,
           iface.rssiValue() < 0
        {
            return Self.buildWiFiSnapshot(interface: iface)
        }
        // Wired Thunderbolt Bridge / cellular hotspot fallback treated as wired connected transport.
        return .ethernet(speedMbps: 1000)
    }

    public static func channelToFrequencyMHz(channelNumber: Int, band: CWChannelBand) -> Int {
        switch band {
        case .band2GHz:
            if channelNumber == 14 { return 2484 }
            if channelNumber >= 1 && channelNumber <= 13 { return 2407 + channelNumber * 5 }
            return 2437
        case .band5GHz:
            if channelNumber >= 32 && channelNumber <= 177 { return 5000 + channelNumber * 5 }
            return 5180
        case .band6GHz:
            if channelNumber >= 1 && channelNumber <= 233 { return 5950 + channelNumber * 5 }
            return 5955
        default:
            return 5180
        }
    }

    /// Maps `CoreWLAN` `CWSecurity` into the guest Wi-Fi driver security code
    /// (`0`=Open, `1`=WEP, `2`=WPA/WPA2-PSK, `3`=802.1X/EAP, `4`=WPA3-SAE, `6`=OWE).
    public static func mapCWSecurity(_ security: CWSecurity) -> Int {
        switch security {
        case .none:
            return 0
        case .WEP, .dynamicWEP:
            return 1
        case .wpaPersonal, .wpaPersonalMixed, .wpa2Personal, .personal:
            return 2
        case .wpaEnterprise, .wpaEnterpriseMixed, .wpa2Enterprise, .enterprise, .wpa3Enterprise:
            return 3
        case .wpa3Personal, .wpa3Transition:
            return 4
        case .OWE, .oweTransition:
            return 6
        default:
            return 2
        }
    }

    /// Maps `CoreWLAN` `CWPHYMode` into the guest Wi-Fi generation (`4`=Wi-Fi 4, `5`=Wi-Fi 5, `6`=Wi-Fi 6/6E, `7`=Wi-Fi 7).
    public static func mapCWPHYMode(_ mode: CWPHYMode) -> Int {
        switch mode {
        case .mode11be:
            return 7
        case .mode11ax:
            return 6
        case .mode11ac:
            return 5
        case .mode11n, .mode11a, .mode11b, .mode11g:
            return 4
        default:
            return 6
        }
    }

    private static func buildWiFiSnapshot(interface iface: CWInterface?) -> NetworkSnapshot {
        guard let iface else {
            return .wifi()
        }
        let rawSSID = iface.ssid()
        let rawBSSID = iface.bssid()
        let rssiRaw = iface.rssiValue()
        let rssi = (rssiRaw < 0 && rssiRaw > -120) ? rssiRaw : -50
        let freq: Int
        if let ch = iface.wlanChannel() {
            freq = channelToFrequencyMHz(channelNumber: ch.channelNumber, band: ch.channelBand)
        } else {
            freq = 5180
        }
        let txRate = Int(iface.transmitRate().rounded())
        let speed = txRate > 0 ? txRate : 866
        let security = mapCWSecurity(iface.security())
        let standard = mapCWPHYMode(iface.activePHYMode())

        return .wifi(
            ssid: rawSSID,
            bssid: rawBSSID,
            rssi: rssi,
            freq: freq,
            speed: speed,
            security: security,
            standard: standard
        )
    }
}

private final class CoreWLANEventBridge: NSObject, CWEventDelegate, @unchecked Sendable {
    private let onWiFiEvent: @Sendable () -> Void

    init(onWiFiEvent: @escaping @Sendable () -> Void) {
        self.onWiFiEvent = onWiFiEvent
        super.init()
    }

    func ssidDidChangeForWiFiInterface(withName interfaceName: String) {
        onWiFiEvent()
    }

    func bssidDidChangeForWiFiInterface(withName interfaceName: String) {
        onWiFiEvent()
    }

    func linkDidChangeForWiFiInterface(withName interfaceName: String) {
        onWiFiEvent()
    }

    func linkQualityDidChangeForWiFiInterface(withName interfaceName: String, rssi: Int, transmitRate: Double) {
        onWiFiEvent()
    }

    func powerStateDidChangeForWiFiInterface(withName interfaceName: String) {
        onWiFiEvent()
    }
}

/// Monitors macOS host IANA timezone (`NSSystemTimeZoneDidChange`) and Light/Dark appearance
/// (`AppleInterfaceThemeChangedNotification` + `NSApp.effectiveAppearance` KVO).
public final class HostTimezoneAppearanceMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var tzObserver: NSObjectProtocol?
    private var themeObserver: NSObjectProtocol?
    private var appearanceObservation: NSKeyValueObservation?
    private var lastTimezone: TimezoneUpdate
    private var lastAppearance: AppearanceUpdate
    private var onTimezoneUpdate: (@Sendable (TimezoneUpdate) -> Void)?
    private var onAppearanceUpdate: (@Sendable (AppearanceUpdate) -> Void)?

    public init() {
        self.lastTimezone = TimezoneUpdate(tz: Self.readCurrentTimezoneIdentifier())
        self.lastAppearance = AppearanceUpdate(isDark: Self.readCurrentDarkMode())
    }

    deinit {
        stop()
    }

    public var currentTimezone: TimezoneUpdate {
        let tz = TimezoneUpdate(tz: Self.readCurrentTimezoneIdentifier())
        lock.lock()
        lastTimezone = tz
        lock.unlock()
        return tz
    }

    public var currentAppearance: AppearanceUpdate {
        let app = AppearanceUpdate(isDark: Self.readCurrentDarkMode())
        lock.lock()
        lastAppearance = app
        lock.unlock()
        return app
    }

    public func start(
        onTimezone: @escaping @Sendable (TimezoneUpdate) -> Void,
        onAppearance: @escaping @Sendable (AppearanceUpdate) -> Void
    ) {
        stop()
        let tz = TimezoneUpdate(tz: Self.readCurrentTimezoneIdentifier())
        let appearance = AppearanceUpdate(isDark: Self.readCurrentDarkMode())
        lock.lock()
        lastTimezone = tz
        lastAppearance = appearance
        onTimezoneUpdate = onTimezone
        onAppearanceUpdate = onAppearance
        lock.unlock()

        onTimezone(tz)
        onAppearance(appearance)

        let tzObs = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleTimezoneChange()
        }
        let themeObs = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleAppearanceChange()
        }

        lock.lock()
        tzObserver = tzObs
        themeObserver = themeObs
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self, let app = NSApp else { return }
            let kvo = app.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                self?.handleAppearanceChange()
            }
            self.lock.lock()
            if self.onAppearanceUpdate != nil {
                self.appearanceObservation = kvo
            } else {
                kvo.invalidate()
            }
            self.lock.unlock()
            self.handleAppearanceChange()
        }
    }

    public func stop() {
        lock.lock()
        let tzObs = tzObserver
        let themeObs = themeObserver
        let kvo = appearanceObservation
        tzObserver = nil
        themeObserver = nil
        appearanceObservation = nil
        onTimezoneUpdate = nil
        onAppearanceUpdate = nil
        lock.unlock()

        if let tzObs { NotificationCenter.default.removeObserver(tzObs) }
        if let themeObs { DistributedNotificationCenter.default().removeObserver(themeObs) }
        kvo?.invalidate()
    }

    private func handleTimezoneChange() {
        let tz = TimezoneUpdate(tz: Self.readCurrentTimezoneIdentifier())
        lock.lock()
        let changed = (tz != lastTimezone)
        lastTimezone = tz
        let cb = onTimezoneUpdate
        lock.unlock()
        if changed {
            cb?(tz)
        }
    }

    private func handleAppearanceChange() {
        let appearance = AppearanceUpdate(isDark: Self.readCurrentDarkMode())
        lock.lock()
        let changed = (appearance != lastAppearance)
        lastAppearance = appearance
        let cb = onAppearanceUpdate
        lock.unlock()
        if changed {
            cb?(appearance)
        }
    }

    public static func readCurrentTimezoneIdentifier() -> String {
        let id = TimeZone.autoupdatingCurrent.identifier
        return id.isEmpty ? TimeZone.current.identifier : id
    }

    public static func readCurrentDarkMode() -> Bool {
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                guard let app = NSApp else {
                    return UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
                }
                let match = app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
                return match == .darkAqua
            }
        }
        return UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    }
}

/// On-demand CoreLocation bridge (`CLLocationManager`) that ONLY activates GPS/Wi-Fi location
/// updates while BOTH the user opted in via Settings AND the guest GNSS adapter has requested
/// location (`{"type":"location_req","enable":1}`), while also providing an explicit one-shot
/// macOS TCC prompt so users can grant Location access (unlocking real CoreWLAN SSID/BSSID).
@MainActor
public final class HostLocationMonitor: NSObject, CLLocationManagerDelegate {
    private nonisolated static let logger = Logger(subsystem: "org.macmony.app", category: "location")
    private let manager = CLLocationManager()
    private var userEnabled = false
    private var guestRequested = false
    private var isUpdating = false
    private var isProbingAuthorization = false
    private var probeResetWorkItem: DispatchWorkItem?

    public private(set) var authorizationStatus: CLAuthorizationStatus
    public var onLocationFix: (@Sendable (LocationFix) -> Void)?
    public var onAuthorizationChanged: (@MainActor (CLAuthorizationStatus) -> Void)?
    public var onAuthorizationFailure: (@MainActor (Error) -> Void)?

    public override init() {
        self.authorizationStatus = manager.authorizationStatus
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
    }

    public static var locationServicesEnabled: Bool {
        CLLocationManager.locationServicesEnabled()
    }

    public static func isAuthorizedStatus(_ status: CLAuthorizationStatus) -> Bool {
        status == .authorizedAlways || status == .authorized
    }

    public var isAuthorized: Bool {
        Self.isAuthorizedStatus(authorizationStatus)
    }

    public func setUserEnabled(_ enabled: Bool) {
        userEnabled = enabled
        if enabled {
            requestAuthorizationIfNeeded()
        }
        reconcileUpdatingState()
    }

    public func setGuestRequested(_ requested: Bool) {
        guestRequested = requested
        reconcileUpdatingState()
    }

    @discardableResult
    public func refreshAuthorizationStatus() -> CLAuthorizationStatus {
        let latest = manager.authorizationStatus
        if latest != authorizationStatus {
            authorizationStatus = latest
            if latest != .notDetermined {
                endAuthorizationProbe()
            }
            reconcileUpdatingState()
            onAuthorizationChanged?(latest)
        }
        return latest
    }

    /// Triggers macOS's Location Services TCC sheet cleanly when status is `.notDetermined`.
    /// On macOS, `requestWhenInUseAuthorization()` paired with a temporary `startUpdatingLocation()`
    /// probe guarantees `locationd` surfaces the system authorization dialog immediately; the probe
    /// stops as soon as authorization resolves so GPS hardware never stays active when idle.
    public func requestAuthorizationIfNeeded() {
        authorizationStatus = manager.authorizationStatus
        Self.logger.info("requestAuthorizationIfNeeded status=\(self.authorizationStatus.rawValue) servicesEnabled=\(CLLocationManager.locationServicesEnabled())")
        guard authorizationStatus == .notDetermined else { return }
        manager.requestWhenInUseAuthorization()
        if !isProbingAuthorization {
            isProbingAuthorization = true
            isUpdating = true
            manager.startUpdatingLocation()
            probeResetWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isProbingAuthorization else { return }
                    self.endAuthorizationProbe()
                    self.reconcileUpdatingState()
                }
            }
            probeResetWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 60.0, execute: work)
        }
    }

    public func stop() {
        guestRequested = false
        endAuthorizationProbe()
        if isUpdating {
            manager.stopUpdatingLocation()
            isUpdating = false
        }
    }

    private func endAuthorizationProbe() {
        isProbingAuthorization = false
        probeResetWorkItem?.cancel()
        probeResetWorkItem = nil
    }

    private func reconcileUpdatingState() {
        let shouldRun = isProbingAuthorization || (userEnabled && guestRequested && Self.isAuthorizedStatus(authorizationStatus))
        if shouldRun && !isUpdating {
            isUpdating = true
            manager.startUpdatingLocation()
        } else if !shouldRun && isUpdating {
            isUpdating = false
            manager.stopUpdatingLocation()
        }
    }

    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.authorizationStatus = status
            if status != .notDetermined {
                self.endAuthorizationProbe()
            }
            self.reconcileUpdatingState()
            self.onAuthorizationChanged?(status)
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let fix = LocationFix(
            lat: loc.coordinate.latitude,
            lon: loc.coordinate.longitude,
            alt: loc.altitude,
            acc: max(0.0, loc.horizontalAccuracy),
            speed: max(0.0, loc.speed),
            bearing: loc.course >= 0.0 ? loc.course : 0.0,
            tsMs: Int64((loc.timestamp.timeIntervalSince1970 * 1000.0).rounded())
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.isProbingAuthorization {
                self.endAuthorizationProbe()
                self.reconcileUpdatingState()
            }
            if self.userEnabled && self.guestRequested {
                self.onLocationFix?(fix)
            }
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let nsErr = error as NSError
        let latest = manager.authorizationStatus
        Self.logger.warning("CLLocationManager didFailWithError: \(nsErr.domain, privacy: .public) (\(nsErr.code)) \(nsErr.localizedDescription, privacy: .public)")
        Task { @MainActor [weak self] in
            guard let self else { return }
            if latest != self.authorizationStatus {
                self.authorizationStatus = latest
                if latest != .notDetermined {
                    self.endAuthorizationProbe()
                }
                self.reconcileUpdatingState()
                self.onAuthorizationChanged?(latest)
            }
            self.onAuthorizationFailure?(error)
        }
    }
}

/// Coordinates all host monitors (Battery, Network/Wi-Fi, Timezone, Dark Mode, On-Demand Location)
/// and bridges them directly to a running `MacmonyVirtualMachine`'s `macmony_sysd` vsock service.
public final class HostSystemMonitorHub: @unchecked Sendable {
    private let lock = NSLock()
    private weak var vm: MacmonyVirtualMachine?
    private var policy: HostSystemSyncPolicy
    private let batteryMonitor = HostBatteryMonitor()
    private let networkMonitor = HostNetworkMonitor()
    private let tzAppearanceMonitor = HostTimezoneAppearanceMonitor()
    private var locationMonitor: HostLocationMonitor?
    private let sharedLocationMonitor: HostLocationMonitor?
    private var isStarted = false
    private let useCoreLocation: Bool

    public var onLocationAuthorizationChanged: (@MainActor (CLAuthorizationStatus) -> Void)?
    public var onNetworkSnapshotChanged: (@Sendable (NetworkSnapshot) -> Void)?

    public init(
        policy: HostSystemSyncPolicy = HostSystemSyncPolicy(),
        useCoreLocation: Bool = true,
        sharedLocationMonitor: HostLocationMonitor? = nil
    ) {
        self.policy = policy
        self.useCoreLocation = useCoreLocation
        self.sharedLocationMonitor = sharedLocationMonitor
    }

    deinit {
        stop()
    }

    public func updatePolicy(_ newPolicy: HostSystemSyncPolicy) {
        lock.lock()
        let oldPolicy = policy
        policy = newPolicy
        let activeVM = vm
        let started = isStarted
        lock.unlock()

        if useCoreLocation {
            Task { @MainActor [weak self] in
                self?.locationMonitor?.setUserEnabled(newPolicy.syncLocation)
            }
        }

        guard started, let activeVM else { return }
        if !oldPolicy.syncBattery && newPolicy.syncBattery {
            activeVM.sendSystemSyncMessageAsync(.battery(batteryMonitor.currentSnapshot))
        }
        if !oldPolicy.syncNetwork && newPolicy.syncNetwork {
            let snap = networkMonitor.currentSnapshot
            activeVM.sendSystemSyncMessageAsync(.network(snap))
            onNetworkSnapshotChanged?(snap)
        }
        if !oldPolicy.syncTimezoneAndAppearance && newPolicy.syncTimezoneAndAppearance {
            activeVM.sendSystemSyncMessageAsync(.timezone(tzAppearanceMonitor.currentTimezone))
            activeVM.sendSystemSyncMessageAsync(.appearance(tzAppearanceMonitor.currentAppearance))
        }
    }

    public func setVMNetworkAllowed(_ allowed: Bool) {
        networkMonitor.setVMNetworkAllowed(allowed)
    }

    /// Forces an immediate CoreWLAN/NWPath re-probe and pushes the fresh network snapshot
    /// to the guest (called right after macOS Location authorization is granted).
    public func refreshNetworkNow(force: Bool = true) {
        networkMonitor.refreshNow(force: force)
    }

    public func attach(to vm: MacmonyVirtualMachine, vmNetworkAllowed: Bool = true) {
        stop()
        lock.lock()
        self.vm = vm
        self.isStarted = true
        let initialPolicy = policy
        lock.unlock()

        vm.onSystemSyncHello = { [weak self] _ in
            self?.pushCurrentSnapshots()
        }
        vm.onSystemSyncLocationRequest = { [weak self] enable in
            guard let self, self.useCoreLocation else { return }
            Task { @MainActor [weak self] in
                self?.locationMonitor?.setGuestRequested(enable)
            }
        }

        batteryMonitor.start { [weak self] snap in
            self?.forwardIfEnabled(.battery(snap))
        }
        networkMonitor.start(vmNetworkAllowed: vmNetworkAllowed) { [weak self] snap in
            self?.onNetworkSnapshotChanged?(snap)
            self?.forwardIfEnabled(.network(snap))
        }
        tzAppearanceMonitor.start(
            onTimezone: { [weak self] tz in
                self?.forwardIfEnabled(.timezone(tz))
            },
            onAppearance: { [weak self] app in
                self?.forwardIfEnabled(.appearance(app))
            }
        )

        if useCoreLocation {
            let externalLoc = sharedLocationMonitor
            Task { @MainActor [weak self] in
                guard let self else { return }
                let loc = externalLoc ?? HostLocationMonitor()
                loc.onLocationFix = { [weak self] fix in
                    self?.forwardIfEnabled(.location(fix))
                }
                if externalLoc == nil {
                    loc.onAuthorizationChanged = { [weak self] status in
                        guard let self else { return }
                        self.networkMonitor.refreshNow(force: true)
                        self.onLocationAuthorizationChanged?(status)
                    }
                }
                loc.setUserEnabled(initialPolicy.syncLocation)
                self.lock.withLock {
                    if self.isStarted {
                        self.locationMonitor = loc
                    }
                }
            }
        }
    }

    public func pushCurrentSnapshots() {
        lock.lock()
        let activeVM = vm
        let currentPolicy = policy
        lock.unlock()
        guard let activeVM else { return }

        if currentPolicy.syncBattery {
            activeVM.sendSystemSyncMessageAsync(.battery(batteryMonitor.currentSnapshot))
        }
        if currentPolicy.syncNetwork {
            let snap = networkMonitor.currentSnapshot
            onNetworkSnapshotChanged?(snap)
            activeVM.sendSystemSyncMessageAsync(.network(snap))
        }
        if currentPolicy.syncTimezoneAndAppearance {
            activeVM.sendSystemSyncMessageAsync(.timezone(tzAppearanceMonitor.currentTimezone))
            activeVM.sendSystemSyncMessageAsync(.appearance(tzAppearanceMonitor.currentAppearance))
        }
    }

    public func stop() {
        lock.lock()
        isStarted = false
        vm = nil
        let loc = locationMonitor
        locationMonitor = nil
        let isExternal = (loc != nil && loc === sharedLocationMonitor)
        lock.unlock()

        batteryMonitor.stop()
        networkMonitor.stop()
        tzAppearanceMonitor.stop()
        if let loc {
            Task { @MainActor in
                loc.setGuestRequested(false)
                loc.onLocationFix = nil
                if !isExternal {
                    loc.stop()
                }
            }
        }
    }

    private func forwardIfEnabled(_ message: SystemSyncMessage) {
        lock.lock()
        let activeVM = vm
        let currentPolicy = policy
        lock.unlock()
        guard let activeVM else { return }

        let allowed: Bool
        switch message {
        case .battery: allowed = currentPolicy.syncBattery
        case .network: allowed = currentPolicy.syncNetwork
        case .timezone, .appearance: allowed = currentPolicy.syncTimezoneAndAppearance
        case .location: allowed = currentPolicy.syncLocation
        case .shutdown: allowed = true
        }
        guard allowed else { return }
        activeVM.sendSystemSyncMessageAsync(message)
    }
}
