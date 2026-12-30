import Foundation

/// Classified outcome when a `MacmonyVirtualMachine` guest stops.
public enum GuestStopOutcome: Equatable, Sendable {
    case cleanStop
    case guestPoweroff
    case guestReboot
    case bootFailure(String)
}

/// Structured root cause for a guest boot failure, enabling targeted recovery actions in UI.
public enum BootFailureKind: Equatable, Sendable {
    case ext4Errors(exitCode: Int)
    case bootScriptFailed(exitCode: Int)
    case exitedBeforeFirstFrame(elapsedSeconds: Int)
}

/// Recovery classification hints distilled from a boot/VM failure so UI offers only applicable
/// recovery actions (for example, never suggesting MoltenVK fallback on a pure ext4 mount error).
public struct FailureRecoveryHints: Equatable, Sendable {
    public let isGPURelated: Bool
    public let isDiskRelated: Bool

    public init(isGPURelated: Bool, isDiskRelated: Bool) {
        self.isGPURelated = isGPURelated
        self.isDiskRelated = isDiskRelated
    }
}

/// Detailed stop outcome carrying a structured `BootFailureKind` alongside human-readable detail.
public enum DetailedGuestStopOutcome: Equatable, Sendable {
    case cleanStop
    case guestPoweroff
    case guestReboot
    case bootFailure(kind: BootFailureKind, detail: String)
}

/// Inspects guest serial console markers and VM uptime to distinguish normal guest-initiated
/// poweroff/reboot from real boot or filesystem failures.
public enum GuestLifecycleClassifier {
    /// Classifies a clean `guestDidStop` callback with structured failure diagnostics.
    public static func classifyDetailed(
        serialLog: String,
        elapsedSeconds: TimeInterval,
        userRequestedStop: Bool,
        framesRendered: Int
    ) -> DetailedGuestStopOutcome {
        if userRequestedStop {
            return .cleanStop
        }

        // Explicit structured guest power action marker (takes highest precedence).
        if let action = lastMarkerValue(in: serialLog, prefix: "MACMONY_GUEST_POWER_ACTION=") {
            switch action.lowercased() {
            case "poweroff":
                return .guestPoweroff
            case "reboot":
                return .guestReboot
            default:
                break
            }
        }

        // Inspect guest boot script exit code.
        if let codeStr = lastMarkerValue(in: serialLog, prefix: "MACMONY_BOOT_EXIT="),
           let code = Int(codeStr)
        {
            switch code {
            case 0:
                return .cleanStop
            case 43:
                // Compatibility with runtime exit code 43 (LINUX_REBOOT_CMD_POWER_OFF).
                return .guestPoweroff
            case 42:
                // Compatibility with runtime exit code 42 (LINUX_REBOOT_CMD_RESTART).
                return .guestReboot
            default:
                let hasExt4Error = (serialLog.contains("EXT4-fs") && serialLog.contains("errors"))
                    || serialLog.contains("EXT4-fs error")
                    || serialLog.contains("MACMONY_ROOT_MOUNT_FAIL")
                if hasExt4Error {
                    return .bootFailure(
                        kind: .ext4Errors(exitCode: code),
                        detail: "Boot failed (exit \(code)): rootfs.ext4 has filesystem errors. Repair or reset rootfs.ext4."
                    )
                }
                return .bootFailure(
                    kind: .bootScriptFailed(exitCode: code),
                    detail: "Guest boot script exited with code \(code). Inspect last-boot-serial.log for details."
                )
            }
        }

        if elapsedSeconds < 12.0 && framesRendered == 0 {
            let secs = max(0, Int(elapsedSeconds))
            return .bootFailure(
                kind: .exitedBeforeFirstFrame(elapsedSeconds: secs),
                detail: "VM exited unexpectedly after \(secs)s before displaying a frame. Inspect last-boot-serial.log."
            )
        }

        return .cleanStop
    }

    /// Classifies a clean `guestDidStop` callback using structured markers emitted by `macmony-boot.sh`.
    public static func classify(
        serialLog: String,
        elapsedSeconds: TimeInterval,
        userRequestedStop: Bool,
        framesRendered: Int
    ) -> GuestStopOutcome {
        switch classifyDetailed(
            serialLog: serialLog,
            elapsedSeconds: elapsedSeconds,
            userRequestedStop: userRequestedStop,
            framesRendered: framesRendered
        ) {
        case .cleanStop:
            return .cleanStop
        case .guestPoweroff:
            return .guestPoweroff
        case .guestReboot:
            return .guestReboot
        case .bootFailure(_, let detail):
            return .bootFailure(detail)
        }
    }

    /// Classifies whether an error message / serial log indicates GPU vs disk recovery actions.
    ///
    /// - Pure `.ext4Errors` failures are strictly disk-related and never suggest GPU fallback.
    /// - Benign Linux kernel command-line echoes (such as `macmony.vk_icd=...` and `macmony.root=...`)
    ///   are stripped before matching so normal boot banners never trigger false-positive GPU recovery.
    public static func classifyRecoveryHints(
        message: String,
        kind: BootFailureKind?
    ) -> FailureRecoveryHints {
        if case .ext4Errors = kind {
            return FailureRecoveryHints(isGPURelated: false, isDiskRelated: true)
        }

        let filteredLines = message
            .split(whereSeparator: \.isNewline)
            .map { String($0) }
            .filter { line in
                let lower = line.lowercased()
                return !lower.contains("kernel command line:")
                    && !lower.hasPrefix("command line:")
            }
            .map { line -> String in
                // Strip benign kernel cmdline arguments if echoed inline.
                var cleaned = line
                for tokenPrefix in ["macmony.vk_icd=", "macmony.root="] {
                    while let range = cleaned.range(of: tokenPrefix, options: .caseInsensitive) {
                        let rest = cleaned[range.lowerBound...]
                        let end = rest.firstIndex(where: { $0.isWhitespace }) ?? rest.endIndex
                        cleaned.removeSubrange(range.lowerBound..<end)
                    }
                }
                return cleaned
            }

        let lower = filteredLines.joined(separator: "\n").lowercased()

        let gpuExplicitPatterns = [
            "vk_error_",
            "kosmickrisp",
            "libvirglrenderer",
            "virglrenderer",
            "virgl_renderer",
            "metal display",
            "metal initialization",
            "mtlcreate",
            "failed to create vulkan",
            "vulkan initialization",
            "vulkan error",
            "vulkan backend",
            "vulkan icd",
            "virtio-gpu error",
            "virtio_gpu error",
        ]
        let gpuContextKeywords = ["vulkan", "virgl", "metal", "virtio-gpu"]
        let failureContextKeywords = ["fail", "error", "unavailable", "abort", "crash", "cannot open", "dlopen", "missing"]

        let isGPUExplicit = gpuExplicitPatterns.contains { lower.contains($0) }
        let isGPUContextual = filteredLines.contains { line in
            let l = line.lowercased()
            return gpuContextKeywords.contains(where: { l.contains($0) })
                && failureContextKeywords.contains(where: { l.contains($0) })
        }

        let diskPatterns = [
            "ext4-fs error",
            "ext4",
            "e2fsck",
            "fsck",
            "filesystem",
            "superblock",
            "macmony_root_mount_fail",
            "corrupt",
        ]
        let isDisk = diskPatterns.contains { lower.contains($0) }

        return FailureRecoveryHints(
            isGPURelated: isGPUExplicit || isGPUContextual,
            isDiskRelated: isDisk
        )
    }

    private static func lastMarkerValue(in text: String, prefix: String) -> String? {
        guard let range = text.range(of: prefix, options: .backwards) else { return nil }
        let value = text[range.upperBound...].prefix(while: { ch in
            !ch.isNewline && !ch.isWhitespace
        })
        return value.isEmpty ? nil : String(value)
    }
}
