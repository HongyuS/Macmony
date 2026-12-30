import Foundation

/// Classified outcome when a `MacmonyVirtualMachine` guest stops.
public enum GuestStopOutcome: Equatable, Sendable {
    case cleanStop
    case guestPoweroff
    case guestReboot
    case bootFailure(String)
}

/// Inspects guest serial console markers and VM uptime to distinguish normal guest-initiated
/// poweroff/reboot from real boot or filesystem failures.
public enum GuestLifecycleClassifier {
    /// Classifies a clean `guestDidStop` callback using structured markers emitted by `macmony-boot.sh`.
    public static func classify(
        serialLog: String,
        elapsedSeconds: TimeInterval,
        userRequestedStop: Bool,
        framesRendered: Int
    ) -> GuestStopOutcome {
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
                if serialLog.contains("EXT4-fs") && serialLog.contains("errors") {
                    return .bootFailure("Boot failed (exit \(code)): rootfs.ext4 has filesystem errors. Repair or reset rootfs.ext4.")
                }
                return .bootFailure("Guest boot script exited with code \(code). Inspect last-boot-serial.log for details.")
            }
        }

        if elapsedSeconds < 12.0 && framesRendered == 0 {
            return .bootFailure("VM exited unexpectedly after \(Int(elapsedSeconds))s before displaying a frame. Inspect last-boot-serial.log.")
        }

        return .cleanStop
    }

    private static func lastMarkerValue(in text: String, prefix: String) -> String? {
        guard let range = text.range(of: prefix, options: .backwards) else { return nil }
        let value = text[range.upperBound...].prefix(while: { ch in
            !ch.isNewline && !ch.isWhitespace
        })
        return value.isEmpty ? nil : String(value)
    }
}
