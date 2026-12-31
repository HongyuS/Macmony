import Darwin
import Foundation

/// Manages a single accepted `AF_VSOCK` port `5004` connection from guest `macmony_sideloadd`.
///
/// Mirrors the ownership and lifecycle model of `DisplaySession` / `InputSession`:
/// `MacmonyVirtualMachine` accepts the connection on its `VZVirtioSocketListener` and passes
/// `connection.fileDescriptor` plus a retained wrapper as `ownerRetention`.
public final class SideloadSession: @unchecked Sendable {
    private struct PendingRequest {
        let onProgress: (@Sendable (SideloadProgress) -> Void)?
        let completion: @Sendable (Result<[String: Any], SideloadError>) -> Void
    }

    private let fd: Int32
    private let ownerRetention: AnyObject?
    private let closeFileDescriptorOnStop: Bool
    private let readQueue = DispatchQueue(label: "org.macmony.sideload.read")
    private let writeLock = NSLock()
    private let stateLock = NSLock()

    private var stopped = false
    private var nextRequestID: UInt64 = 1
    private var pending: [String: PendingRequest] = [:]
    private var _daemonInfo: SideloadDaemonInfo?
    private var readyWaiters: [@Sendable (Result<SideloadDaemonInfo, SideloadError>) -> Void] = []

    public var onReady: (@Sendable (SideloadDaemonInfo) -> Void)?
    public var onDisconnect: (@Sendable (Error?) -> Void)?

    public init(
        fileDescriptor: Int32,
        ownerRetention: AnyObject? = nil,
        closeFileDescriptorOnStop: Bool = true
    ) {
        self.fd = fileDescriptor
        self.ownerRetention = ownerRetention
        self.closeFileDescriptorOnStop = closeFileDescriptorOnStop
    }

    public var daemonInfo: SideloadDaemonInfo? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _daemonInfo
    }

    public var isReady: Bool {
        daemonInfo != nil
    }

    public func start() {
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        readQueue.async { [weak self] in
            self?.runReadLoop()
        }
    }

    public func stop() {
        finish(with: nil)
    }

    /// Waits synchronously until guest `macmony_sideloadd` sends its `ready` handshake.
    public func waitUntilReady(timeoutSeconds: Double = 30.0) throws -> SideloadDaemonInfo {
        stateLock.lock()
        if let info = _daemonInfo {
            stateLock.unlock()
            return info
        }
        if stopped {
            stateLock.unlock()
            throw SideloadError.notConnected
        }
        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox<SideloadDaemonInfo>()
        readyWaiters.append { result in
            box.set(result)
            sem.signal()
        }
        stateLock.unlock()

        guard sem.wait(timeout: .now() + timeoutSeconds) == .success else {
            throw SideloadError.timeout("Waiting for guest macmony_sideloadd ready handshake")
        }
        return try box.get()
    }

    // MARK: - RPC Operations (Synchronous)

    public func ping(timeoutSeconds: Double = 15.0) throws -> SideloadPingResult {
        let resp = try sendRequest(op: "ping", fields: [:], timeoutSeconds: timeoutSeconds, onProgress: nil)
        let apiVersion: Int?
        if let num = resp["api_version"] as? NSNumber,
           CFGetTypeID(num) != CFBooleanGetTypeID(),
           num.intValue > 0
        {
            apiVersion = num.intValue
        } else {
            apiVersion = nil
        }
        let oobeCompleted: Bool?
        if let num = resp["oobe_completed"] as? NSNumber,
           CFGetTypeID(num) == CFBooleanGetTypeID()
        {
            oobeCompleted = num.boolValue
        } else {
            oobeCompleted = nil
        }
        return SideloadPingResult(
            ok: resp["ok"] as? Bool ?? false,
            bootCompleted: resp["boot_completed"] as? Bool ?? false,
            bmsReady: resp["bms_ready"] as? Bool ?? false,
            apiVersion: apiVersion,
            oobeCompleted: oobeCompleted,
            error: resp["error"] as? String ?? ""
        )
    }

    public func install(
        stagedRelativePaths: [String],
        bundleName: String,
        replace: Bool = true,
        autoLaunch: Bool = false,
        abilityName: String? = nil,
        timeoutSeconds: TimeInterval? = nil,
        onProgress: (@Sendable (SideloadProgress) -> Void)? = nil
    ) throws -> SideloadInstallResult {
        var fields: [String: Any] = [
            "paths": stagedRelativePaths,
            "replace": replace,
            "bundle": bundleName,
            "launch": autoLaunch,
        ]
        if let ability = abilityName, !ability.isEmpty {
            fields["ability"] = ability
        }
        let effectiveTimeout: TimeInterval
        if let timeoutSeconds {
            let clamped = max(1.0, min(600.0, timeoutSeconds))
            fields["timeout_sec"] = Int(clamped.rounded(.up))
            // Allow transport/copy headroom on long installs so guest timeout_sec fires first.
            effectiveTimeout = clamped >= 30.0 ? clamped + 15.0 : clamped
        } else {
            effectiveTimeout = 315.0
        }
        let resp = try sendRequest(op: "install", fields: fields, timeoutSeconds: effectiveTimeout, onProgress: onProgress)
        let bmOutput = resp["bm_output"] as? String ?? ""
        let errorText = resp["error"] as? String ?? ""
        let sigConflict = (resp["signature_conflict"] as? Bool ?? false)
            || SideloadWire.isSignatureConflict(bmOutput)
            || SideloadWire.isSignatureConflict(errorText)
        let sigUntrusted = sigConflict ? false : (resp["signature_untrusted"] as? Bool ?? false)
        return SideloadInstallResult(
            ok: resp["ok"] as? Bool ?? false,
            bundleName: resp["bundle"] as? String ?? bundleName,
            abilityName: resp["ability"] as? String ?? (abilityName ?? ""),
            installed: resp["installed"] as? Bool ?? false,
            verified: resp["verified"] as? Bool ?? false,
            launched: resp["launched"] as? Bool ?? false,
            signedLocally: false,
            signatureUntrusted: sigUntrusted,
            signatureConflict: sigConflict,
            bmOutput: bmOutput,
            aaOutput: resp["aa_output"] as? String ?? "",
            error: errorText
        )
    }

    /// Queries installed bundle versions via `op: "versions"`, optionally filtered to `bundles`.
    public func listInstalledVersions(
        bundles: [String]? = nil,
        timeout: TimeInterval = 60.0
    ) throws -> [String: InstalledBundleVersion] {
        var fields: [String: Any] = [:]
        if let bundles {
            fields["bundles"] = bundles
        }
        let resp = try sendRequest(op: "versions", fields: fields, timeoutSeconds: timeout, onProgress: nil)
        guard resp["ok"] as? Bool == true else {
            let detail = resp["error"] as? String ?? "versions query failed"
            throw SideloadError.protocolError(detail)
        }
        guard let rawMap = resp["installed"] as? [String: Any] else {
            return [:]
        }
        var result: [String: InstalledBundleVersion] = [:]
        result.reserveCapacity(rawMap.count)
        for (bundle, value) in rawMap {
            guard let entry = value as? [String: Any] else { continue }
            let code: Int
            if let num = entry["version_code"] as? NSNumber,
               CFGetTypeID(num) != CFBooleanGetTypeID()
            {
                code = Int(num.int64Value)
            } else {
                code = 0
            }
            let name = entry["version_name"] as? String ?? ""
            result[bundle] = InstalledBundleVersion(versionCode: code, versionName: name)
        }
        return result
    }

    public func launch(
        bundleName: String,
        abilityName: String? = nil,
        timeoutSeconds: Double = 30.0
    ) throws -> SideloadLaunchResult {
        var fields: [String: Any] = ["bundle": bundleName]
        if let ability = abilityName, !ability.isEmpty {
            fields["ability"] = ability
        }
        let resp = try sendRequest(op: "launch", fields: fields, timeoutSeconds: timeoutSeconds, onProgress: nil)
        return SideloadLaunchResult(
            ok: resp["ok"] as? Bool ?? false,
            bundleName: resp["bundle"] as? String ?? bundleName,
            abilityName: resp["ability"] as? String ?? (abilityName ?? ""),
            aaOutput: resp["aa_output"] as? String ?? "",
            error: resp["error"] as? String ?? ""
        )
    }

    public func listBundles(timeoutSeconds: Double = 30.0) throws -> SideloadListResult {
        let resp = try sendRequest(op: "list", fields: [:], timeoutSeconds: timeoutSeconds, onProgress: nil)
        return SideloadListResult(
            ok: resp["ok"] as? Bool ?? false,
            bundles: resp["bundles"] as? [String] ?? [],
            error: resp["error"] as? String ?? ""
        )
    }

    public func dumpBundle(bundleName: String, timeoutSeconds: Double = 30.0) throws -> SideloadDumpResult {
        let resp = try sendRequest(op: "dump", fields: ["bundle": bundleName], timeoutSeconds: timeoutSeconds, onProgress: nil)
        return SideloadDumpResult(
            ok: resp["ok"] as? Bool ?? false,
            bundleName: resp["bundle"] as? String ?? bundleName,
            mainAbility: resp["ability"] as? String ?? "",
            dump: resp["dump"] as? String ?? "",
            error: resp["error"] as? String ?? ""
        )
    }

    public func uninstall(bundleName: String, timeoutSeconds: Double = 60.0) throws -> SideloadUninstallResult {
        let resp = try sendRequest(op: "uninstall", fields: ["bundle": bundleName], timeoutSeconds: timeoutSeconds, onProgress: nil)
        return SideloadUninstallResult(
            ok: resp["ok"] as? Bool ?? false,
            bundleName: resp["bundle"] as? String ?? bundleName,
            bmOutput: resp["bm_output"] as? String ?? "",
            error: resp["error"] as? String ?? ""
        )
    }

    // MARK: - Core NDJSON Transport

    private func sendRequest(
        op: String,
        fields: [String: Any],
        timeoutSeconds: Double,
        onProgress: (@Sendable (SideloadProgress) -> Void)?
    ) throws -> [String: Any] {
        let sem = DispatchSemaphore(value: 0)
        let box = DictResultBox()

        stateLock.lock()
        guard !stopped else {
            stateLock.unlock()
            throw SideloadError.notConnected
        }
        let reqID = String(nextRequestID)
        nextRequestID += 1
        pending[reqID] = PendingRequest(onProgress: onProgress) { result in
            box.set(result)
            sem.signal()
        }
        stateLock.unlock()

        var payload = fields
        payload["id"] = reqID
        payload["op"] = op

        do {
            var data = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
            data.append(0x0A) // newline delimiter
            try writeAll(data)
        } catch {
            stateLock.lock()
            pending.removeValue(forKey: reqID)
            stateLock.unlock()
            throw SideloadError.protocolError("Failed to write \(op) request: \(error.localizedDescription)")
        }

        guard sem.wait(timeout: .now() + timeoutSeconds) == .success else {
            stateLock.lock()
            pending.removeValue(forKey: reqID)
            stateLock.unlock()
            throw SideloadError.timeout("Guest did not respond to '\(op)' within \(Int(timeoutSeconds))s")
        }

        return try box.get()
    }

    private func writeAll(_ data: Data) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw SideloadError.protocolError("Socket write failed: errno=\(errno)")
                }
                if n == 0 {
                    throw SideloadError.notConnected
                }
                written += n
            }
        }
    }

    private func runReadLoop() {
        var lineBuffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                finish(with: SideloadError.protocolError("Socket read failed: errno=\(errno)"))
                return
            }
            if n == 0 {
                finish(with: nil)
                return
            }

            lineBuffer.append(contentsOf: chunk[0..<n])
            if lineBuffer.count > SideloadWire.maxLineBytes {
                finish(with: SideloadError.protocolError("Incoming NDJSON line exceeded limit"))
                return
            }

            while let nlIndex = lineBuffer.firstIndex(of: 0x0A) {
                let lineData = lineBuffer.subdata(in: 0..<nlIndex)
                lineBuffer.removeSubrange(0...nlIndex)
                if !lineData.isEmpty {
                    handleLine(lineData)
                }
            }
        }
    }

    private func handleLine(_ lineData: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let type = obj["type"] as? String
        else {
            return
        }

        switch type {
        case "ready":
            let info = SideloadDaemonInfo(
                protocolVersion: (obj["version"] as? NSNumber)?.intValue ?? 1,
                sideloadDir: obj["sideload_dir"] as? String ?? "/mnt/sideload",
                trustApplied: obj["trust_applied"] as? Bool ?? false
            )
            stateLock.lock()
            _daemonInfo = info
            let waiters = readyWaiters
            readyWaiters.removeAll()
            let cb = onReady
            stateLock.unlock()

            for waiter in waiters {
                waiter(.success(info))
            }
            cb?(info)

        case "progress":
            guard let id = obj["id"] as? String else { return }
            let stageRaw = obj["stage"] as? String ?? "installing"
            let stage = SideloadStage(rawValue: stageRaw) ?? .installing
            let detail = obj["detail"] as? String ?? ""
            let fraction = (obj["fraction"] as? NSNumber)?.doubleValue

            stateLock.lock()
            let req = pending[id]
            stateLock.unlock()
            req?.onProgress?(SideloadProgress(stage: stage, fraction: fraction, detail: detail))

        case "result":
            guard let id = obj["id"] as? String else { return }
            stateLock.lock()
            let req = pending.removeValue(forKey: id)
            stateLock.unlock()
            req?.completion(.success(obj))

        default:
            break
        }
    }

    private func finish(with error: Error?) {
        stateLock.lock()
        guard !stopped else {
            stateLock.unlock()
            return
        }
        stopped = true
        let pendingRequests = Array(pending.values)
        pending.removeAll()
        let waiters = readyWaiters
        readyWaiters.removeAll()
        let disconnectCB = onDisconnect
        stateLock.unlock()

        _ = Darwin.shutdown(fd, SHUT_RDWR)
        if closeFileDescriptorOnStop {
            _ = Darwin.close(fd)
        }
        _ = ownerRetention

        let failError = (error as? SideloadError) ?? SideloadError.notConnected
        for req in pendingRequests {
            req.completion(.failure(failError))
        }
        for waiter in waiters {
            waiter(.failure(failError))
        }
        disconnectCB?(error)
    }
}

private final class ResultBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<T, SideloadError>?

    func set(_ result: Result<T, SideloadError>) {
        lock.lock()
        value = result
        lock.unlock()
    }

    func get() throws -> T {
        lock.lock(); defer { lock.unlock() }
        switch value {
        case .success(let v):
            return v
        case .failure(let err):
            throw err
        case .none:
            throw SideloadError.notConnected
        }
    }
}

private final class DictResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<[String: Any], SideloadError>?

    func set(_ result: Result<[String: Any], SideloadError>) {
        lock.lock()
        value = result
        lock.unlock()
    }

    func get() throws -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        switch value {
        case .success(let v):
            return v
        case .failure(let err):
            throw err
        case .none:
            throw SideloadError.notConnected
        }
    }
}
