import Darwin
import Foundation

/// Host battery charging state synchronized to the guest via `macmony_sysd`.
public enum BatteryChargingStatus: String, Codable, Sendable, Equatable {
    case charging
    case discharging
    case full
    case notCharging = "not_charging"
}

/// Host power supply snapshot sent to the guest over AF_VSOCK port 5005.
public struct BatterySnapshot: Sendable, Equatable {
    public var present: Int
    public var capacity: Int
    public var status: BatteryChargingStatus
    public var ac: Int
    public var temp: Int
    public var voltage: Int

    public init(
        present: Int,
        capacity: Int,
        status: BatteryChargingStatus,
        ac: Int,
        temp: Int = 250,
        voltage: Int = 12000
    ) {
        self.present = present != 0 ? 1 : 0
        self.capacity = self.present == 1 ? min(100, max(2, capacity)) : 100
        self.status = status
        self.ac = ac != 0 ? 1 : 0
        self.temp = temp
        self.voltage = voltage
    }

    /// Standard Desktop Mac (Mac Studio / Mac mini / iMac / Mac Pro) AC-only snapshot.
    public static let desktopAC = BatterySnapshot(
        present: 0,
        capacity: 100,
        status: .full,
        ac: 1,
        temp: 250,
        voltage: 12000
    )
}

/// Host active network transport kind synchronized to the guest.
public enum HostNetworkKind: String, Codable, Sendable, Equatable {
    case wifi
    case ethernet
    case offline
}

/// Host network snapshot sent to the guest over AF_VSOCK port 5005.
public struct NetworkSnapshot: Sendable, Equatable {
    public static let fallbackWiFiSSID = "Mac Wi-Fi"
    public static let fallbackWiFiBSSID = "02:00:00:00:00:01"

    public var kind: HostNetworkKind
    public var connected: Int
    public var ssid: String
    public var bssid: String
    public var rssi: Int
    public var freq: Int
    public var speed: Int
    public var security: Int
    public var standard: Int

    public init(
        kind: HostNetworkKind,
        connected: Int,
        ssid: String = "",
        bssid: String = "",
        rssi: Int = 0,
        freq: Int = 0,
        speed: Int = 0,
        security: Int = 0,
        standard: Int = 0
    ) {
        self.kind = kind
        self.connected = connected != 0 ? 1 : 0
        self.ssid = ssid
        self.bssid = bssid
        self.rssi = rssi
        self.freq = freq
        self.speed = speed
        self.security = security
        self.standard = standard
    }

    public static let offline = NetworkSnapshot(kind: .offline, connected: 0)

    public static func ethernet(speedMbps: Int = 1000) -> NetworkSnapshot {
        NetworkSnapshot(
            kind: .ethernet,
            connected: 1,
            ssid: "",
            bssid: "",
            rssi: 0,
            freq: 0,
            speed: speedMbps,
            security: 0,
            standard: 0
        )
    }

    public static func wifi(
        ssid: String? = nil,
        bssid: String? = nil,
        rssi: Int = -50,
        freq: Int = 5180,
        speed: Int = 866,
        security: Int = 2,
        standard: Int = 6
    ) -> NetworkSnapshot {
        let resolvedSSID = (ssid?.isEmpty == false) ? ssid! : fallbackWiFiSSID
        let resolvedBSSID = (bssid?.isEmpty == false) ? bssid! : fallbackWiFiBSSID
        return NetworkSnapshot(
            kind: .wifi,
            connected: 1,
            ssid: resolvedSSID,
            bssid: resolvedBSSID,
            rssi: rssi,
            freq: freq,
            speed: speed,
            security: security,
            standard: standard
        )
    }

    /// Returns `true` when this snapshot carries a real macOS Wi-Fi SSID (Location permission granted).
    public var hasRealSSID: Bool {
        kind == .wifi && connected != 0 && !ssid.isEmpty && ssid != Self.fallbackWiFiSSID
    }

    /// Human-readable frequency band string (`2.4 GHz`, `5 GHz`, or `6 GHz`).
    public var bandLabel: String {
        if freq >= 5925 { return "6 GHz" }
        if freq >= 4900 { return "5 GHz" }
        return "2.4 GHz"
    }

    /// Decides whether transitioning from `previous` to `next` warrants pushing an update over
    /// port 5005: immediate on any link/SSID/BSSID/frequency/security/standard change, with a
    /// 3 dBm RSSI / 50 Mbps speed hysteresis so minor RF noise never floods the guest.
    public static func shouldEmitUpdate(from previous: NetworkSnapshot, to next: NetworkSnapshot) -> Bool {
        if previous.kind != next.kind
            || previous.connected != next.connected
            || previous.ssid != next.ssid
            || previous.bssid != next.bssid
            || previous.freq != next.freq
            || previous.security != next.security
            || previous.standard != next.standard
        {
            return true
        }
        guard next.kind == .wifi && next.connected != 0 else {
            return previous.speed != next.speed
        }
        if abs(next.rssi - previous.rssi) >= 3 {
            return true
        }
        if (previous.speed == 0) != (next.speed == 0) || abs(next.speed - previous.speed) >= 50 {
            return true
        }
        return false
    }
}

/// Host IANA timezone update (e.g. `"Asia/Shanghai"`).
public struct TimezoneUpdate: Sendable, Equatable {
    public var tz: String

    public init(tz: String) {
        self.tz = tz
    }
}

/// Host macOS Light/Dark appearance state (`0` = Light, `1` = Dark).
public struct AppearanceUpdate: Sendable, Equatable {
    public var dark: Int

    public init(isDark: Bool) {
        self.dark = isDark ? 1 : 0
    }
}

/// On-demand CoreLocation fix pushed only when guest GNSS is active and user opted in.
public struct LocationFix: Sendable, Equatable {
    public var lat: Double
    public var lon: Double
    public var alt: Double
    public var acc: Double
    public var speed: Double
    public var bearing: Double
    public var tsMs: Int64

    public init(
        lat: Double,
        lon: Double,
        alt: Double = 0.0,
        acc: Double = 10.0,
        speed: Double = 0.0,
        bearing: Double = 0.0,
        tsMs: Int64
    ) {
        self.lat = lat
        self.lon = lon
        self.alt = alt
        self.acc = acc
        self.speed = speed
        self.bearing = bearing
        self.tsMs = tsMs
    }
}

/// Host -> Guest messages serialized as newline-delimited flat UTF-8 JSON.
public enum SystemSyncMessage: Sendable, Equatable {
    case battery(BatterySnapshot)
    case network(NetworkSnapshot)
    case timezone(TimezoneUpdate)
    case appearance(AppearanceUpdate)
    case location(LocationFix)
    case shutdown
}

/// Guest -> Host messages parsed from newline-delimited flat UTF-8 JSON.
public enum SystemSyncClientMessage: Sendable, Equatable {
    case hello(version: Int)
    case locationRequest(enable: Bool)
}

public enum SystemSyncWireError: Error, LocalizedError, Sendable {
    case invalidJSON
    case lineTooLong
    case closed
    case ioError(Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidJSON: return "Invalid system sync JSON payload"
        case .lineTooLong: return "System sync JSON line exceeded 8192 bytes"
        case .closed: return "System sync socket closed"
        case .ioError(let code): return "System sync I/O error: \(String(cString: strerror(code))) (\(code))"
        }
    }
}

/// Newline-delimited JSON codec for the unified `macmony_sysd` AF_VSOCK service (default port 5005).
public enum SystemSyncWireProtocol {
    public static let defaultVsockPort: UInt32 = 5005
    public static let maxLineBytes: Int = 8192

    public static func resolvedVsockPort(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> UInt32 {
        if let raw = environment["MACMONY_SYS_VSOCK_PORT"],
           let port = UInt32(raw),
           port > 0
        {
            return port
        }
        return defaultVsockPort
    }

    /// Encodes a host -> guest message as a single UTF-8 JSON object terminated by `\n`.
    public static func encodeLine(_ message: SystemSyncMessage) throws -> Data {
        let obj: [String: Any]
        switch message {
        case .battery(let b):
            obj = [
                "type": "battery",
                "present": b.present,
                "capacity": b.capacity,
                "status": b.status.rawValue,
                "ac": b.ac,
                "temp": b.temp,
                "voltage": b.voltage,
            ]
        case .network(let n):
            obj = [
                "type": "network",
                "kind": n.kind.rawValue,
                "connected": n.connected,
                "ssid": n.ssid,
                "bssid": n.bssid,
                "rssi": n.rssi,
                "freq": n.freq,
                "speed": n.speed,
                "security": n.security,
                "standard": n.standard,
            ]
        case .timezone(let t):
            obj = [
                "type": "timezone",
                "tz": t.tz,
            ]
        case .appearance(let a):
            obj = [
                "type": "appearance",
                "dark": a.dark,
            ]
        case .location(let l):
            obj = [
                "type": "location",
                "lat": l.lat.isFinite ? l.lat : 0.0,
                "lon": l.lon.isFinite ? l.lon : 0.0,
                "alt": l.alt.isFinite ? l.alt : 0.0,
                "acc": l.acc.isFinite ? l.acc : 0.0,
                "speed": l.speed.isFinite ? l.speed : 0.0,
                "bearing": l.bearing.isFinite ? l.bearing : 0.0,
                "ts_ms": l.tsMs,
            ]
        case .shutdown:
            obj = [
                "type": "shutdown",
            ]
        }
        var data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        data.append(0x0A)
        guard data.count <= maxLineBytes else {
            throw SystemSyncWireError.lineTooLong
        }
        return data
    }

    /// Decodes a single guest -> host JSON line (`hello` or `location_req`).
    public static func decodeClientLine(_ lineData: Data) throws -> SystemSyncClientMessage {
        guard lineData.count <= maxLineBytes else {
            throw SystemSyncWireError.lineTooLong
        }
        guard let raw = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let type = raw["type"] as? String
        else {
            throw SystemSyncWireError.invalidJSON
        }
        switch type {
        case "hello":
            let version = (raw["version"] as? NSNumber)?.intValue ?? 1
            return .hello(version: version)
        case "location_req":
            let enabled: Bool
            if let num = raw["enable"] as? NSNumber {
                enabled = num.intValue != 0
            } else if let b = raw["enable"] as? Bool {
                enabled = b
            } else {
                enabled = false
            }
            return .locationRequest(enable: enabled)
        default:
            throw SystemSyncWireError.invalidJSON
        }
    }
}

/// Active AF_VSOCK (or Unix socketpair) session speaking the `macmony_sysd` NDJSON wire protocol.
public final class SystemSyncSession: @unchecked Sendable {
    private let fd: Int32
    private let ownerRetention: AnyObject?
    private let closeFileDescriptorOnStop: Bool
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var stopped = false
    private var readThread: Thread?

    public var onHello: (@Sendable (Int) -> Void)?
    public var onLocationRequest: (@Sendable (Bool) -> Void)?
    public var onDisconnect: (@Sendable (Error?) -> Void)?

    public init(
        fileDescriptor: Int32,
        ownerRetention: AnyObject? = nil,
        closeFileDescriptorOnStop: Bool = true
    ) {
        self.fd = fileDescriptor
        self.ownerRetention = ownerRetention
        self.closeFileDescriptorOnStop = closeFileDescriptorOnStop
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    }

    public func start() {
        let thread = Thread { [weak self] in
            self?.runReadLoop()
        }
        thread.name = "org.macmony.vmm.sysd-session"
        thread.qualityOfService = .utility
        stateLock.lock()
        guard !stopped else {
            stateLock.unlock()
            return
        }
        readThread = thread
        stateLock.unlock()
        thread.start()
    }

    public func stop() {
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            return
        }
        stopped = true
        stateLock.unlock()
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        if closeFileDescriptorOnStop {
            _ = Darwin.close(fd)
        }
    }

    public func send(_ message: SystemSyncMessage) throws {
        let line = try SystemSyncWireProtocol.encodeLine(message)
        try writeAll(line)
    }

    private func writeAll(_ data: Data) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        stateLock.lock()
        let isStopped = stopped
        stateLock.unlock()
        guard !isStopped else { throw SystemSyncWireError.closed }

        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n > 0 {
                    written += n
                } else if n == 0 {
                    throw SystemSyncWireError.closed
                } else {
                    let err = errno
                    if err == EINTR { continue }
                    throw SystemSyncWireError.ioError(err)
                }
            }
        }
    }

    private func runReadLoop() {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 1024)
        var disconnectError: Error? = nil

        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                buffer.append(chunk, count: n)
                while let nlIdx = buffer.firstIndex(of: 0x0A) {
                    let lineSlice = buffer.prefix(upTo: nlIdx)
                    buffer.removeSubrange(...nlIdx)
                    if lineSlice.isEmpty { continue }
                    if lineSlice.count > SystemSyncWireProtocol.maxLineBytes {
                        continue
                    }
                    if let msg = try? SystemSyncWireProtocol.decodeClientLine(Data(lineSlice)) {
                        switch msg {
                        case .hello(let version):
                            onHello?(version)
                        case .locationRequest(let enable):
                            onLocationRequest?(enable)
                        }
                    }
                }
                if buffer.count > SystemSyncWireProtocol.maxLineBytes {
                    buffer.removeAll(keepingCapacity: true)
                }
            } else if n == 0 {
                break
            } else {
                let err = errno
                if err == EINTR { continue }
                stateLock.lock()
                let isStopped = stopped
                stateLock.unlock()
                if !isStopped {
                    disconnectError = SystemSyncWireError.ioError(err)
                }
                break
            }
        }

        stop()
        _ = ownerRetention
        onDisconnect?(disconnectError)
    }
}
