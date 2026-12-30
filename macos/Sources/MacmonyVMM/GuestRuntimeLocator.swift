import Foundation

/// Manifest describing a bundled self-contained `GuestRuntime` directory (`runtime-manifest.json`).
public struct GuestRuntimeManifest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let runtimeVersion: String
    public let payloadSha256: String
    public let payloadBytes: UInt64
    public let kernelSha256: String
    public let initramfsSha256: String
    public let maintenanceInitramfsSha256: String
    public let builtAt: String

    public init(
        schemaVersion: Int,
        runtimeVersion: String,
        payloadSha256: String,
        payloadBytes: UInt64,
        kernelSha256: String,
        initramfsSha256: String,
        maintenanceInitramfsSha256: String,
        builtAt: String
    ) {
        self.schemaVersion = schemaVersion
        self.runtimeVersion = runtimeVersion
        self.payloadSha256 = payloadSha256
        self.payloadBytes = payloadBytes
        self.kernelSha256 = kernelSha256
        self.initramfsSha256 = initramfsSha256
        self.maintenanceInitramfsSha256 = maintenanceInitramfsSha256
        self.builtAt = builtAt
    }
}

/// Discovered guest runtime assets (Linux kernel, initramfs, optional maintenance initramfs,
/// runtime payload archive, and manifest).
public struct GuestRuntimeBundle: Equatable, Sendable {
    public let rootURL: URL
    public let kernelURL: URL
    public let initramfsURL: URL
    public let maintenanceInitramfsURL: URL?
    public let payloadURL: URL?
    public let manifest: GuestRuntimeManifest?

    public init(
        rootURL: URL,
        kernelURL: URL,
        initramfsURL: URL,
        maintenanceInitramfsURL: URL? = nil,
        payloadURL: URL? = nil,
        manifest: GuestRuntimeManifest? = nil
    ) {
        self.rootURL = rootURL
        self.kernelURL = kernelURL
        self.initramfsURL = initramfsURL
        self.maintenanceInitramfsURL = maintenanceInitramfsURL
        self.payloadURL = payloadURL
        self.manifest = manifest
    }

    /// `true` when both the headless maintenance initramfs and runtime payload archive are present,
    /// enabling zero-Docker firmware provisioning and runtime upgrades.
    public var supportsProvisioning: Bool {
        maintenanceInitramfsURL != nil && payloadURL != nil
    }
}

/// Result of comparing a container's installed runtime version sidecar against a bundled `GuestRuntimeBundle`.
public enum RuntimeUpgradeStatus: Equatable, Sendable {
    case upToDate
    case upgradeAvailable(from: String, to: String)
    case unknownLegacy
    case unavailable
}

public enum GuestRuntimeError: Error, LocalizedError, Equatable, Sendable {
    case emptyRuntimeVersion

    public var errorDescription: String? {
        switch self {
        case .emptyRuntimeVersion:
            return "Runtime version string must not be empty."
        }
    }
}

/// Locates bundled `GuestRuntime` assets and tracks per-container installed runtime versions.
public enum GuestRuntimeLocator {
    public static let environmentKey = "MACMONY_GUEST_RUNTIME_DIR"
    public static let manifestFilename = "runtime-manifest.json"
    public static let installedVersionFilename = "runtime-version.json"

    private struct InstalledRuntimeVersionRecord: Codable {
        let runtimeVersion: String?
        let runtime_version: String?
        let updatedAt: String?

        var resolvedVersion: String? {
            let candidate = (runtimeVersion ?? runtime_version)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let candidate, !candidate.isEmpty else { return nil }
            return candidate
        }
    }

    private struct SavedRuntimeVersionRecord: Codable {
        let runtimeVersion: String
        let updatedAt: String
    }

    /// Loads a `GuestRuntimeBundle` directly from a candidate directory if `Image` and `initramfs.cpio.gz` exist.
    public static func loadBundle(from rootURL: URL) -> GuestRuntimeBundle? {
        let fm = FileManager.default
        let normalizedRoot = rootURL.standardizedFileURL
        let kernelURL = normalizedRoot.appendingPathComponent("Image")
        let initramfsURL = normalizedRoot.appendingPathComponent("initramfs.cpio.gz")

        guard isRegularFile(kernelURL, fileManager: fm),
              isRegularFile(initramfsURL, fileManager: fm)
        else {
            return nil
        }

        let maintCandidate = normalizedRoot.appendingPathComponent("maintenance-initramfs.cpio.gz")
        let maintenanceInitramfsURL = isRegularFile(maintCandidate, fileManager: fm) ? maintCandidate : nil

        let payloadCandidate = normalizedRoot.appendingPathComponent("payload.tar.zst")
        let payloadURL = isRegularFile(payloadCandidate, fileManager: fm) ? payloadCandidate : nil

        let manifestCandidate = normalizedRoot.appendingPathComponent(manifestFilename)
        let manifest: GuestRuntimeManifest?
        if isRegularFile(manifestCandidate, fileManager: fm),
           let data = try? Data(contentsOf: manifestCandidate),
           let decoded = try? JSONDecoder().decode(GuestRuntimeManifest.self, from: data),
           decoded.schemaVersion > 0,
           !decoded.runtimeVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            manifest = decoded
        } else {
            manifest = nil
        }

        return GuestRuntimeBundle(
            rootURL: normalizedRoot,
            kernelURL: kernelURL,
            initramfsURL: initramfsURL,
            maintenanceInitramfsURL: maintenanceInitramfsURL,
            payloadURL: payloadURL,
            manifest: manifest
        )
    }

    /// Discovers the active `GuestRuntimeBundle` using deterministic precedence:
    /// 1. `MACMONY_GUEST_RUNTIME_DIR` environment override
    /// 2. `bundle.resourceURL/GuestRuntime` (and `bundle.bundleURL/Contents/Resources/GuestRuntime`)
    /// 3. Sibling developer build paths (`.build/vendor/guest-runtime`)
    public static func discoverBundled(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> GuestRuntimeBundle? {
        var candidates: [URL] = []

        if let rawEnv = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawEnv.isEmpty
        {
            let expanded = (rawEnv as NSString).expandingTildeInPath
            candidates.append(URL(fileURLWithPath: expanded, isDirectory: true))
        }

        if let resourceURL = bundle.resourceURL {
            candidates.append(resourceURL.appendingPathComponent("GuestRuntime", isDirectory: true))
        }

        let appContentsRuntime = bundle.bundleURL
            .appendingPathComponent("Contents/Resources/GuestRuntime", isDirectory: true)
        candidates.append(appContentsRuntime)

        // Walk upward from bundle/executable locations to support `swift run` and dev builds.
        var devRoots: [URL] = []
        if let execDir = bundle.executableURL?.deletingLastPathComponent() {
            devRoots.append(execDir)
        }
        devRoots.append(bundle.bundleURL.deletingLastPathComponent())
        if bundle === Bundle.main {
            devRoots.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true))
        }

        for root in devRoots {
            var current = root.standardizedFileURL
            for _ in 0..<6 {
                candidates.append(current.appendingPathComponent(".build/vendor/guest-runtime", isDirectory: true))
                candidates.append(current.appendingPathComponent("vendor/guest-runtime", isDirectory: true))
                candidates.append(current.appendingPathComponent("macos/.build/vendor/guest-runtime", isDirectory: true))
                let parent = current.deletingLastPathComponent()
                if parent.path == current.path {
                    break
                }
                current = parent
            }
        }

        var visited = Set<String>()
        for dir in candidates {
            let key = dir.standardizedFileURL.path
            guard visited.insert(key).inserted else { continue }
            if let found = loadBundle(from: dir) {
                return found
            }
        }
        return nil
    }

    /// Reads the installed runtime version from `<containerDir>/runtime-version.json`.
    public static func installedRuntimeVersion(for containerDir: URL) -> String? {
        let sidecarURL = containerDir.appendingPathComponent(installedVersionFilename)
        guard let data = try? Data(contentsOf: sidecarURL),
              let record = try? JSONDecoder().decode(InstalledRuntimeVersionRecord.self, from: data)
        else {
            return nil
        }
        return record.resolvedVersion
    }

    /// Atomically writes `<containerDir>/runtime-version.json` with the given runtime version string.
    public static func saveInstalledRuntimeVersion(_ version: String, for containerDir: URL) throws {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw GuestRuntimeError.emptyRuntimeVersion
        }
        try FileManager.default.createDirectory(at: containerDir, withIntermediateDirectories: true)
        let record = SavedRuntimeVersionRecord(
            runtimeVersion: trimmed,
            updatedAt: ISO8601DateFormatter().string(from: Date())
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(record)
        let sidecarURL = containerDir.appendingPathComponent(installedVersionFilename)
        try data.write(to: sidecarURL, options: .atomic)
    }

    /// Compares a container's installed runtime sidecar against the bundled `GuestRuntimeBundle`.
    public static func upgradeStatus(containerDir: URL, bundled: GuestRuntimeBundle) -> RuntimeUpgradeStatus {
        guard bundled.supportsProvisioning,
              let targetVersion = bundled.manifest?.runtimeVersion.trimmingCharacters(in: .whitespacesAndNewlines),
              !targetVersion.isEmpty
        else {
            return .unavailable
        }

        guard let installed = installedRuntimeVersion(for: containerDir) else {
            return .unknownLegacy
        }

        if installed == targetVersion {
            return .upToDate
        }
        return .upgradeAvailable(from: installed, to: targetVersion)
    }

    /// Returns `true` ONLY when an explicit known runtime version differs from the bundled version
    /// (`.upgradeAvailable`). Returns `false` for `.unknownLegacy` so developer disks are never
    /// overwritten automatically without explicit user action.
    public static func needsRuntimeUpgrade(containerDir: URL, bundled: GuestRuntimeBundle) -> Bool {
        if case .upgradeAvailable = upgradeStatus(containerDir: containerDir, bundled: bundled) {
            return true
        }
        return false
    }

    private static func isRegularFile(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return false
        }
        return !isDir.boolValue
    }
}
