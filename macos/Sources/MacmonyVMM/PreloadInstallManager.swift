import Foundation
import MacmonySideload
import Observation

/// Per-app lifecycle state exposed by `PreloadInstallManager` for UI and CLI observers.
public enum PreloadAppState: Equatable, Sendable {
    case notInstalled
    case queued
    case downloading(progress: Double, bytesReceived: Int64, totalBytes: Int64)
    case verifying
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

    /// True when the guest desktop is ready to accept online app installations.
    public var isDesktopReady: Bool {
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

/// Observable online-only installer for Huawei preinstalled HarmonyOS PC apps.
///
/// Key guarantees:
/// - **Hard online gate**: `enqueue` and `retry` strictly require `isDesktopReady`
///   (`isVMConnected && bootCompleted && bmsReady && (oobeCompleted ?? true)`). When the VM is
///   stopped, booting, or still in HarmonyOS OOBE, install requests are ignored.
/// - **Single continuous sequential pipeline**: one app at a time downloads (or extracts from an
///   attached local `.zip`) into a per-install temporary directory, verifies SHA-256 checksums,
///   installs via `SideloadCoordinator` (`allowLocalResign: false`, 300s timeout), refreshes
///   installed versions, and immediately deletes the temporary directory in `defer`.
/// - **Zero persistent install queue**: no queue file or downloaded package cache is retained across
///   VM stops or app launches. Only the lightweight last-observed installed-versions snapshot
///   (`<containerDir>/preload-installed-cache.json`) is stored and wiped on `clearForFactoryReset()`.
/// - **Clean abort on disconnect**: `detachSession()` cancels any active transfer/install, clears the
///   in-memory queue, deletes temporary staging files, and resets guest readiness state.
@MainActor
@Observable
public final class PreloadInstallManager {
    public nonisolated static let installedCacheFilename = "preload-installed-cache.json"
    public nonisolated static let stagingDirectoryName = "preload-tmp"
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
        pendingBundles
    }

    public var failedBundles: [String] {
        failedOrder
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

    /// True when the guest VM is connected, booted, BMS is ready, and OOBE has completed.
    public var isDesktopReady: Bool {
        isVMConnected && bootCompleted && bmsReady && (oobeCompleted ?? true)
    }

    // MARK: - Internal Storage

    private struct PersistedInstalledCacheDocument: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let observedAt: Date
        let guestAPIVersion: Int?
        let installed: [String: PreloadInstalledRecord]
    }

    public let containerDirectory: URL
    public let sideloadDirectory: URL
    public let catalogCacheDirectory: URL?

    @ObservationIgnored private let extractor: any PreloadPackageExtracting
    @ObservationIgnored private let installTimeoutSeconds: TimeInterval
    @ObservationIgnored private let readinessPollIntervalSeconds: TimeInterval

    private var pendingBundles: [String] = []
    private var failedOrder: [String] = []
    private var failedReasons: [String: String] = [:]
    private var liveProgressByBundle: [String: PreloadAppState] = [:]

    @ObservationIgnored private var activeDriver: (any PreloadSideloadDriver)?
    @ObservationIgnored private weak var attachedSideloadSession: SideloadSession?
    @ObservationIgnored private var workerTask: Task<Void, Never>?
    @ObservationIgnored private var activeWorkerTasks: [UInt64: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeTempDirectoryURL: URL?
    @ObservationIgnored private var readinessPollTask: Task<Void, Never>?
    @ObservationIgnored private var stateGeneration: UInt64 = 0
    @ObservationIgnored private var currentWorkerToken: UInt64 = 0
    @ObservationIgnored private var currentPollToken: UInt64 = 0

    public var installedCacheFileURL: URL {
        containerDirectory.appendingPathComponent(Self.installedCacheFilename, isDirectory: false)
    }

    public var stagingRootURL: URL {
        sideloadDirectory.appendingPathComponent(Self.stagingDirectoryName, isDirectory: true)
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
        readinessPollIntervalSeconds: TimeInterval = PreloadInstallManager.defaultReadinessPollIntervalSeconds
    ) throws {
        self.containerDirectory = containerDirectory
        self.sideloadDirectory = sideloadDirectory
        self.catalogCacheDirectory = catalogCacheDirectory
        self.firmwareVersion = firmwareVersion
        self.extractor = extractor ?? PreloadRangeFetcher()
        self.installTimeoutSeconds = installTimeoutSeconds
        self.readinessPollIntervalSeconds = max(0.01, readinessPollIntervalSeconds)

        if let providedCatalog = catalogDocument {
            try PreloadCatalog.validate(providedCatalog)
            self.catalogDocument = providedCatalog
        } else {
            let loaded = try PreloadCatalog.loadNewestAvailable(cacheDir: catalogCacheDirectory)
            self.catalogDocument = loaded.document
        }

        // Remove any orphaned temporary staging directory left behind by a prior crash.
        try? FileManager.default.removeItem(at: sideloadDirectory.appendingPathComponent(Self.stagingDirectoryName, isDirectory: true))

        loadInstalledCacheFromDisk()
        recomputeAvailableApps()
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
        if pendingBundles.contains(bundle) {
            return .queued
        }
        if let reason = failedReasons[bundle] {
            return .failed(reason: reason)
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

    // MARK: - Online-Only Queue Control

    /// Enqueues a single app bundle for immediate online download, verification, and installation.
    /// Strictly ignored unless `isDesktopReady` is true.
    public func enqueue(bundle: String) {
        enqueue(bundles: [bundle])
    }

    /// Enqueues multiple app bundles for sequential online installation, skipping unknown or
    /// already up-to-date bundles. Strictly ignored unless `isDesktopReady` is true.
    public func enqueue(bundles: [String]) {
        guard isDesktopReady, activeDriver != nil else { return }

        var changed = false
        for bundle in bundles {
            guard let app = descriptor(for: bundle) else { continue }
            if let installed = installedVersions[bundle], installed.versionCode >= app.versionCode {
                continue
            }
            if pendingBundles.contains(bundle) {
                continue
            }
            if failedReasons.removeValue(forKey: bundle) != nil {
                failedOrder.removeAll { $0 == bundle }
            }
            pendingBundles.append(bundle)
            changed = true
        }

        if changed {
            rebuildAppStates()
            scheduleProcessing()
        }
    }

    /// Retries a single failed bundle when `isDesktopReady` is true.
    public func retry(bundle: String) {
        guard isDesktopReady, activeDriver != nil else { return }
        failedReasons.removeValue(forKey: bundle)
        failedOrder.removeAll { $0 == bundle }
        enqueue(bundle: bundle)
    }

    /// Retries every failed bundle currently tracked when `isDesktopReady` is true.
    public func retryAllFailed() {
        guard isDesktopReady, activeDriver != nil else { return }
        let bundles = failedOrder
        guard !bundles.isEmpty else { return }
        failedOrder.removeAll()
        failedReasons.removeAll()
        enqueue(bundles: bundles)
    }

    /// Clears all failed entries without affecting active or pending installations.
    public func clearFailed() {
        guard !failedOrder.isEmpty || !failedReasons.isEmpty else { return }
        failedOrder.removeAll()
        failedReasons.removeAll()
        rebuildAppStates()
    }

    /// Cancels and removes `bundle` from the queue or failed list, immediately cleaning up any
    /// temporary staging files if it was the active installation.
    public func cancel(bundle: String) {
        let wasActive = (activeBundle == bundle)
        pendingBundles.removeAll { $0 == bundle }
        failedOrder.removeAll { $0 == bundle }
        failedReasons.removeValue(forKey: bundle)
        liveProgressByBundle.removeValue(forKey: bundle)

        if wasActive {
            currentWorkerToken &+= 1
            workerTask?.cancel()
            workerTask = nil
            if let tempDir = activeTempDirectoryURL {
                activeTempDirectoryURL = nil
                cleanupTempDirectory(tempDir)
            }
            activeBundle = nil
            activeTransferProgress = nil
            isWorking = false
        }

        rebuildAppStates()

        if wasActive && isDesktopReady {
            scheduleProcessing()
        }
    }

    /// Wipes in-memory queue state, installed version snapshot, and any temporary staging files.
    ///
    /// Must be invoked during Reset to Factory State or Erase & Reinstall so stale badges never
    /// carry over into a freshly provisioned container.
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
        activeTempDirectoryURL = nil
        isWorking = false
        pendingBundles.removeAll()
        failedOrder.removeAll()
        failedReasons.removeAll()
        liveProgressByBundle.removeAll()
        installedVersions.removeAll()
        installedCacheObservedAt = nil

        let fm = FileManager.default
        try? fm.removeItem(at: installedCacheFileURL)
        try? fm.removeItem(at: stagingRootURL)

        rebuildAppStates()
    }

    // MARK: - VM Sideload Session Lifecycle

    /// Attaches a live `SideloadCoordinator` + `SideloadSession` once the guest daemon connects.
    /// Idempotent when called repeatedly with the same already-attached `SideloadSession`.
    public func attachSideloadSession(
        coordinator: SideloadCoordinator,
        session: SideloadSession
    ) {
        if isVMConnected && attachedSideloadSession === session {
            return
        }
        attachDriver(LivePreloadSideloadDriver(coordinator: coordinator, session: session))
        attachedSideloadSession = session
    }

    /// Attaches a `PreloadSideloadDriver` and runs the lightweight `ping()` readiness watcher
    /// until `isDesktopReady` becomes true (or `detachSession()` is called).
    public func attachDriver(_ driver: any PreloadSideloadDriver) {
        abortActiveWorkAndResetReadiness()

        activeDriver = driver
        isVMConnected = true
        rebuildAppStates()

        currentPollToken &+= 1
        let pollToken = currentPollToken
        let generation = stateGeneration
        readinessPollTask = Task { [weak self] in
            await self?.runReadinessMonitor(expectedGeneration: generation, pollToken: pollToken)
        }
    }

    /// Detaches the active guest driver when the VM stops or disconnects:
    /// immediately cancels any active download/install task, clears the pending and failed queue,
    /// cleans up temporary staging files, and resets guest readiness state.
    public func detachSession() {
        abortActiveWorkAndResetReadiness()
        rebuildAppStates()
    }

    /// Performs a single guest `ping` and refreshes `bootCompleted`, `bmsReady`, `apiVersion`,
    /// and `oobeCompleted`.
    @discardableResult
    public func pollGuestStatusNow() async -> PreloadGuestStatus? {
        guard let driver = activeDriver else { return nil }
        let generation = stateGeneration
        do {
            let status = try await driver.ping(timeoutSeconds: 15.0)
            guard generation == stateGeneration, activeDriver != nil else { return nil }
            applyGuestStatus(status)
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
            pruneAlreadyInstalledPendingItems()
            rebuildAppStates()
        } catch {
            // Preserve the last known snapshot when a transient query fails.
        }
    }

    /// Waits for all active and unwinding worker tasks to settle cleanly. Useful for deterministic testing.
    public func waitUntilIdle() async {
        while true {
            let tasks = Array(activeWorkerTasks.values)
            if tasks.isEmpty {
                break
            }
            for task in tasks {
                await task.value
            }
        }
    }

    // MARK: - Internal Readiness Monitoring

    private func runReadinessMonitor(expectedGeneration: UInt64, pollToken: UInt64) async {
        defer {
            if expectedGeneration == stateGeneration && pollToken == currentPollToken {
                readinessPollTask = nil
            }
        }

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
                if isDesktopReady {
                    // Stop polling the moment the desktop becomes ready.
                    return
                }
            } else if activeDriver == nil {
                return
            }

            let sleepNs = UInt64(readinessPollIntervalSeconds * 1_000_000_000)
            try? await Task.sleep(nanoseconds: sleepNs)
        }
    }

    private func applyGuestStatus(_ status: PreloadGuestStatus) {
        bootCompleted = status.ok && status.bootCompleted
        bmsReady = status.ok && status.bmsReady
        oobeCompleted = status.ok ? status.oobeCompleted : nil

        if let api = status.apiVersion, api > 0, api != guestAPIVersion {
            guestAPIVersion = api
            persistInstalledCacheToDisk()
            recomputeAvailableApps()
        }

        rebuildAppStates()
    }

    // MARK: - Sequential Online Install Worker

    private func scheduleProcessing() {
        guard isDesktopReady, activeDriver != nil else { return }
        guard workerTask == nil else { return }
        guard !pendingBundles.isEmpty else { return }

        currentWorkerToken &+= 1
        let workerToken = currentWorkerToken
        let generation = stateGeneration
        isWorking = true
        let task = Task<Void, Never> { [weak self] in
            await self?.runWorkerLoop(expectedGeneration: generation, workerToken: workerToken)
        }
        workerTask = task
        activeWorkerTasks[workerToken] = task
    }

    private func runWorkerLoop(expectedGeneration: UInt64, workerToken: UInt64) async {
        defer {
            activeWorkerTasks.removeValue(forKey: workerToken)
            if expectedGeneration == stateGeneration && workerToken == currentWorkerToken {
                workerTask = nil
                activeBundle = nil
                activeTransferProgress = nil
                activeTempDirectoryURL = nil
                isWorking = false
                liveProgressByBundle.removeAll()
                rebuildAppStates()
            }
        }

        while !Task.isCancelled
            && expectedGeneration == stateGeneration
            && workerToken == currentWorkerToken
            && isDesktopReady
            && activeDriver != nil
        {
            guard let bundle = pendingBundles.first else {
                break
            }
            guard let app = descriptor(for: bundle) else {
                pendingBundles.removeAll { $0 == bundle }
                markItemFailed(bundle: bundle, reason: "App '\(bundle)' is no longer available in the catalog.")
                continue
            }

            activeBundle = bundle
            activeTransferProgress = nil

            await runSingleInstall(
                app: app,
                expectedGeneration: expectedGeneration,
                workerToken: workerToken
            )
        }
    }

    private func runSingleInstall(
        app: PreloadAppDescriptor,
        expectedGeneration: UInt64,
        workerToken: UInt64
    ) async {
        let bundle = app.bundle
        guard isDesktopReady, activeDriver != nil else { return }

        let tempDir = makeTempInstallDirectory(for: bundle)
        activeTempDirectoryURL = tempDir
        var installSucceeded = false

        do {
            defer {
                if activeTempDirectoryURL == tempDir {
                    activeTempDirectoryURL = nil
                }
                cleanupTempDirectory(tempDir)
            }

            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

            // 1. Download (or extract from an attached local `.zip`) into the per-install temp dir.
            let localZip = localPackageURLs[app.packageIndex]
            let initialState: PreloadAppState = .downloading(
                progress: 0,
                bytesReceived: 0,
                totalBytes: app.loadBytes
            )
            liveProgressByBundle[bundle] = initialState
            appStates[bundle] = initialState

            _ = try await extractor.extract(
                app: app,
                to: tempDir,
                localPackageURL: localZip,
                resumeDirectory: nil,
                keepResumeSidecarsOnInterruption: false,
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
                        let nextState: PreloadAppState
                        switch progress.phase {
                        case .downloading, .inflating:
                            nextState = .downloading(
                                progress: progress.fractionCompleted,
                                bytesReceived: progress.bytesCompleted,
                                totalBytes: progress.totalBytes
                            )
                        case .unpacking, .verifying:
                            nextState = .verifying
                        }
                        self.liveProgressByBundle[bundle] = nextState
                        self.appStates[bundle] = nextState
                    }
                }
            )

            try Task.checkCancellation()
            guard expectedGeneration == stateGeneration,
                  workerToken == currentWorkerToken,
                  isDesktopReady,
                  pendingBundles.contains(bundle)
            else {
                return
            }

            // 2. Verify exact SHA-256 digests off the main actor before handing to `bm install`.
            liveProgressByBundle[bundle] = .verifying
            activeTransferProgress = nil
            appStates[bundle] = .verifying

            let verifiedFiles = try await Self.verifyExtractedFiles(in: tempDir, matching: app)

            try Task.checkCancellation()
            guard expectedGeneration == stateGeneration,
                  workerToken == currentWorkerToken,
                  let driver = activeDriver,
                  isDesktopReady,
                  pendingBundles.contains(bundle)
            else {
                return
            }

            // 3. Install into the running HarmonyOS guest (`allowLocalResign: false`, 300s timeout).
            liveProgressByBundle[bundle] = .installing
            appStates[bundle] = .installing

            let result = try await driver.installPackages(
                urls: verifiedFiles,
                bundleName: bundle,
                timeoutSeconds: installTimeoutSeconds,
                onProgress: nil
            )

            guard expectedGeneration == stateGeneration,
                  workerToken == currentWorkerToken
            else {
                return
            }

            liveProgressByBundle.removeValue(forKey: bundle)
            pendingBundles.removeAll { $0 == bundle }

            if result.ok && result.installed {
                installedVersions[bundle] = PreloadInstalledRecord(
                    versionCode: app.versionCode,
                    versionName: app.version
                )
                installedCacheObservedAt = Date()
                persistInstalledCacheToDisk()
                rebuildAppStates()
                installSucceeded = true
            } else {
                let reason = formatInstallFailureReason(result: result, bundle: bundle)
                markItemFailed(bundle: bundle, reason: reason)
            }
        } catch let err as PreloadExtractionError where err == .cancelled {
            if expectedGeneration == stateGeneration && workerToken == currentWorkerToken {
                liveProgressByBundle.removeValue(forKey: bundle)
                activeTransferProgress = nil
                pendingBundles.removeAll { $0 == bundle }
                rebuildAppStates()
            }
        } catch is CancellationError {
            if expectedGeneration == stateGeneration && workerToken == currentWorkerToken {
                liveProgressByBundle.removeValue(forKey: bundle)
                activeTransferProgress = nil
                pendingBundles.removeAll { $0 == bundle }
                rebuildAppStates()
            }
        } catch let err as SideloadError {
            guard expectedGeneration == stateGeneration,
                  workerToken == currentWorkerToken
            else {
                return
            }
            liveProgressByBundle.removeValue(forKey: bundle)
            activeTransferProgress = nil
            pendingBundles.removeAll { $0 == bundle }

            switch err {
            case .notConnected:
                detachSession()
            case .timeout:
                if let driver = activeDriver, (try? await driver.ping(timeoutSeconds: 5.0)) == nil {
                    guard expectedGeneration == stateGeneration && workerToken == currentWorkerToken else { return }
                    detachSession()
                } else {
                    guard expectedGeneration == stateGeneration && workerToken == currentWorkerToken else { return }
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
            guard expectedGeneration == stateGeneration,
                  workerToken == currentWorkerToken
            else {
                return
            }
            liveProgressByBundle.removeValue(forKey: bundle)
            activeTransferProgress = nil
            pendingBundles.removeAll { $0 == bundle }
            markItemFailed(bundle: bundle, reason: error.localizedDescription)
        }

        // 4. Refresh live installed versions once the temporary directory has been deleted.
        if installSucceeded,
           expectedGeneration == stateGeneration,
           workerToken == currentWorkerToken,
           isDesktopReady
        {
            await refreshInstalledVersions()
        }
    }

    private nonisolated static func verifyExtractedFiles(
        in directory: URL,
        matching app: PreloadAppDescriptor
    ) async throws -> [URL] {
        try Task.checkCancellation()
        let verified = try PreloadRangeFetcher.verifyCachedDirectory(directory, matching: app)
        try Task.checkCancellation()
        return verified
    }

    // MARK: - Helpers & Installed Snapshot Persistence

    private func abortActiveWorkAndResetReadiness() {
        stateGeneration &+= 1
        currentWorkerToken &+= 1
        currentPollToken &+= 1

        workerTask?.cancel()
        workerTask = nil
        readinessPollTask?.cancel()
        readinessPollTask = nil

        activeDriver = nil
        attachedSideloadSession = nil
        isVMConnected = false
        bootCompleted = false
        bmsReady = false
        oobeCompleted = nil

        activeBundle = nil
        activeTransferProgress = nil
        isWorking = false
        pendingBundles.removeAll()
        failedOrder.removeAll()
        failedReasons.removeAll()
        liveProgressByBundle.removeAll()

        if let tempDir = activeTempDirectoryURL {
            activeTempDirectoryURL = nil
            cleanupTempDirectory(tempDir)
        }
        try? FileManager.default.removeItem(at: stagingRootURL)
    }

    private func makeTempInstallDirectory(for bundle: String) -> URL {
        let token = String(UUID().uuidString.prefix(8).lowercased())
        return stagingRootURL.appendingPathComponent("\(bundle)-\(token)", isDirectory: true)
    }

    private func cleanupTempDirectory(_ directory: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: directory)
        if let contents = try? fm.contentsOfDirectory(atPath: stagingRootURL.path), contents.isEmpty {
            try? fm.removeItem(at: stagingRootURL)
        }
    }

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

    private func markItemFailed(bundle: String, reason: String) {
        liveProgressByBundle.removeValue(forKey: bundle)
        failedReasons[bundle] = reason
        if !failedOrder.contains(bundle) {
            failedOrder.append(bundle)
        }
        rebuildAppStates()
    }

    private func recomputeAvailableApps() {
        availableApps = PreloadCatalog.compatibleApps(
            from: catalogDocument,
            deviceType: PreloadCatalog.defaultDeviceType,
            firmwareVersion: firmwareVersion,
            guestAPIVersion: guestAPIVersion
        )
    }

    private func pruneAlreadyInstalledPendingItems() {
        pendingBundles.removeAll { bundle in
            guard let installed = installedVersions[bundle],
                  let app = descriptor(for: bundle),
                  installed.versionCode >= app.versionCode
            else {
                return false
            }
            return bundle != activeBundle
        }
    }

    private func rebuildAppStates() {
        var updated: [String: PreloadAppState] = [:]
        updated.reserveCapacity(availableApps.count + pendingBundles.count + failedOrder.count)
        for app in availableApps {
            updated[app.bundle] = state(for: app.bundle)
        }
        for bundle in pendingBundles where updated[bundle] == nil {
            updated[bundle] = state(for: bundle)
        }
        for bundle in failedOrder where updated[bundle] == nil {
            updated[bundle] = state(for: bundle)
        }
        appStates = updated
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
