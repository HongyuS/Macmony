import Foundation

/// High-level host sideload orchestrator shared by `MacmonyApp` drag-and-drop and `macmony-cli`.
///
/// Responsibilities:
/// 1. Manage per-host P-256 sideload keys and export `<sideloadDir>/trust/sideload_trust.json`
///    before VM boot so the guest registers our CA in HarmonyOS's trusted publishers list.
/// 2. Validate dropped/supplied `.hap`, `.hsp`, or `.app` packages (unpacking `.hap`/`.hsp`
///    entries from `.app` archives automatically).
/// 3. Stage packages into `<sideloadDir>/staged/<jobId>/`, sign unsigned packages (or re-sign
///    automatically if HarmonyOS rejects an untrusted signature), invoke guest `bm install` /
///    `bm dump` / `aa start` over `AF_VSOCK` port `5004`, and clean up staged files.
public final class SideloadCoordinator: @unchecked Sendable {
    public let sideloadDirectory: URL
    public let keysDirectory: URL
    private let lock = NSLock()
    private var cachedKeys: SideloadKeys?

    public init(sideloadDirectory: URL, keysDirectory: URL? = nil) {
        self.sideloadDirectory = sideloadDirectory
        self.keysDirectory = keysDirectory ?? sideloadDirectory.appendingPathComponent("keys")
    }

    /// Ensures the sideload share directory, per-host keys, and `<sideloadDir>/trust/sideload_trust.json`
    /// exist before booting the VM.
    @discardableResult
    public func prepareTrustBeforeBoot() throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: sideloadDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(
            at: sideloadDirectory.appendingPathComponent(SideloadWire.stagedDirectoryName),
            withIntermediateDirectories: true
        )
        let keys = try loadKeys()
        return try HAPSigner.writeTrustBundle(keys: keys, toSideloadDirectory: sideloadDirectory)
    }

    /// Validates, stages, optionally signs (when `allowLocalResign` is true and packages are
    /// unsigned or rejected as untrusted), installs, verifies, and optionally launches one or
    /// more HarmonyOS `.hap`, `.hsp`, or `.app` files over an active `SideloadSession`.
    ///
    /// Pass `allowLocalResign: false` for official pre-signed packages whose original signature
    /// and validated filenames must be preserved untouched.
    public func installPackages(
        urls: [URL],
        session: SideloadSession,
        autoLaunch: Bool = true,
        explicitAbility: String? = nil,
        forceResign: Bool = false,
        allowLocalResign: Bool = true,
        timeoutSeconds: TimeInterval? = nil,
        onProgress: (@Sendable (SideloadProgress) -> Void)? = nil
    ) throws -> SideloadInstallResult {
        guard !urls.isEmpty else {
            throw SideloadError.unsupportedPackage("No package files provided")
        }
        if forceResign && !allowLocalResign {
            throw SideloadError.signingFailed("Cannot force local re-signing when allowLocalResign is false")
        }

        let fm = FileManager.default
        let jobID = "job-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8).lowercased())"
        let stagedRoot = sideloadDirectory.appendingPathComponent(SideloadWire.stagedDirectoryName)
        let jobDir = stagedRoot.appendingPathComponent(jobID)
        try fm.createDirectory(at: jobDir, withIntermediateDirectories: true)
        defer {
            onProgress?(SideloadProgress(stage: .cleanup, detail: "Removing staged files"))
            try? fm.removeItem(at: jobDir)
        }

        // 1. Stage .hap / .hsp files (expanding .app archives if supplied).
        onProgress?(SideloadProgress(stage: .staging, fraction: 0.05, detail: "Staging package files"))
        var stagedFiles: [URL] = []
        var usedOriginalNames: Set<String> = []
        var counter = 0
        for sourceURL in urls {
            guard fm.fileExists(atPath: sourceURL.path) else {
                throw SideloadError.fileNotFound(sourceURL.path)
            }
            let ext = sourceURL.pathExtension.lowercased()
            if ext == "app" {
                let archive = try HAPZipArchive(url: sourceURL)
                for entry in archive.entries where entry.name.lowercased().hasSuffix(".hap") || entry.name.lowercased().hasSuffix(".hsp") {
                    let rawName = URL(fileURLWithPath: entry.name).lastPathComponent
                    let dstName: String
                    if allowLocalResign {
                        let safe = sanitizeFilename(rawName)
                        dstName = "\(counter)-\(safe)"
                    } else {
                        dstName = try validatedOriginalFilename(rawName, seen: &usedOriginalNames)
                    }
                    let dst = jobDir.appendingPathComponent(dstName)
                    counter += 1
                    fm.createFile(atPath: dst.path, contents: nil)
                    let handle = try FileHandle(forWritingTo: dst)
                    defer { try? handle.close() }
                    try archive.streamUnpacked(entry) { chunk in
                        try handle.write(contentsOf: chunk)
                    }
                    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dst.path)
                    stagedFiles.append(dst)
                }
            } else {
                let dstName: String
                if allowLocalResign {
                    let baseName = sanitizeFilename(sourceURL.lastPathComponent)
                    let finalName = (ext == "hap" || ext == "hsp") ? baseName : "\(baseName).hap"
                    dstName = "\(counter)-\(finalName)"
                } else {
                    dstName = try validatedOriginalFilename(sourceURL.lastPathComponent, seen: &usedOriginalNames)
                }
                let dst = jobDir.appendingPathComponent(dstName)
                counter += 1
                try fm.copyItem(at: sourceURL, to: dst)
                try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dst.path)
                stagedFiles.append(dst)
            }
        }

        guard !stagedFiles.isEmpty else {
            throw SideloadError.unsupportedPackage("No .hap or .hsp packages found in input")
        }

        // 2. Inspect metadata across all staged packages.
        onProgress?(SideloadProgress(stage: .inspecting, fraction: 0.15, detail: "Validating module.json metadata"))
        let metas = try stagedFiles.map { try HAPSigner.inspect(hapURL: $0) }
        guard let primary = metas.first(where: { $0.moduleType == "entry" }) ?? metas.first else {
            throw SideloadError.invalidMetadata("Unable to identify primary HAP module")
        }

        // Group requested permissions per bundle for multi-package signing.
        var permsByBundle: [String: [String]] = [:]
        for meta in metas {
            var list = permsByBundle[meta.bundleName] ?? []
            for p in meta.requestPermissions where !list.contains(p) {
                list.append(p)
            }
            permsByBundle[meta.bundleName] = list
        }

        let targetAbility: String?
        if let explicit = explicitAbility, !explicit.isEmpty {
            if explicit.contains("/") {
                targetAbility = String(explicit.split(separator: "/", maxSplits: 1).last ?? "")
            } else {
                targetAbility = explicit
            }
        } else {
            targetAbility = primary.mainAbility
        }

        // Helper to sign all staged packages in place using local host keys.
        func signAllInPlace() throws {
            let keys = try loadKeys()
            try HAPSigner.writeTrustBundle(keys: keys, toSideloadDirectory: sideloadDirectory)
            for (index, fileURL) in stagedFiles.enumerated() {
                let fileMeta = metas[index]
                let tmpURL = fileURL.appendingPathExtension("signed")
                let total = Double(stagedFiles.count)
                try HAPSigner.sign(
                    inputURL: fileURL,
                    outputURL: tmpURL,
                    keys: keys,
                    extraPermissions: permsByBundle[fileMeta.bundleName] ?? []
                ) { frac in
                    let overall = (Double(index) + frac) / total
                    onProgress?(SideloadProgress(
                        stage: .signing,
                        fraction: 0.20 + overall * 0.30,
                        detail: "Signing \(fileURL.lastPathComponent)"
                    ))
                }
                try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tmpURL.path)
                _ = try fm.replaceItemAt(fileURL, withItemAt: tmpURL)
            }
        }

        var signedLocally = false
        let needsInitialSign = allowLocalResign && (forceResign || metas.contains(where: { !$0.isSigned }))
        if needsInitialSign {
            onProgress?(SideloadProgress(stage: .signing, fraction: 0.20, detail: "Signing package locally"))
            try signAllInPlace()
            signedLocally = true
        }

        let relativePaths = stagedFiles.map { "\(SideloadWire.stagedDirectoryName)/\(jobID)/\($0.lastPathComponent)" }

        // 3. Invoke guest install RPC over AF_VSOCK port 5004.
        onProgress?(SideloadProgress(stage: .installing, fraction: 0.55, detail: "Installing \(primary.bundleName)"))
        var result = try session.install(
            stagedRelativePaths: relativePaths,
            bundleName: primary.bundleName,
            replace: true,
            autoLaunch: autoLaunch,
            abilityName: targetAbility,
            timeoutSeconds: timeoutSeconds,
            onProgress: onProgress
        )

        // 4. If an already-signed third-party package was rejected for an untrusted certificate
        //    (not a signature conflict with an existing installation), re-sign with our trusted
        //    local key and retry when local re-signing is permitted.
        if allowLocalResign && !result.ok && !signedLocally && result.signatureUntrusted && !result.signatureConflict {
            onProgress?(SideloadProgress(
                stage: .signing,
                fraction: 0.60,
                detail: "Signature untrusted by guest — re-signing locally"
            ))
            try signAllInPlace()
            signedLocally = true
            result = try session.install(
                stagedRelativePaths: relativePaths,
                bundleName: primary.bundleName,
                replace: true,
                autoLaunch: autoLaunch,
                abilityName: targetAbility,
                timeoutSeconds: timeoutSeconds,
                onProgress: onProgress
            )
        }

        let finalResult = SideloadInstallResult(
            ok: result.ok,
            bundleName: result.bundleName.isEmpty ? primary.bundleName : result.bundleName,
            abilityName: result.abilityName.isEmpty ? (targetAbility ?? "") : result.abilityName,
            installed: result.installed,
            verified: result.verified,
            launched: result.launched,
            signedLocally: signedLocally,
            signatureUntrusted: result.signatureUntrusted,
            signatureConflict: result.signatureConflict,
            bmOutput: result.bmOutput,
            aaOutput: result.aaOutput,
            error: result.error
        )

        if finalResult.ok {
            onProgress?(SideloadProgress(stage: .completed, fraction: 1.0, detail: "Installed \(finalResult.bundleName)"))
        } else {
            onProgress?(SideloadProgress(stage: .failed, fraction: nil, detail: finalResult.error.isEmpty ? finalResult.bmOutput : finalResult.error))
        }
        return finalResult
    }

    /// Async wrapper convenient for SwiftUI `.onDrop(of: [.fileURL])` handlers.
    public func installPackagesAsync(
        urls: [URL],
        session: SideloadSession,
        autoLaunch: Bool = true,
        explicitAbility: String? = nil,
        forceResign: Bool = false,
        allowLocalResign: Bool = true,
        timeoutSeconds: TimeInterval? = nil,
        onProgress: (@Sendable (SideloadProgress) -> Void)? = nil
    ) async throws -> SideloadInstallResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let res = try self.installPackages(
                        urls: urls,
                        session: session,
                        autoLaunch: autoLaunch,
                        explicitAbility: explicitAbility,
                        forceResign: forceResign,
                        allowLocalResign: allowLocalResign,
                        timeoutSeconds: timeoutSeconds,
                        onProgress: onProgress
                    )
                    continuation.resume(returning: res)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func loadKeys() throws -> SideloadKeys {
        lock.lock()
        if let cached = cachedKeys {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let loaded = try HAPSigner.loadOrCreateKeys(in: keysDirectory)
        lock.lock()
        cachedKeys = loaded
        lock.unlock()
        return loaded
    }

    private func sanitizeFilename(_ name: String) -> String {
        let filtered = name.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-") }
        let suffix = String(filtered.suffix(80))
        return suffix.isEmpty ? "package.hap" : suffix
    }

    private func validatedOriginalFilename(_ name: String, seen: inout Set<String>) throws -> String {
        let lower = name.lowercased()
        guard !name.isEmpty,
              name.count <= 200,
              let first = name.first,
              first.isASCII && (first.isLetter || first.isNumber),
              !name.contains(".."),
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-") }),
              lower.hasSuffix(".hap") || lower.hasSuffix(".hsp")
        else {
            throw SideloadError.stagingFailed("Invalid original package filename: \(name)")
        }
        guard seen.insert(name).inserted else {
            throw SideloadError.stagingFailed("Duplicate package filename in batch: \(name)")
        }
        return name
    }
}
