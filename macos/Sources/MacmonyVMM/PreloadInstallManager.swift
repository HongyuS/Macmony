import Foundation
import MacmonySideload
import Observation

/// Per-app lifecycle state exposed by `PreloadInstallManager` for UI and CLI observers.
public enum PreloadAppState: Equatable, Sendable {
    case notInstalled
    case pendingDownload
    case downloading(progress: Double)
    case verifying
    case readyForBoot
    case waitingForOOBE
    case installing
    case installed(versionName: String, versionCode: Int64)
    case updateAvailable(
        installedVersionName: String,
        installedVersionCode: Int64,
        availableVersionName: String,
        availableVersionCode: Int64
    )
    case failed(reason: String)
}

/// Cached installed version record for one HarmonyOS bundle.
public struct PreloadInstalledRecord: Codable, Equatable, Sendable {
    public let versionCode: Int64
    public let versionName: String

    public init(versionCode: Int64, versionName: String) {
        self.versionCode = versionCode
        self.versionName = versionName
    }
}

/// Guest readiness snapshot returned by `macmony_sideloadd` `ping`.
public struct PreloadGuestStatus: Equatable, Sendable {
    public let ok: Bool
    public let bootCompleted: Bool
    public let bmsReady: Bool
    public let apiVersion: Int?
    public let oobeCompleted: Bool?

    public init(
        ok: Bool,
        bootCompleted: Bool,
        bmsReady: Bool,
        apiVersion: Int? = nil,
        oobeCompleted: Bool? = nil
    ) {
        self.ok = ok
        self.bootCompleted = bootCompleted
        self.bmsReady = bmsReady
        self.apiVersion = apiVersion
        self.oobeCompleted = oobeCompleted
    }

    public init(from ping: SideloadPingResult) {
        self.ok = ping.ok
        self.bootCompleted = ping.bootCompleted
        self.bmsReady = ping.bmsReady
        self.apiVersion = ping.apiVersion
        self.oobeCompleted = ping.oobeCompleted
    }

    /// True once HarmonyOS has finished booting and the bundle management service is responsive.
    public var isBootReady: Bool {
        ok && bootCompleted && bmsReady
    }

    /// True when the guest has completed OOBE (or when connected to an older daemon that omits `oobe_completed`).
    public var isOOBEReady: Bool {
        oobeCompleted ?? true
    }

    /// True when the guest is ready to accept `bm install` for queued preload apps.
    public var canInstallPreloadApps: Bool {
        isBootReady && isOOBEReady
    }
}

/// Abstraction over guest sideload RPCs so `PreloadInstallManager` integrates with `SideloadCoordinator`
/// and `SideloadSession` in production while remaining cleanly testable.
public protocol PreloadSideloadDriver: Sendable {
    func ping(timeoutSeconds: TimeInterval) async throws -> PreloadGuestStatus
    func listInstalledVersions(
        bundles: [String],
        timeoutSeconds: TimeInterval
    ) async throws -> [String: PreloadInstalledRecord]
    func installPackages(
        urls: [URL],
        bundleName: String,
        timeoutSeconds: TimeInterval,
        onProgress: (@Sendable (SideloadProgress) -> Void)?
    ) async throws -> SideloadInstallResult
}

/// Production `PreloadSideloadDriver` backed by `SideloadCoordinator` and an active `SideloadSession`.
///
/// Always passes `allowLocalResign: false`, `forceResign: false`, and `timeoutSeconds: 300.0` so
/// official Huawei preload signatures and validated filenames are preserved untouched.
public final class LivePreloadSideloadDriver: PreloadSideloadDriver, Sendable {
    private let coordinator: SideloadCoordinator
    private let session: SideloadSession

    public init(coordinator: SideloadCoordinator, session: SideloadSession) {
        self.coordinator = coordinator
        self.session = session
    }

    public func ping(timeoutSeconds: TimeInterval = 15.0) async throws -> PreloadGuestStatus {
        let session = self.session
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try session.ping(timeoutSeconds: timeoutSeconds)
                    continuation.resume(returning: PreloadGuestStatus(from: result))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func listInstalledVersions(
        bundles: [String],
        timeoutSeconds: TimeInterval = 60.0
    ) async throws -> [String: PreloadInstalledRecord] {
        let session = self.session
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let raw = try session.listInstalledVersions(bundles: bundles, timeout: timeoutSeconds)
                    var mapped: [String: PreloadInstalledRecord] = [:]
                    mapped.reserveCapacity(raw.count)
                    for (bundle, info) in raw {
                        mapped[bundle] = PreloadInstalledRecord(
                            versionCode: Int64(info.versionCode),
                            versionName: info.versionName
                        )
                    }
                    continuation.resume(returning: mapped)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func installPackages(
        urls: [URL],
        bundleName: String,
        timeoutSeconds: TimeInterval = PreloadInstallManager.defaultInstallTimeoutSeconds,
        onProgress: (@Sendable (SideloadProgress) -> Void)?
    ) async throws -> SideloadInstallResult {
        try await coordinator.installPackagesAsync(
            urls: urls,
            session: session,
            autoLaunch: false,
            explicitAbility: nil,
            forceResign: false,
            allowLocalResign: false,
            timeoutSeconds: timeoutSeconds,
            onProgress: onProgress
        )
    }
}

/// Package extractor protocol conformed to by `PreloadRangeFetcher`.
public protocol PreloadPackageExtracting: Sendable {
    func extract(
        app: PreloadAppDescriptor,
        to destinationDirectory: URL,
        localPackageURL: URL?,
        resumeDirectory: URL?,
        keepResumeSidecarsOnInterruption: Bool,
        onProgress: (@Sendable (PreloadFetchProgress) -> Void)?
    ) async throws -> [URL]
}

extension PreloadRangeFetcher: PreloadPackageExtracting {}

/// Persistent, observable download and installation queue manager for Huawei preinstalled HarmonyOS PC apps.
///
/// Key guarantees:
/// - Queue state (`<containerDir>/preload-queue.json`) and last-observed installed app snapshot
///   (`<containerDir>/preload-installed-cache.json`) are persisted atomically on every change.
/// - Downloads and SHA-256 verification proceed immediately into `<sideloadDir>/preload-cache/<bundle>/`
///   even when the VM is stopped (`readyForBoot`) or still inside HarmonyOS OOBE (`waitingForOOBE`).
/// - Automatic installation gates strictly on `bootCompleted && bmsReady && oobeCompleted` and re-verifies
///   cached file SHA-256 checksums before invoking `SideloadCoordinator` (`allowLocalResign: false`, 300s timeout).
/// - Single-app failures (such as `signatureConflict`) are isolated to that app and never stall the remaining queue.
/// - Confirmed installs immediately delete `<sideloadDir>/preload-cache/<bundle>/`; `clearForFactoryReset()`
///   wipes queue state, installed cache, cached packages, and resumable `.z.part` sidecars cleanly.
@MainActor
@Observable
public final class PreloadInstallManager {
    public nonisolated static let queueFilename = "preload-queue.json"
    public nonisolated static let installedCacheFilename = "preload-installed-cache.json"
    public nonisolated static let packageCacheDirectoryName = "preload-cache"
    public nonisolated static let defaultInstallTimeoutSeconds: TimeInterval = 300.0
    public nonisolated static let defaultReadinessPollIntervalSeconds: TimeInterval = 3.0

    // MARK: - Observable State

    public private(set) var catalogDocument: PreloadCatalogDocument
    public private(set) var availableApps: [PreloadAppDescriptor] = []
    public private(set) var appStates: [String: PreloadAppState] = [:]
    public private(set) var installedVersions: [String: PreloadInstalledRecord] = [:]
    public private(set) var installedCacheObservedAt: Date?
    public private(set) var guestAPIVersion: Int?
    public private(set) var firmwareVersion: String?

    public private(set) var isVMConnected: Bool = false
    public private(set) var bootCompleted: Bool = false
    public private(set) var bmsReady: Bool = false
    public private(set) var oobeCompleted: Bool?

    public private(set) var isPaused: Bool = false
    public private(set) var isWorking: Bool = false
    public private(set) var activeBundle: String?
    public private(set) var activeTransferProgress: PreloadFetchProgress?
    public private(set) var localPackageURLs: [Int: URL] = [:]
    public private(set) var lastCatalogRefreshError: String?

    // MARK: - Derived Conveniences

    public var pcNativeApps: [PreloadAppDescriptor] {
        availableApps.filter(\.isPCNative)
    }

    public var universalApps: [PreloadAppDescriptor] {
        availableApps.filter { !$0.isPCNative }
    }

    public var queuedBundles: [String] {
        queueItems.filter { $0.status != .failed }.map(\.bundle)
    }

    public var failedBundles: [String] {
        queueItems.filter { $0.status == .failed }.map(\.bundle)
    }

    public var readyForBootCount: Int {
        queueItems.filter { $0.status == .readyForBoot }.count
    }

    public var waitingForOOBECount: Int {
        queueItems.filter { $0.status == .waitingForOOBE }.count
    }

    public var updateAvailableCount: Int {
        availableApps.reduce(into: 0) { count, app in
            if case .updateAvailable = state(for: app.bundle) {
                count += 1
            }
        }
    }

    /// True when the VM has finished booting but HarmonyOS OOBE has not yet completed.
    public var isWaitingForGuestOOBE: Bool {
        isVMConnected && bootCompleted && oobeCompleted == false
    }

    /// True when the guest VM is connected and cleared for `bm install`.
    public var canInstallNow: Bool {
        isVMConnected && bootCompleted && bmsReady && (oobeCompleted ?? true)
    }

    // MARK: - Internal Storage & Persistence Models

    private enum PersistedStatus: String, Codable, Equatable, Sendable {
        case pendingDownload
        case readyForBoot
        case waitingForOOBE
        case failed
    }

    private struct PersistedQueueItem: Codable, Equatable, Sendable {
        let bundle: String
        var status: PersistedStatus
        var failureReason: String?
        let enqueuedAt: Date
        var updatedAt: Date
    }

    private struct PersistedQueueDocument: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let items: [PersistedQueueItem]
    }

    private struct PersistedInstalledCacheDocument: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let observedAt: Date
        let guestAPIVersion: Int?
        let installed: [String: PreloadInstalledRecord]
    }

    public let containerDirectory: URL
    public let sideloadDirectory: URL
    public let catalogCacheDirectory: URL?

    private let extractor: any PreloadPackageExtracting
    private let installTimeoutSeconds: TimeInterval
    private let readinessPollIntervalSeconds: TimeInterval
    private let verifyCachedFilesOnInstall: Bool

    private var queueItems: [PersistedQueueItem] = []
    private var liveProgressByBundle: [String: PreloadAppState] = [:]
    private var activeDriver: (any PreloadSideloadDriver)?
    private var workerTask: Task<Void, Never>?
    private var readinessPollTask: Task<Void, Never>?
    private var stateGeneration: UInt64 = 0
    private var currentWorkerToken: UInt64 = 0
    private var currentPollToken: UInt64 = 0

    public var queueFileURL: URL {
        containerDirectory.appendingPathComponent(Self.queueFilename, isDirectory: false)
    }

    public var installedCacheFileURL: URL {
        containerDirectory.appendingPathComponent(Self.installedCacheFilename, isDirectory: false)
    }

    public var packageCacheRootURL: URL {
        sideloadDirectory.appendingPathComponent(Self.packageCacheDirectoryName, isDirectory: true)
    }

    public var resumePartsRootURL: URL {
        packageCacheRootURL.appendingPathComponent(".parts", isDirectory: true)
    }

    public func packageCacheDirectory(for bundle: String) -> URL {
        packageCacheRootURL.appendingPathComponent(bundle, isDirectory: true)
    }

    // MARK: - Initialization

    public init(
        containerDirectory: URL,
        sideloadDirectory: URL,
        catalogCacheDirectory: URL? = nil,
        firmwareVersion: String? = nil,
        catalogDocument: PreloadCatalogDocument? = nil,
        extractor: (any PreloadPackageExtracting)? = nil,
        installTimeoutSeconds: TimeInterval = PreloadInstallManager.defaultInstallTimeoutSeconds,
        readinessPollIntervalSeconds: TimeInterval = PreloadInstallManager.defaultReadinessPollIntervalSeconds,
        verifyCachedFilesOnInstall: Bool = true
    ) throws {
        self.containerDirectory = containerDirectory
        self.sideloadDirectory = sideloadDirectory
        self.catalogCacheDirectory = catalogCacheDirectory
        self.firmwareVersion = firmwareVersion
        self.extractor = extractor ?? PreloadRangeFetcher()
        self.installTimeoutSeconds = installTimeoutSeconds
        self.readinessPollIntervalSeconds = max(0.01, readinessPollIntervalSeconds)
        self.verifyCachedFilesOnInstall = verifyCachedFilesOnInstall

        if let providedCatalog = catalogDocument {
            try PreloadCatalog.validate(providedCatalog)
            self.catalogDocument = providedCatalog
        } else {
            let loaded = try PreloadCatalog.loadNewestAvailable(cacheDir: catalogCacheDirectory)
            self.catalogDocument = loaded.document
        }

        loadInstalledCacheFromDisk()
        recomputeAvailableApps()
        loadQueueFromDisk()
        rebuildAppStates()
    }

    // MARK: - State Queries

    public func descriptor(for bundle: String) -> PreloadAppDescriptor? {
        availableApps.first { $0.bundle == bundle }
    }

    public func state(for bundle: String) -> PreloadAppState {
        if let transient = liveProgressByBundle[bundle] {
            return transient
        }
        if let queued = queueItems.first(where: { $0.bundle == bundle }) {
            switch queued.status {
            case .pendingDownload:
                return .pendingDownload
            case .readyForBoot:
                return .readyForBoot
            case .waitingForOOBE:
                return .waitingForOOBE
            case .failed:
                return .failed(reason: queued.failureReason ?? "Installation failed")
            }
        }
        if let installed = installedVersions[bundle] {
            if let descriptor = descriptor(for: bundle), descriptor.versionCode > installed.versionCode {
                return .updateAvailable(
                    installedVersionName: installed.versionName,
                    installedVersionCode: installed.versionCode,
                    availableVersionName: descriptor.version,
                    availableVersionCode: descriptor.versionCode
                )
            }
            return .installed(versionName: installed.versionName, versionCode: installed.versionCode)
        }
        return .notInstalled
    }

    // MARK: - Catalog & Local Package Operations

    /// Refreshes the catalog from the remote repository using ETag (`If-None-Match`), keeping
    /// monotonic freshness against bundled and cached copies.
    @discardableResult
    public func refreshCatalog(
        catalogURL: URL? = PreloadCatalog.defaultCatalogURL,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) async -> PreloadCatalogRefreshResult? {
        do {
            let result = try await PreloadCatalog.refreshCatalog(
                catalogURL: catalogURL,
                cacheDir: catalogCacheDirectory,
                sessionConfiguration: sessionConfiguration
            )
            self.catalogDocument = result.document
            self.lastCatalogRefreshError = result.errorDescription
            recomputeAvailableApps()
            rebuildAppStates()
            return result
        } catch {
            self.lastCatalogRefreshError = error.localizedDescription
            return nil
        }
    }

    /// Updates the container's HarmonyOS firmware version string and recomputes compatible apps.
    public func updateFirmwareVersion(_ version: String?) {
        guard firmwareVersion != version else { return }
        firmwareVersion = version
        recomputeAvailableApps()
        rebuildAppStates()
    }

    /// Matches user-selected local `update_full_preload_*.zip` files (or directories) against catalog packages.
    @discardableResult
    public func setLocalPackageURLs(_ urls: [URL]) -> [Int: URL] {
        let matched = PreloadCatalog.matchLocalPackages(at: urls, in: catalogDocument)
        self.localPackageURLs = matched
        return matched
    }

    // MARK: - Queue Control

    /// Enqueues a single app bundle for download and installation.
    public func enqueue(bundle: String) {
        enqueue(bundles: [bundle])
    }

    /// Enqueues multiple app bundles in order, skipping unknown or already up-to-date bundles.
    public func enqueue(bundles: [String]) {
        var changed = false
        let now = Date()

        for bundle in bundles {
            guard let app = descriptor(for: bundle) else { continue }
            if let installed = installedVersions[bundle], installed.versionCode >= app.versionCode {
                continue
            }

            if let idx = queueItems.firstIndex(where: { $0.bundle == bundle }) {
                if queueItems[idx].status == .failed {
                    queueItems[idx].status = nextInitialStatus(for: bundle)
                    queueItems[idx].failureReason = nil
                    queueItems[idx].updatedAt = now
                    changed = true
                }
            } else {
                let item = PersistedQueueItem(
                    bundle: bundle,
                    status: nextInitialStatus(for: bundle),
                    failureReason: nil,
                    enqueuedAt: now,
                    updatedAt: now
                )
                queueItems.append(item)
                changed = true
            }
        }

        if changed {
            persistQueueToDisk()
            rebuildAppStates()
        }
        if !isPaused {
            scheduleProcessing()
        }
        updateReadinessPollerIfNeeded()
    }

    /// Retries a single failed bundle.
    public func retry(bundle: String) {
        guard let idx = queueItems.firstIndex(where: { $0.bundle == bundle }) else {
            enqueue(bundle: bundle)
            return
        }
        queueItems[idx].status = nextInitialStatus(for: bundle)
        queueItems[idx].failureReason = nil
        queueItems[idx].updatedAt = Date()
        persistQueueToDisk()
        rebuildAppStates()
        if !isPaused {
            scheduleProcessing()
        }
        updateReadinessPollerIfNeeded()
    }

    /// Retries every failed bundle currently in the queue.
    public func retryAllFailed() {
        var changed = false
        let now = Date()
        for idx in queueItems.indices where queueItems[idx].status == .failed {
            let bundle = queueItems[idx].bundle
            queueItems[idx].status = nextInitialStatus(for: bundle)
            queueItems[idx].failureReason = nil
            queueItems[idx].updatedAt = now
            changed = true
        }
        if changed {
            persistQueueToDisk()
            rebuildAppStates()
        }
        if !isPaused {
            scheduleProcessing()
        }
        updateReadinessPollerIfNeeded()
    }

    /// Cancels and removes `bundle` from the queue, deleting its cached `.hap`/`.hsp` files and `.z.part` sidecars.
    public func cancel(bundle: String) {
        let wasActive = (activeBundle == bundle)
        queueItems.removeAll { $0.bundle == bundle }
        liveProgressByBundle.removeValue(forKey: bundle)
        persistQueueToDisk()

        if wasActive {
            currentWorkerToken &+= 1
            workerTask?.cancel()
            workerTask = nil
            activeBundle = nil
            activeTransferProgress = nil
            isWorking = false
        }

        removeCachedPackages(for: bundle)
        PreloadRangeFetcher.removeSidecars(forBundle: bundle, in: resumePartsRootURL)
        rebuildAppStates()

        if wasActive && !isPaused {
            scheduleProcessing()
        }
        updateReadinessPollerIfNeeded()
    }

    /// Pauses queue processing, cancelling any in-flight download while preserving resumable `.z.part` sidecars.
    public func pause() {
        guard !isPaused else { return }
        isPaused = true
        currentWorkerToken &+= 1
        workerTask?.cancel()
        workerTask = nil
        activeBundle = nil
        activeTransferProgress = nil
        isWorking = false
        liveProgressByBundle.removeAll()
        rebuildAppStates()
    }

    /// Resumes queue processing from the current persisted state and any `.z.part` sidecars on disk.
    public func resume() {
        guard isPaused else {
            scheduleProcessing()
            return
        }
        isPaused = false
        rebuildAppStates()
        scheduleProcessing()
        updateReadinessPollerIfNeeded()
    }

    /// Wipes queue state, installed version cache, cached `.hap`/`.hsp` packages, and `.z.part` sidecars.
    ///
    /// Must be invoked during Reset to Factory State or Erase & Reinstall so stale badges or
    /// cached packages never carry over into a freshly provisioned container.
    public func clearForFactoryReset() {
        stateGeneration &+= 1
        currentWorkerToken &+= 1
        currentPollToken &+= 1
        workerTask?.cancel()
        workerTask = nil
        readinessPollTask?.cancel()
        readinessPollTask = nil

        activeBundle = nil
        activeTransferProgress = nil
        isWorking = false
        isPaused = false
        queueItems.removeAll()
        liveProgressByBundle.removeAll()
        installedVersions.removeAll()
        installedCacheObservedAt = nil

        let fm = FileManager.default
        try? fm.removeItem(at: queueFileURL)
        try? fm.removeItem(at: installedCacheFileURL)
        try? fm.removeItem(at: packageCacheRootURL)

        rebuildAppStates()
    }

    // MARK: - VM Sideload Session Lifecycle

    /// Attaches a live `SideloadCoordinator` + `SideloadSession` once the guest daemon connects.
    public func attachSideloadSession(
        coordinator: SideloadCoordinator,
        session: SideloadSession
    ) {
        attachDriver(LivePreloadSideloadDriver(coordinator: coordinator, session: session))
    }

    /// Attaches a `PreloadSideloadDriver`, queries guest readiness (`ping`) and installed versions,
    /// and starts draining eligible queued apps once `bootCompleted && bmsReady && oobeCompleted`.
    public func attachDriver(_ driver: any PreloadSideloadDriver) {
        activeDriver = driver
        isVMConnected = true
        bootCompleted = false
        bmsReady = false
        oobeCompleted = nil
        rebuildAppStates()

        readinessPollTask?.cancel()
        currentPollToken &+= 1
        let pollToken = currentPollToken
        let generation = stateGeneration
        readinessPollTask = Task { [weak self] in
            await self?.runReadinessMonitor(expectedGeneration: generation, pollToken: pollToken)
        }
    }

    /// Detaches the active guest driver when the VM stops or disconnects.
    ///
    /// Cached packages in `readyForBoot` remain safely on disk for instant installation on next boot,
    /// and any `waitingForOOBE` items revert to `readyForBoot` until the next boot.
    public func detachSession() {
        activeDriver = nil
        isVMConnected = false
        bootCompleted = false
        bmsReady = false
        oobeCompleted = nil

        currentPollToken &+= 1
        readinessPollTask?.cancel()
        readinessPollTask = nil

        var changed = false
        let now = Date()
        for idx in queueItems.indices where queueItems[idx].status == .waitingForOOBE {
            queueItems[idx].status = .readyForBoot
            queueItems[idx].updatedAt = now
            changed = true
        }
        if changed {
            persistQueueToDisk()
        }
        rebuildAppStates()
    }

    /// Performs a single guest `ping` and refreshes `bootCompleted`, `bmsReady`, `apiVersion`,
    /// `oobeCompleted`, and (once boot is ready) installed bundle versions.
    @discardableResult
    public func pollGuestStatusNow() async -> PreloadGuestStatus? {
        guard let driver = activeDriver else { return nil }
        let generation = stateGeneration
        do {
            let status = try await driver.ping(timeoutSeconds: 15.0)
            guard generation == stateGeneration, activeDriver != nil else { return nil }
            await applyGuestStatus(status, driver: driver, expectedGeneration: generation)
            return status
        } catch let err as SideloadError where err == .notConnected {
            if generation == stateGeneration {
                detachSession()
            }
            return nil
        } catch {
            return nil
        }
    }

    /// Refreshes live installed versions for all cataloged PC bundles from the running guest.
    public func refreshInstalledVersions() async {
        guard let driver = activeDriver, bootCompleted && bmsReady else { return }
        let generation = stateGeneration
        let targetBundles = availableApps.map(\.bundle)
        guard !targetBundles.isEmpty else { return }

        do {
            let versions = try await driver.listInstalledVersions(bundles: targetBundles, timeoutSeconds: 60.0)
            guard generation == stateGeneration, activeDriver != nil else { return }
            installedVersions = versions
            installedCacheObservedAt = Date()
            persistInstalledCacheToDisk()
            pruneAlreadyInstalledQueueItems()
            rebuildAppStates()
        } catch {
            // Preserve the last known snapshot when a transient query fails.
        }
    }

    /// Waits for the currently running queue worker (if any) to settle. Useful for deterministic testing.
    public func waitUntilIdle() async {
        while let task = workerTask {
            await task.value
            if workerTask == nil {
                break
            }
        }
    }

    // MARK: - Internal Readiness Monitoring

    private func updateReadinessPollerIfNeeded() {
        guard isVMConnected, activeDriver != nil else { return }
        if !canInstallNow && readinessPollTask == nil {
            currentPollToken &+= 1
            let pollToken = currentPollToken
            let generation = stateGeneration
            readinessPollTask = Task { [weak self] in
                await self?.runReadinessMonitor(expectedGeneration: generation, pollToken: pollToken)
            }
        }
    }

    private func runReadinessMonitor(expectedGeneration: UInt64, pollToken: UInt64) async {
        var refreshedInstalledOnce = false
        while !Task.isCancelled
            && expectedGeneration == stateGeneration
            && pollToken == currentPollToken
            && activeDriver != nil
        {
            if let status = await pollGuestStatusNow() {
                guard expectedGeneration == stateGeneration && pollToken == currentPollToken else {
                    return
                }
                if status.isBootReady && !refreshedInstalledOnce {
                    refreshedInstalledOnce = true
                    await refreshInstalledVersions()
                }
                if status.canInstallPreloadApps {
                    if !isPaused {
                        scheduleProcessing()
                    }
                    if pollToken == currentPollToken {
                        readinessPollTask = nil
                    }
                    return
                }
            } else if activeDriver == nil {
                if pollToken == currentPollToken {
                    readinessPollTask = nil
                }
                return
            }

            let sleepNs = UInt64(readinessPollIntervalSeconds * 1_000_000_000)
            try? await Task.sleep(nanoseconds: sleepNs)
        }
        if expectedGeneration == stateGeneration && pollToken == currentPollToken {
            readinessPollTask = nil
        }
    }

    private func applyGuestStatus(
        _ status: PreloadGuestStatus,
        driver: any PreloadSideloadDriver,
        expectedGeneration: UInt64
    ) async {
        bootCompleted = status.bootCompleted
        bmsReady = status.bmsReady
        oobeCompleted = status.oobeCompleted

        if let api = status.apiVersion, api > 0, api != guestAPIVersion {
            guestAPIVersion = api
            persistInstalledCacheToDisk()
            recomputeAvailableApps()
        }

        // Update readyForBoot <-> waitingForOOBE state transitions cleanly.
        var queueChanged = false
        let now = Date()
        if status.ok && status.bootCompleted && status.oobeCompleted == false {
            for idx in queueItems.indices where queueItems[idx].status == .readyForBoot {
                queueItems[idx].status = .waitingForOOBE
                queueItems[idx].updatedAt = now
                queueChanged = true
            }
        } else if status.canInstallPreloadApps {
            for idx in queueItems.indices where queueItems[idx].status == .waitingForOOBE {
                queueItems[idx].status = .readyForBoot
                queueItems[idx].updatedAt = now
                queueChanged = true
            }
        }

        if queueChanged {
            persistQueueToDisk()
        }
        rebuildAppStates()

        if status.canInstallPreloadApps && !isPaused {
            scheduleProcessing()
        } else if !isPaused && queueItems.contains(where: { $0.status == .pendingDownload }) {
            // Keep pre-downloading & caching while booting or waiting on HarmonyOS OOBE.
            scheduleProcessing()
        }
        _ = driver
        _ = expectedGeneration
    }

    // MARK: - Serial Queue Worker

    private func scheduleProcessing() {
        guard !isPaused else { return }
        guard workerTask == nil else { return }
        guard nextActionableBundle() != nil else { return }

        currentWorkerToken &+= 1
        let workerToken = currentWorkerToken
        let generation = stateGeneration
        isWorking = true
        workerTask = Task { [weak self] in
            await self?.runWorkerLoop(expectedGeneration: generation, workerToken: workerToken)
        }
    }

    private func nextActionableBundle() -> String? {
        if canInstallNow {
            return queueItems.first(where: { item in
                item.status == .pendingDownload
                    || item.status == .readyForBoot
                    || item.status == .waitingForOOBE
            })?.bundle
        }
        return queueItems.first(where: { $0.status == .pendingDownload })?.bundle
    }

    private func runWorkerLoop(expectedGeneration: UInt64, workerToken: UInt64) async {
        defer {
            if expectedGeneration == stateGeneration && workerToken == currentWorkerToken {
                workerTask = nil
                activeBundle = nil
                activeTransferProgress = nil
                isWorking = false
                liveProgressByBundle.removeAll()
                rebuildAppStates()
            }
        }

        while !Task.isCancelled
            && !isPaused
            && expectedGeneration == stateGeneration
            && workerToken == currentWorkerToken
        {
            guard let bundle = nextActionableBundle() else {
                break
            }
            guard let app = descriptor(for: bundle) else {
                markItemFailed(bundle: bundle, reason: "App '\(bundle)' is no longer available in the catalog.")
                continue
            }

            activeBundle = bundle
            activeTransferProgress = nil

            let currentStatus = queueItems.first(where: { $0.bundle == bundle })?.status
            guard let currentStatus else { continue }

            // Stage 1: Download & SHA-256 verify into `<sideloadDir>/preload-cache/<bundle>/` if needed.
            if currentStatus == .pendingDownload {
                let downloadedOK = await downloadAndCache(
                    app: app,
                    expectedGeneration: expectedGeneration,
                    workerToken: workerToken
                )
                if Task.isCancelled || isPaused || expectedGeneration != stateGeneration || workerToken != currentWorkerToken {
                    break
                }
                if !downloadedOK {
                    // Failure isolated to this bundle; proceed to remaining queued apps.
                    continue
                }
            }

            // Re-check queue membership in case the user cancelled this bundle during download.
            guard queueItems.contains(where: { $0.bundle == bundle }),
                  expectedGeneration == stateGeneration,
                  workerToken == currentWorkerToken,
                  !Task.isCancelled,
                  !isPaused
            else {
                continue
            }

            // Stage 2: Either hold in `readyForBoot` / `waitingForOOBE` or install now if guest is ready.
            if !canInstallNow {
                let waitingStatus: PersistedStatus = isWaitingForGuestOOBE ? .waitingForOOBE : .readyForBoot
                setItemStatus(bundle: bundle, status: waitingStatus, failureReason: nil)
                liveProgressByBundle.removeValue(forKey: bundle)
                rebuildAppStates()
                continue
            }

            // Stage 3: Install cached verified files into running HarmonyOS guest.
            await installCachedApp(app: app, expectedGeneration: expectedGeneration, workerToken: workerToken)
            if expectedGeneration != stateGeneration || workerToken != currentWorkerToken || Task.isCancelled || isPaused {
                break
            }
        }
    }

    private func downloadAndCache(
        app: PreloadAppDescriptor,
        expectedGeneration: UInt64,
        workerToken: UInt64
    ) async -> Bool {
        let bundle = app.bundle
        let cacheDir = packageCacheDirectory(for: bundle)
        let localZip = localPackageURLs[app.packageIndex]

        liveProgressByBundle[bundle] = .downloading(progress: 0)
        rebuildAppStates()

        func cleanupAbandonedBundleIfNeeded() {
            let wasReset = (expectedGeneration != stateGeneration)
            let wasRemoved = !queueItems.contains(where: { $0.bundle == bundle })
            guard wasReset || wasRemoved else { return }
            removeCachedPackages(for: bundle)
            PreloadRangeFetcher.removeSidecars(forBundle: bundle, in: resumePartsRootURL)
            if wasReset && queueItems.isEmpty {
                removeEmptyCacheDirectoriesIfPossible()
            }
        }

        do {
            _ = try await extractor.extract(
                app: app,
                to: cacheDir,
                localPackageURL: localZip,
                resumeDirectory: resumePartsRootURL,
                keepResumeSidecarsOnInterruption: true,
                onProgress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self,
                              expectedGeneration == self.stateGeneration,
                              workerToken == self.currentWorkerToken,
                              self.activeBundle == bundle
                        else {
                            return
                        }
                        self.activeTransferProgress = progress
                        switch progress.phase {
                        case .downloading, .inflating:
                            self.liveProgressByBundle[bundle] = .downloading(progress: progress.fractionCompleted)
                        case .unpacking, .verifying:
                            self.liveProgressByBundle[bundle] = .verifying
                        }
                        self.rebuildAppStates()
                    }
                }
            )

            guard expectedGeneration == stateGeneration && workerToken == currentWorkerToken else {
                cleanupAbandonedBundleIfNeeded()
                return false
            }

            // If cancelled while finishing extraction, clean up cache and sidecars immediately.
            guard queueItems.contains(where: { $0.bundle == bundle }) else {
                cleanupAbandonedBundleIfNeeded()
                return false
            }

            let postDownloadStatus: PersistedStatus = isWaitingForGuestOOBE ? .waitingForOOBE : .readyForBoot
            setItemStatus(bundle: bundle, status: postDownloadStatus, failureReason: nil)
            liveProgressByBundle.removeValue(forKey: bundle)
            activeTransferProgress = nil
            rebuildAppStates()
            return true
        } catch let err as PreloadExtractionError where err == .cancelled {
            if expectedGeneration == stateGeneration && workerToken == currentWorkerToken {
                liveProgressByBundle.removeValue(forKey: bundle)
                activeTransferProgress = nil
                rebuildAppStates()
            }
            cleanupAbandonedBundleIfNeeded()
            return false
        } catch is CancellationError {
            if expectedGeneration == stateGeneration && workerToken == currentWorkerToken {
                liveProgressByBundle.removeValue(forKey: bundle)
                activeTransferProgress = nil
                rebuildAppStates()
            }
            cleanupAbandonedBundleIfNeeded()
            return false
        } catch {
            cleanupAbandonedBundleIfNeeded()
            guard expectedGeneration == stateGeneration && workerToken == currentWorkerToken else {
                return false
            }
            liveProgressByBundle.removeValue(forKey: bundle)
            activeTransferProgress = nil
            markItemFailed(bundle: bundle, reason: error.localizedDescription)
            return false
        }
    }

    private func installCachedApp(
        app: PreloadAppDescriptor,
        expectedGeneration: UInt64,
        workerToken: UInt64
    ) async {
        let bundle = app.bundle
        guard let driver = activeDriver, canInstallNow else {
            let waitingStatus: PersistedStatus = isWaitingForGuestOOBE ? .waitingForOOBE : .readyForBoot
            setItemStatus(bundle: bundle, status: waitingStatus, failureReason: nil)
            rebuildAppStates()
            return
        }

        let cacheDir = packageCacheDirectory(for: bundle)
        let cachedFiles: [URL]

        // Always re-verify SHA-256 of cached `.hap`/`.hsp` files before handing them to `bm install`.
        liveProgressByBundle[bundle] = .verifying
        rebuildAppStates()

        do {
            if verifyCachedFilesOnInstall {
                cachedFiles = try PreloadRangeFetcher.verifyCachedDirectory(cacheDir, matching: app)
            } else {
                cachedFiles = try listCachedPackageFiles(in: cacheDir, matching: app)
            }
        } catch {
            // Cache missing or corrupted: clean and re-download once before failing.
            removeCachedPackages(for: bundle)
            setItemStatus(bundle: bundle, status: .pendingDownload, failureReason: nil)
            liveProgressByBundle.removeValue(forKey: bundle)
            rebuildAppStates()

            let redownloaded = await downloadAndCache(
                app: app,
                expectedGeneration: expectedGeneration,
                workerToken: workerToken
            )
            guard redownloaded,
                  expectedGeneration == stateGeneration,
                  workerToken == currentWorkerToken,
                  !Task.isCancelled,
                  !isPaused
            else {
                return
            }
            do {
                cachedFiles = verifyCachedFilesOnInstall
                    ? try PreloadRangeFetcher.verifyCachedDirectory(cacheDir, matching: app)
                    : try listCachedPackageFiles(in: cacheDir, matching: app)
            } catch {
                markItemFailed(bundle: bundle, reason: error.localizedDescription)
                return
            }
        }

        guard let activeDriver = self.activeDriver, canInstallNow else {
            let waitingStatus: PersistedStatus = isWaitingForGuestOOBE ? .waitingForOOBE : .readyForBoot
            setItemStatus(bundle: bundle, status: waitingStatus, failureReason: nil)
            liveProgressByBundle.removeValue(forKey: bundle)
            rebuildAppStates()
            return
        }

        liveProgressByBundle[bundle] = .installing
        rebuildAppStates()

        do {
            let result = try await activeDriver.installPackages(
                urls: cachedFiles,
                bundleName: bundle,
                timeoutSeconds: installTimeoutSeconds,
                onProgress: nil
            )

            guard expectedGeneration == stateGeneration && workerToken == currentWorkerToken else { return }
            liveProgressByBundle.removeValue(forKey: bundle)

            if result.ok && result.installed {
                // Confirmed install success: delete staged cache and record installed version atomically.
                removeCachedPackages(for: bundle)
                PreloadRangeFetcher.removeSidecars(forBundle: bundle, in: resumePartsRootURL)
                queueItems.removeAll { $0.bundle == bundle }
                persistQueueToDisk()

                installedVersions[bundle] = PreloadInstalledRecord(
                    versionCode: app.versionCode,
                    versionName: app.version
                )
                installedCacheObservedAt = Date()
                persistInstalledCacheToDisk()
                rebuildAppStates()

                // Best-effort live confirmation from guest BMS for exact installed version.
                if let confirmed = try? await activeDriver.listInstalledVersions(
                    bundles: [bundle],
                    timeoutSeconds: 30.0
                ), let record = confirmed[bundle], expectedGeneration == stateGeneration {
                    installedVersions[bundle] = record
                    installedCacheObservedAt = Date()
                    persistInstalledCacheToDisk()
                    rebuildAppStates()
                }
                return
            }

            // Install rejected by guest: isolate failure to this bundle so remaining apps still proceed.
            let reason = formatInstallFailureReason(result: result, bundle: bundle)
            markItemFailed(bundle: bundle, reason: reason)
        } catch let err as SideloadError {
            guard expectedGeneration == stateGeneration else { return }
            liveProgressByBundle.removeValue(forKey: bundle)

            switch err {
            case .notConnected:
                // Preserve verified files in `preload-cache/<bundle>/` for next boot!
                setItemStatus(bundle: bundle, status: .readyForBoot, failureReason: nil)
                detachSession()
            case .timeout:
                // Check whether the guest went away mid-install; if disconnected, preserve `readyForBoot`.
                if (try? await driver.ping(timeoutSeconds: 5.0)) == nil {
                    setItemStatus(bundle: bundle, status: .readyForBoot, failureReason: nil)
                    detachSession()
                } else {
                    markItemFailed(bundle: bundle, reason: err.localizedDescription)
                }
            case .signatureConflict(_, let output):
                let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
                let msg = detail.isEmpty
                    ? "Already installed with a different signature. Uninstall the existing app in HarmonyOS and retry."
                    : "Already installed with a different signature. Uninstall the existing app in HarmonyOS and retry. (\(detail))"
                markItemFailed(bundle: bundle, reason: msg)
            default:
                markItemFailed(bundle: bundle, reason: err.localizedDescription)
            }
        } catch {
            guard expectedGeneration == stateGeneration else { return }
            liveProgressByBundle.removeValue(forKey: bundle)
            markItemFailed(bundle: bundle, reason: error.localizedDescription)
        }
    }

    // MARK: - Helpers & Persistence

    private func formatInstallFailureReason(result: SideloadInstallResult, bundle: String) -> String {
        if result.signatureConflict {
            let detail = result.bmOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty {
                return "Already installed with a different signature. Uninstall the existing copy of \(bundle) in HarmonyOS and retry."
            }
            return "Already installed with a different signature. Uninstall the existing copy in HarmonyOS and retry. (\(detail))"
        }
        if !result.error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return result.error.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !result.bmOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return result.bmOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "HarmonyOS failed to install \(bundle)."
    }

    private func listCachedPackageFiles(in directory: URL, matching app: PreloadAppDescriptor) throws -> [URL] {
        let fm = FileManager.default
        var urls: [URL] = []
        urls.reserveCapacity(app.files.count)
        for filename in app.files.keys.sorted() {
            let fileURL = directory.appendingPathComponent(filename, isDirectory: false)
            guard fm.fileExists(atPath: fileURL.path) else {
                throw PreloadExtractionError.missingExtractedFile(filename)
            }
            urls.append(fileURL)
        }
        return urls
    }

    private func nextInitialStatus(for bundle: String) -> PersistedStatus {
        guard let app = descriptor(for: bundle) else { return .pendingDownload }
        let cacheDir = packageCacheDirectory(for: bundle)
        let hasAllFiles = app.files.keys.allSatisfy { filename in
            FileManager.default.fileExists(atPath: cacheDir.appendingPathComponent(filename).path)
        }
        if hasAllFiles {
            return isWaitingForGuestOOBE ? .waitingForOOBE : .readyForBoot
        }
        return .pendingDownload
    }

    private func setItemStatus(bundle: String, status: PersistedStatus, failureReason: String?) {
        guard let idx = queueItems.firstIndex(where: { $0.bundle == bundle }) else { return }
        queueItems[idx].status = status
        queueItems[idx].failureReason = failureReason
        queueItems[idx].updatedAt = Date()
        persistQueueToDisk()
    }

    private func markItemFailed(bundle: String, reason: String) {
        liveProgressByBundle.removeValue(forKey: bundle)
        if let idx = queueItems.firstIndex(where: { $0.bundle == bundle }) {
            queueItems[idx].status = .failed
            queueItems[idx].failureReason = reason
            queueItems[idx].updatedAt = Date()
            persistQueueToDisk()
        }
        rebuildAppStates()
    }

    private func removeCachedPackages(for bundle: String) {
        try? FileManager.default.removeItem(at: packageCacheDirectory(for: bundle))
    }

    private func removeEmptyCacheDirectoriesIfPossible() {
        let fm = FileManager.default
        if let partsContents = try? fm.contentsOfDirectory(atPath: resumePartsRootURL.path), partsContents.isEmpty {
            try? fm.removeItem(at: resumePartsRootURL)
        }
        if let cacheContents = try? fm.contentsOfDirectory(atPath: packageCacheRootURL.path), cacheContents.isEmpty {
            try? fm.removeItem(at: packageCacheRootURL)
        }
    }

    private func recomputeAvailableApps() {
        availableApps = PreloadCatalog.compatibleApps(
            from: catalogDocument,
            deviceType: PreloadCatalog.defaultDeviceType,
            firmwareVersion: firmwareVersion,
            guestAPIVersion: guestAPIVersion
        )
    }

    private func pruneAlreadyInstalledQueueItems() {
        var changed = false
        queueItems.removeAll { item in
            guard let installed = installedVersions[item.bundle],
                  let app = descriptor(for: item.bundle),
                  installed.versionCode >= app.versionCode
            else {
                return false
            }
            removeCachedPackages(for: item.bundle)
            PreloadRangeFetcher.removeSidecars(forBundle: item.bundle, in: resumePartsRootURL)
            changed = true
            return true
        }
        if changed {
            persistQueueToDisk()
        }
    }

    private func rebuildAppStates() {
        var updated: [String: PreloadAppState] = [:]
        updated.reserveCapacity(availableApps.count + queueItems.count)
        for app in availableApps {
            updated[app.bundle] = state(for: app.bundle)
        }
        for item in queueItems where updated[item.bundle] == nil {
            updated[item.bundle] = state(for: item.bundle)
        }
        appStates = updated
    }

    private func loadQueueFromDisk() {
        guard let data = try? Data(contentsOf: queueFileURL) else {
            queueItems = []
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let doc = try? decoder.decode(PersistedQueueDocument.self, from: data),
              doc.schemaVersion == 1
        else {
            queueItems = []
            return
        }

        let fm = FileManager.default
        var reconciled: [PersistedQueueItem] = []
        var needsSave = false

        for var item in doc.items {
            guard PreloadCatalog.isValidIdentifier(item.bundle) else {
                needsSave = true
                continue
            }
            if let installed = installedVersions[item.bundle],
               let app = descriptor(for: item.bundle),
               installed.versionCode >= app.versionCode
            {
                removeCachedPackages(for: item.bundle)
                needsSave = true
                continue
            }

            if item.status == .waitingForOOBE {
                item.status = .readyForBoot
                needsSave = true
            }

            if item.status == .readyForBoot {
                let cacheDir = packageCacheDirectory(for: item.bundle)
                let allPresent: Bool
                if let app = descriptor(for: item.bundle) {
                    allPresent = app.files.keys.allSatisfy {
                        fm.fileExists(atPath: cacheDir.appendingPathComponent($0).path)
                    }
                } else {
                    allPresent = false
                }
                if !allPresent {
                    item.status = .pendingDownload
                    needsSave = true
                }
            }

            reconciled.append(item)
        }

        queueItems = reconciled
        if needsSave {
            persistQueueToDisk()
        }
    }

    private func persistQueueToDisk() {
        do {
            try FileManager.default.createDirectory(at: containerDirectory, withIntermediateDirectories: true)
            let doc = PersistedQueueDocument(schemaVersion: 1, items: queueItems)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(doc)
            try data.write(to: queueFileURL, options: .atomic)
        } catch {
            // Queue file persistence is retried on the next state transition.
        }
    }

    private func loadInstalledCacheFromDisk() {
        guard let data = try? Data(contentsOf: installedCacheFileURL) else {
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let doc = try? decoder.decode(PersistedInstalledCacheDocument.self, from: data),
              doc.schemaVersion == 1
        else {
            return
        }
        installedVersions = doc.installed
        installedCacheObservedAt = doc.observedAt
        if let api = doc.guestAPIVersion, api > 0 {
            guestAPIVersion = api
        }
    }

    private func persistInstalledCacheToDisk() {
        do {
            try FileManager.default.createDirectory(at: containerDirectory, withIntermediateDirectories: true)
            let doc = PersistedInstalledCacheDocument(
                schemaVersion: 1,
                observedAt: installedCacheObservedAt ?? Date(),
                guestAPIVersion: guestAPIVersion,
                installed: installedVersions
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(doc)
            try data.write(to: installedCacheFileURL, options: .atomic)
        } catch {
            // Best-effort offline cache update.
        }
    }
}
