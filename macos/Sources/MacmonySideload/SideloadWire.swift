import Foundation

/// Wire constants and structured types for HarmonyOS PC `.hap` sideloading over
/// `AF_VSOCK` (port 5004) and `virtiofs` (tag `sideload`).
public enum SideloadWire {
    public static let defaultPort: UInt32 = 5004
    public static let virtioFSTag: String = "sideload"
    public static let protocolVersion: Int = 1
    public static let trustRelativePath: String = "trust/sideload_trust.json"
    public static let stagedDirectoryName: String = "staged"
    public static let maxLineBytes: Int = 256 * 1024

    /// Returns true when HarmonyOS `bm install` output reports an existing installation
    /// signed with a different certificate (for example, error code `9568332`).
    public static func isSignatureConflict(_ output: String) -> Bool {
        let lowered = output.lowercased()
        return lowered.contains("9568332")
            || lowered.contains("sign info inconsistent")
            || lowered.contains("signature inconsistent")
    }
}

/// Errors produced by package inspection, local signing, staging, or guest RPC.
public enum SideloadError: Error, LocalizedError, Sendable, Equatable {
    case fileNotFound(String)
    case invalidArchive(String)
    case unsupportedPackage(String)
    case invalidMetadata(String)
    case signingFailed(String)
    case stagingFailed(String)
    case notConnected
    case protocolError(String)
    case timeout(String)
    case signatureConflict(bundle: String?, output: String)
    case installFailed(bundle: String?, output: String, untrustedSignature: Bool)
    case launchFailed(bundle: String, ability: String, output: String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "Package file not found: \(path)"
        case .invalidArchive(let detail):
            return "Invalid HAP/ZIP archive: \(detail)"
        case .unsupportedPackage(let detail):
            return "Unsupported package: \(detail)"
        case .invalidMetadata(let detail):
            return "Invalid module.json metadata: \(detail)"
        case .signingFailed(let detail):
            return "Failed to sign HAP package: \(detail)"
        case .stagingFailed(let detail):
            return "Failed to stage package into sideload share: \(detail)"
        case .notConnected:
            return "Guest sideload daemon is not connected"
        case .protocolError(let detail):
            return "Sideload protocol error: \(detail)"
        case .timeout(let detail):
            return "Sideload operation timed out: \(detail)"
        case .signatureConflict(let bundle, let output):
            let tag = bundle ?? "package"
            return "Failed to install \(tag): an existing version is installed with a different signature (\(output))"
        case .installFailed(let bundle, let output, let untrusted):
            let tag = bundle ?? "package"
            let suffix = untrusted ? " (untrusted signature)" : ""
            return "Failed to install \(tag)\(suffix): \(output)"
        case .launchFailed(let bundle, let ability, let output):
            return "Failed to launch \(bundle)/\(ability): \(output)"
        }
    }
}

/// Parsed HarmonyOS `.hap` / `.hsp` package metadata from `module.json` (or legacy `config.json`).
public struct HAPMetadata: Sendable, Equatable, Codable {
    public let bundleName: String
    public let versionName: String
    public let versionCode: Int
    public let moduleName: String
    public let moduleType: String
    public let mainAbility: String?
    public let deviceTypes: [String]
    public let requestPermissions: [String]
    public let isSigned: Bool

    public init(
        bundleName: String,
        versionName: String = "",
        versionCode: Int = 0,
        moduleName: String = "",
        moduleType: String = "entry",
        mainAbility: String? = nil,
        deviceTypes: [String] = [],
        requestPermissions: [String] = [],
        isSigned: Bool = false
    ) {
        self.bundleName = bundleName
        self.versionName = versionName
        self.versionCode = versionCode
        self.moduleName = moduleName
        self.moduleType = moduleType
        self.mainAbility = mainAbility
        self.deviceTypes = deviceTypes
        self.requestPermissions = requestPermissions
        self.isSigned = isSigned
    }

    /// True if the package declares support for HarmonyOS PC (`2in1`).
    public var supportsPCDeviceType: Bool {
        deviceTypes.isEmpty || deviceTypes.contains("2in1")
    }
}

/// Trust bundle written into `<sideloadDir>/trust/sideload_trust.json` before VM boot
/// so the guest registers the local sideload Root CA before HarmonyOS starts.
public struct SideloadTrustBundle: Sendable, Equatable, Codable {
    public struct SourceEntry: Sendable, Equatable, Codable {
        public let name: String
        public let appSigningCert: String
        public let profileSigningCert: String
        public let profileDebugSigningCert: String
        public let issuerCA: String
        public let rootCA: String
        public let maxCertsPath: Int
        public let criticalCertExtension: [String]

        enum CodingKeys: String, CodingKey {
            case name
            case appSigningCert = "app-signing-cert"
            case profileSigningCert = "profile-signing-certificate"
            case profileDebugSigningCert = "profile-debug-signing-certificate"
            case issuerCA = "issuer-ca"
            case rootCA = "root-ca"
            case maxCertsPath = "max-certs-path"
            case criticalCertExtension = "critialcal-cert-extension"
        }

        public init(
            name: String,
            appSigningCert: String,
            profileSigningCert: String,
            profileDebugSigningCert: String,
            issuerCA: String,
            rootCA: String,
            maxCertsPath: Int,
            criticalCertExtension: [String]
        ) {
            self.name = name
            self.appSigningCert = appSigningCert
            self.profileSigningCert = profileSigningCert
            self.profileDebugSigningCert = profileDebugSigningCert
            self.issuerCA = issuerCA
            self.rootCA = rootCA
            self.maxCertsPath = maxCertsPath
            self.criticalCertExtension = criticalCertExtension
        }
    }

    public let rootSubject: String
    public let rootPEM: String
    public let sourceEntry: SourceEntry

    enum CodingKeys: String, CodingKey {
        case rootSubject = "root_subject"
        case rootPEM = "root_pem"
        case sourceEntry = "source_entry"
    }

    public init(rootSubject: String, rootPEM: String, sourceEntry: SourceEntry) {
        self.rootSubject = rootSubject
        self.rootPEM = rootPEM
        self.sourceEntry = sourceEntry
    }
}

/// Information reported by guest `macmony_sideloadd` upon connecting to port 5004.
public struct SideloadDaemonInfo: Sendable, Equatable {
    public let protocolVersion: Int
    public let sideloadDir: String
    public let trustApplied: Bool

    public init(protocolVersion: Int, sideloadDir: String, trustApplied: Bool) {
        self.protocolVersion = protocolVersion
        self.sideloadDir = sideloadDir
        self.trustApplied = trustApplied
    }
}

/// Progress stages emitted during a sideload operation (for UI toasts and CLI logs).
public enum SideloadStage: String, Sendable, Equatable, Codable {
    case inspecting
    case signing
    case staging
    case copying
    case installing
    case verifying
    case launching
    case cleanup
    case completed
    case failed
}

/// Incremental progress update for a sideload job.
public struct SideloadProgress: Sendable, Equatable {
    public let stage: SideloadStage
    public let fraction: Double?
    public let detail: String

    public init(stage: SideloadStage, fraction: Double? = nil, detail: String = "") {
        self.stage = stage
        self.fraction = fraction
        self.detail = detail
    }
}

/// Result of a `ping` RPC to guest `macmony_sideloadd`.
public struct SideloadPingResult: Sendable, Equatable {
    public let ok: Bool
    public let bootCompleted: Bool
    public let bmsReady: Bool
    public let apiVersion: Int?
    public let oobeCompleted: Bool?
    public let error: String

    public init(
        ok: Bool,
        bootCompleted: Bool,
        bmsReady: Bool,
        apiVersion: Int? = nil,
        oobeCompleted: Bool? = nil,
        error: String = ""
    ) {
        self.ok = ok
        self.bootCompleted = bootCompleted
        self.bmsReady = bmsReady
        self.apiVersion = apiVersion
        self.oobeCompleted = oobeCompleted
        self.error = error
    }
}

/// Version metadata for an installed HarmonyOS bundle reported by `op: "versions"`.
public struct InstalledBundleVersion: Sendable, Equatable, Codable {
    public let versionCode: Int
    public let versionName: String

    enum CodingKeys: String, CodingKey {
        case versionCode = "version_code"
        case versionName = "version_name"
    }

    public init(versionCode: Int, versionName: String) {
        self.versionCode = versionCode
        self.versionName = versionName
    }
}

/// Result of installing (and optionally launching) one or more `.hap`/`.hsp` packages.
public struct SideloadInstallResult: Sendable, Equatable {
    public let ok: Bool
    public let bundleName: String
    public let abilityName: String
    public let installed: Bool
    public let verified: Bool
    public let launched: Bool
    public let signedLocally: Bool
    public let signatureUntrusted: Bool
    public let signatureConflict: Bool
    public let bmOutput: String
    public let aaOutput: String
    public let error: String

    public init(
        ok: Bool,
        bundleName: String,
        abilityName: String = "",
        installed: Bool = false,
        verified: Bool = false,
        launched: Bool = false,
        signedLocally: Bool = false,
        signatureUntrusted: Bool = false,
        signatureConflict: Bool = false,
        bmOutput: String = "",
        aaOutput: String = "",
        error: String = ""
    ) {
        self.ok = ok
        self.bundleName = bundleName
        self.abilityName = abilityName
        self.installed = installed
        self.verified = verified
        self.launched = launched
        self.signedLocally = signedLocally
        self.signatureUntrusted = signatureUntrusted
        self.signatureConflict = signatureConflict
        self.bmOutput = bmOutput
        self.aaOutput = aaOutput
        self.error = error
    }
}

/// Result of a standalone `aa start` launch RPC.
public struct SideloadLaunchResult: Sendable, Equatable {
    public let ok: Bool
    public let bundleName: String
    public let abilityName: String
    public let aaOutput: String
    public let error: String

    public init(ok: Bool, bundleName: String, abilityName: String, aaOutput: String = "", error: String = "") {
        self.ok = ok
        self.bundleName = bundleName
        self.abilityName = abilityName
        self.aaOutput = aaOutput
        self.error = error
    }
}

/// Result of listing installed HarmonyOS bundles (`bm dump -a`).
public struct SideloadListResult: Sendable, Equatable {
    public let ok: Bool
    public let bundles: [String]
    public let error: String

    public init(ok: Bool, bundles: [String], error: String = "") {
        self.ok = ok
        self.bundles = bundles
        self.error = error
    }
}

/// Result of dumping a single bundle (`bm dump -n <bundle>`).
public struct SideloadDumpResult: Sendable, Equatable {
    public let ok: Bool
    public let bundleName: String
    public let mainAbility: String
    public let dump: String
    public let error: String

    public init(ok: Bool, bundleName: String, mainAbility: String = "", dump: String = "", error: String = "") {
        self.ok = ok
        self.bundleName = bundleName
        self.mainAbility = mainAbility
        self.dump = dump
        self.error = error
    }
}

/// Result of uninstalling a bundle (`bm uninstall -n <bundle>`).
public struct SideloadUninstallResult: Sendable, Equatable {
    public let ok: Bool
    public let bundleName: String
    public let bmOutput: String
    public let error: String

    public init(ok: Bool, bundleName: String, bmOutput: String = "", error: String = "") {
        self.ok = ok
        self.bundleName = bundleName
        self.bmOutput = bmOutput
        self.error = error
    }
}
