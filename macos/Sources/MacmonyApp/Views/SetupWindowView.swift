import AppKit
import MacmonyVMM
import SwiftUI
import UniformTypeIdentifiers

/// Calm, fixed-size (~560×450) 2-stage Setup Window guiding new users straight from
/// HarmonyOS PC system selection (official download or local `.zip` import) through
/// clean automated installation to first launch, with zero hardware-check or permission bloat.
struct SetupWindowView: View {
    @Bindable var store: MacmonyAppStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.dismiss) private var dismiss
    @State private var isRedirectingAway = false
    @State private var hostingWindow: NSWindow?

    private enum Stage {
        case chooseSource
        case installing
        case completed
    }

    private enum FirmwareSourceMode: String, CaseIterable, Identifiable {
        case downloadOfficial
        case importLocal

        var id: String { rawValue }
    }

    private static let peakRequiredBytes: Int64 = 25 * 1024 * 1024 * 1024

    @State private var stage: Stage = .chooseSource
    @State private var bundledRuntime: OOBEGuestRuntimeBundle? = OOBEBridge.discoverBundledRuntime()
    @State private var targetDataDirectoryPath: String = ""
    @State private var availableDiskBytes: Int64 = 0
    @State private var existingFolderError: String?

    // Stage 1: System source selection
    @State private var firmwareMode: FirmwareSourceMode = .downloadOfficial
    @State private var showCustomURLDisclosure: Bool = false
    @State private var customURLText: String = ""
    @State private var customURLError: String?
    @State private var deleteArchiveAfterSetup: Bool = true
    @State private var localZipURL: URL?
    @State private var inspectedLocalZip: OOBEInspectedFirmwareZip?
    @State private var inspectingLocalZip: Bool = false
    @State private var localZipError: String?
    @State private var isDropTargeted: Bool = false

    // Stage 2: Clean progress & completion
    @State private var overallProgress: Double = 0.0
    @State private var isDownloadingPhase: Bool = false
    @State private var downloadProgress: OOBEFirmwareDownloadProgress?
    @State private var downloadExpectedBytes: Int64?
    @State private var isDownloadPaused: Bool = false
    @State private var stageHeadline: String = ""
    @State private var stageDetail: String = ""
    @State private var installError: String?
    @State private var isInstalling: Bool = false
    @State private var activeDownloader: OOBEFirmwareDownloader?
    @State private var activeDownloadPartURL: URL?
    @State private var installTask: Task<Void, Never>?

    private var effectiveTargetDataDir: URL {
        if !targetDataDirectoryPath.isEmpty {
            return URL(fileURLWithPath: targetDataDirectoryPath)
        }
        if !store.profile.dataDirectoryPath.isEmpty {
            let candidate = URL(fileURLWithPath: store.profile.dataDirectoryPath)
            if FileManager.default.fileExists(atPath: candidate.path)
                || !(ProcessInfo.processInfo.environment["MACMONY_DATA_DIR"] ?? "").isEmpty
            {
                return candidate
            }
        }
        return ContainerProfile.defaultApplicationSupportDataDirectory()
    }

    private var resolvedDownloadURL: URL? {
        let trimmed = customURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return OOBEFirmwareOffer.matebookProDefault.url
        }
        return try? OOBEBridge.validateHOTAURL(trimmed)
    }

    private var canStartInstallation: Bool {
        guard bundledRuntime?.supportsProvisioning == true else { return false }
        switch firmwareMode {
        case .downloadOfficial:
            return resolvedDownloadURL != nil && customURLError == nil
        case .importLocal:
            return inspectedLocalZip != nil && !inspectingLocalZip && localZipError == nil
        }
    }

    private var hasLowFreeSpace: Bool {
        availableDiskBytes > 0 && availableDiskBytes < Self.peakRequiredBytes
    }

    var body: some View {
        ZStack {
            Color.clear
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
                .allowsWindowActivationEvents(true)

            VStack(spacing: 0) {
                Group {
                    switch stage {
                    case .chooseSource:
                        chooseSourceView
                    case .installing:
                        installingView
                    case .completed:
                        completedView
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 560, height: 450)
        .opacity(isRedirectingAway ? 0 : 1)
        .background(HostingWindowAccessor { window in
            hostingWindow = window
        })
        .navigationTitle(L10n.tr("window.setup.title"))
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .onAppear {
            if let redirect = store.consumeInitialLaunchRedirect(from: .setup) {
                isRedirectingAway = true
                store.beginWindowTransition()
                switch redirect {
                case .control:
                    openWindow(id: "control")
                case .display:
                    openWindow(id: "display", value: "primary")
                case .setup:
                    break
                }
                Task { @MainActor in
                    await Task.yield()
                    dismiss()
                    dismissWindow(id: "setup")
                    try? await Task.sleep(for: .milliseconds(50))
                    dismiss()
                    dismissWindow(id: "setup")
                    if let win = hostingWindow, win.isVisible {
                        win.close()
                    }
                }
                return
            }
            if targetDataDirectoryPath.isEmpty {
                targetDataDirectoryPath = effectiveTargetDataDir.path
            }
            refreshEnvironment()
        }
        .onDisappear {
            cancelActiveInstallation(resetUI: false)
        }
    }

    // MARK: - Stage 1: Choose HarmonyOS System

    private var chooseSourceView: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Header
                    HStack(spacing: 14) {
                        MacmonyAppIconView(size: 56)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L10n.tr("setup.welcome.title"))
                                .font(.title2.weight(.semibold))
                            Text(L10n.tr("setup.welcome.subtitle"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.top, 2)

                    // Two calm, crisp high-contrast selectable cards
                    VStack(spacing: 10) {
                        officialDownloadCard
                        localImportCard
                    }

                    // Compact options box (hides archive cleanup row when importing local file)
                    VStack(spacing: 0) {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("setup.options.dataLocation"))
                                    .font(.callout.weight(.medium))
                                Text(abbreviatePath(effectiveTargetDataDir.path))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(effectiveTargetDataDir.path)
                            }
                            Spacer(minLength: 8)
                            if hasLowFreeSpace {
                                Label(
                                    L10n.fmt("setup.options.lowSpaceWarning", OOBEFormatters.byteCount(availableDiskBytes)),
                                    systemImage: "exclamationmark.triangle.fill"
                                )
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                            } else if availableDiskBytes > 0 {
                                Text(L10n.fmt("setup.options.freeSpace", OOBEFormatters.byteCount(availableDiskBytes)))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Button(L10n.tr("setup.options.change")) {
                                chooseTargetStorageFolder()
                            }
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)

                        if firmwareMode == .downloadOfficial {
                            Divider().padding(.leading, 12)

                            HStack {
                                Toggle(L10n.tr("setup.options.deleteArchive"), isOn: $deleteArchiveAfterSetup)
                                    .font(.callout)
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        }
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
                            .overlay {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                            }
                    )

                    if let folderErr = existingFolderError {
                        Label(folderErr, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if bundledRuntime?.supportsProvisioning != true {
                        Label(L10n.tr("setup.warning.runtimeUnavailable"), systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 26)
                .padding(.top, 10)
                .padding(.bottom, 14)
            }
            .scrollBounceBehavior(.basedOnSize)

            Divider()

            HStack {
                Button(L10n.tr("setup.action.useExistingFolder")) {
                    chooseExistingFolderAndSwitch()
                }
                .buttonStyle(.link)
                .font(.callout)

                Spacer()

                Button(L10n.tr("setup.action.startInstall")) {
                    beginInstallation()
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(!canStartInstallation)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 13)
        }
    }

    private var officialDownloadCard: some View {
        let offer = OOBEFirmwareOffer.matebookProDefault
        let isSelected = firmwareMode == .downloadOfficial
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.title2)
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("setup.card.download.title"))
                        .font(.callout.weight(.semibold))
                    Text(
                        L10n.fmt(
                            "setup.card.download.subtitle",
                            offer.name,
                            offer.version,
                            OOBEFormatters.byteCount(offer.expectedBytes)
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }

                Spacer(minLength: 8)

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                firmwareMode = .downloadOfficial
                existingFolderError = nil
            }

            if isSelected {
                DisclosureGroup(L10n.tr("setup.customURL.title"), isExpanded: $showCustomURLDisclosure) {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField(
                            L10n.tr("setup.customURL.placeholder"),
                            text: $customURLText,
                            prompt: Text("https://update.dbankcdn.com/…/update_full_base.zip")
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        .onChange(of: customURLText) { _, newValue in
                            validateCustomURLInput(newValue)
                        }

                        if let err = customURLError {
                            Text(err)
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 40)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(cardBackground(isSelected: isSelected, isTargeted: false))
    }

    private var localImportCard: some View {
        let isSelected = firmwareMode == .importLocal
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: inspectedLocalZip != nil ? "doc.zipper" : "tray.and.arrow.down.fill")
                    .font(.title2)
                    .foregroundStyle(inspectedLocalZip != nil ? .green : (isSelected ? Color.accentColor : .secondary))
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("setup.card.import.title"))
                        .font(.callout.weight(.semibold))
                    if inspectingLocalZip {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(L10n.tr("setup.card.import.inspecting"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if let zip = inspectedLocalZip {
                        Text(
                            L10n.fmt(
                                "setup.card.import.inspected",
                                zip.model.isEmpty ? "HAD-W24" : zip.model,
                                zip.version.isEmpty ? L10n.tr("setup.card.import.officialPackage") : zip.version,
                                OOBEFormatters.byteCount(zip.fileSizeBytes)
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    } else {
                        Text(L10n.tr("setup.card.import.subtitle"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                Button(L10n.tr("setup.card.import.chooseFile")) {
                    firmwareMode = .importLocal
                    chooseLocalFirmwareArchive()
                }
                .controlSize(.small)

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                firmwareMode = .importLocal
                existingFolderError = nil
            }

            if let err = localZipError, isSelected {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(.leading, 40)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(cardBackground(isSelected: isSelected, isTargeted: isDropTargeted))
        .dropDestination(for: URL.self) { urls, _ in
            firmwareMode = .importLocal
            guard let first = urls.first(where: { $0.pathExtension.lowercased() == "zip" }) else {
                localZipError = L10n.tr("setup.card.import.onlyZip")
                return false
            }
            inspectSelectedZip(first)
            return true
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
    }

    private func cardBackground(isSelected: Bool, isTargeted: Bool) -> some View {
        let strokeColor: Color = isTargeted
            ? Color.accentColor
            : (isSelected ? Color.accentColor.opacity(0.9) : Color.primary.opacity(0.10))
        return RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor).opacity(isSelected ? 0.92 : 0.72))
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.07) : Color.clear)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(strokeColor, lineWidth: isSelected || isTargeted ? 1.5 : 1)
            }
    }

    // MARK: - Stage 2: Installing

    private var installingView: some View {
        VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 18) {
                MacmonyAppIconView(size: 64)

                VStack(spacing: 6) {
                    Text(stageHeadline.isEmpty ? L10n.tr("setup.progress.deploying") : stageHeadline)
                        .font(.title3.weight(.semibold))
                        .multilineTextAlignment(.center)

                    ProgressView(value: overallProgress, total: 1.0)
                        .progressViewStyle(.linear)
                        .frame(width: 340)
                        .padding(.top, 4)

                    if let err = installError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                            .frame(maxWidth: 420)
                            .padding(.top, 4)
                    } else if isDownloadingPhase, let dl = downloadProgress {
                        let total = dl.totalBytes > 0 ? dl.totalBytes : (downloadExpectedBytes ?? 0)
                        let transferred = total > 0
                            ? "\(OOBEFormatters.byteCount(dl.bytesDownloaded)) / \(OOBEFormatters.byteCount(total))"
                            : OOBEFormatters.byteCount(dl.bytesDownloaded)
                        if isDownloadPaused {
                            Text(L10n.fmt("setup.progress.pausedDetail", transferred))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.orange)
                        } else {
                            Text("\(transferred) · \(OOBEFormatters.speed(dl.bytesPerSecond)) · \(OOBEFormatters.eta(dl.etaSeconds))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        let pct = Int((overallProgress * 100).rounded())
                        Text(stageDetail.isEmpty ? "\(pct)%" : "\(stageDetail) · \(pct)%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 32)

            Spacer()

            Divider()

            HStack {
                Button(L10n.tr("common.cancel")) {
                    cancelActiveInstallation(resetUI: true)
                    stage = .chooseSource
                }

                Spacer()

                if installError != nil {
                    Button(L10n.tr("setup.action.back")) {
                        cancelActiveInstallation(resetUI: true)
                        stage = .chooseSource
                    }
                    Button(L10n.tr("common.retry")) {
                        beginInstallation()
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                } else if isDownloadingPhase {
                    Button(isDownloadPaused ? L10n.tr("setup.progress.resume") : L10n.tr("setup.progress.pause")) {
                        toggleDownloadPauseResume()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 13)
        }
    }

    // MARK: - Stage 2 Complete: Ready to Launch

    private var completedView: some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 54))
                .foregroundStyle(.green)

            VStack(spacing: 6) {
                Text(L10n.tr("setup.ready.title"))
                    .font(.title2.weight(.semibold))
                Text(store.installedFirmwareShortLabel)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 10) {
                Button {
                    launchHarmonyOSFromSetup()
                } label: {
                    Label(L10n.tr("setup.action.startHarmonyOS"), systemImage: "play.fill")
                        .frame(minWidth: 168)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(!store.profile.isReadyToBoot)

                HStack(spacing: 16) {
                    Button(L10n.tr("setup.action.browseApps")) {
                        store.beginWindowTransition()
                        openWindow(id: "control")
                        openWindow(id: "app-center")
                        dismissWindow(id: "setup")
                    }
                    .buttonStyle(.link)
                    .font(.callout)
                    .disabled(!store.profile.isReadyToBoot)

                    Button(L10n.tr("setup.action.finishLater")) {
                        store.beginWindowTransition()
                        openWindow(id: "control")
                        dismissWindow(id: "setup")
                    }
                    .buttonStyle(.link)
                    .font(.callout)
                }
            }
            .padding(.top, 4)

            Spacer()
        }
        .padding(.horizontal, 36)
    }

    // MARK: - Actions & Pipeline Orchestration

    private func refreshEnvironment() {
        bundledRuntime = OOBEBridge.discoverBundledRuntime()
        availableDiskBytes = OOBEBridge.availableDiskSpaceBytes(at: effectiveTargetDataDir)
    }

    private func validateCustomURLInput(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            customURLError = nil
            return
        }
        do {
            _ = try OOBEBridge.validateHOTAURL(trimmed)
            customURLError = nil
        } catch {
            customURLError = OOBEBridge.localizedFirmwareError(error)
        }
    }

    private func chooseTargetStorageFolder() {
        let panel = NSOpenPanel()
        panel.title = L10n.tr("setup.options.chooseStorageTitle")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = effectiveTargetDataDir
        if panel.runModal() == .OK, let url = panel.url {
            targetDataDirectoryPath = url.path
            availableDiskBytes = OOBEBridge.availableDiskSpaceBytes(at: url)
        }
    }

    private func chooseExistingFolderAndSwitch() {
        existingFolderError = nil
        if store.chooseExistingDataDirectory() {
            store.beginWindowTransition()
            openWindow(id: "control")
            dismissWindow(id: "setup")
        } else if let err = store.dataDirectoryError {
            existingFolderError = err
        }
    }

    private func chooseLocalFirmwareArchive() {
        let panel = NSOpenPanel()
        panel.title = L10n.tr("setup.card.import.panelTitle")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.zip]
        if panel.runModal() == .OK, let url = panel.url {
            inspectSelectedZip(url)
        }
    }

    private func inspectSelectedZip(_ url: URL) {
        localZipURL = url
        inspectedLocalZip = nil
        localZipError = nil
        inspectingLocalZip = true

        Task {
            let result: Result<OOBEInspectedFirmwareZip, Error> = await Task.detached(priority: .userInitiated) {
                Result { try OOBEBridge.inspectLocalFirmwareZip(at: url) }
            }.value
            await MainActor.run {
                inspectingLocalZip = false
                switch result {
                case .success(let inspected):
                    inspectedLocalZip = inspected
                    localZipError = nil
                case .failure(let error):
                    inspectedLocalZip = nil
                    localZipError = OOBEBridge.localizedFirmwareError(error)
                }
            }
        }
    }

    private func launchHarmonyOSFromSetup() {
        store.profile.ensureDefaultSharedFolderIfNeeded()
        store.startVM()
        if store.runState.isActive || store.isUpgradingRuntime {
            store.beginWindowTransition()
            openWindow(id: "display", value: "primary")
            dismissWindow(id: "setup")
        }
    }

    private func beginInstallation() {
        guard let runtime = bundledRuntime, runtime.supportsProvisioning else {
            installError = OOBEBridge.localizedMaintenanceError(MaintenanceError.runtimeMissingProvisioningSupport)
            return
        }

        stage = .installing
        installError = nil
        overallProgress = 0.0
        downloadProgress = nil
        isDownloadPaused = false
        isInstalling = true
        isDownloadingPhase = (firmwareMode == .downloadOfficial)
        stageHeadline = isDownloadingPhase
            ? L10n.tr("setup.progress.downloading")
            : L10n.tr("setup.progress.deploying")
        stageDetail = ""

        let targetRoot = effectiveTargetDataDir
        let containerDir = targetRoot
            .appendingPathComponent("containers")
            .appendingPathComponent(ContainerProfile.defaultContainerName)
        let firmwareDir = targetRoot
            .appendingPathComponent("firmware")
            .appendingPathComponent(OOBEFirmwareOffer.matebookProDefault.id)

        let mode = firmwareMode
        let downloadURL = resolvedDownloadURL
        let expectedBytes: Int64? = customURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? OOBEFirmwareOffer.matebookProDefault.expectedBytes
            : nil
        downloadExpectedBytes = expectedBytes
        let importedURL = localZipURL
        let inspectedZipSnapshot = inspectedLocalZip
        let deleteAfter = (mode == .downloadOfficial) && deleteArchiveAfterSetup

        installTask?.cancel()
        installTask = Task { @MainActor in
            do {
                try FileManager.default.createDirectory(at: containerDir, withIntermediateDirectories: true)
                let sharedDir = targetRoot.appendingPathComponent("Shared")
                try? FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)

                let zipURL: URL
                if mode == .downloadOfficial {
                    guard let remoteURL = downloadURL else {
                        throw OOBEFirmwareError.invalidURL
                    }
                    isDownloadingPhase = true
                    stageHeadline = L10n.tr("setup.progress.downloading")
                    zipURL = try await runResumableDownload(
                        url: remoteURL,
                        expectedBytes: expectedBytes,
                        destinationURL: firmwareDir.appendingPathComponent("update_full_base.zip")
                    )
                    isDownloadingPhase = false
                    overallProgress = 0.45
                } else {
                    guard let local = importedURL else {
                        throw FirmwareError.invalidArchive(L10n.tr("error.firmware.fileNotFound"))
                    }
                    zipURL = local
                    isDownloadingPhase = false
                    overallProgress = 0.08
                }

                stageHeadline = L10n.tr("setup.progress.deploying")
                stageDetail = ""

                let result = try await OOBEBridge.provisionRootfs(
                    zipURL: zipURL,
                    containerDir: containerDir,
                    runtimeBundle: runtime,
                    logicalSizeGB: 64,
                    includeLLM: false,
                    deleteZipAfter: deleteAfter,
                    timezone: TimeZone.current.identifier
                ) { progress in
                    Task { @MainActor in
                        applyMaintenanceProgress(progress, hadDownloadStep: mode == .downloadOfficial)
                    }
                }

                guard result.ok else {
                    throw MaintenanceError.operationFailed(
                        op: "provision",
                        detail: result.error.isEmpty ? L10n.tr("setup.progress.genericError") : result.error
                    )
                }

                if let version = result.runtimeVersion ?? runtime.manifest?.runtimeVersion, !version.isEmpty {
                    try? OOBEBridge.saveInstalledRuntimeVersion(version, for: containerDir)
                }

                if OOBEBridge.installedFirmware(for: containerDir) == nil {
                    let iso = ISO8601DateFormatter().string(from: Date())
                    let fwInfo: OOBEInstalledFirmwareInfo
                    if let zip = inspectedZipSnapshot, !zip.version.isEmpty {
                        fwInfo = OOBEInstalledFirmwareInfo(
                            model: zip.model.isEmpty ? "HAD-W24" : zip.model,
                            version: zip.version,
                            versionCode: zip.versionCode,
                            updatedAt: iso
                        )
                    } else {
                        let offer = OOBEFirmwareOffer.matebookProDefault
                        fwInfo = OOBEInstalledFirmwareInfo(
                            model: offer.model,
                            version: offer.version,
                            versionCode: "20700105",
                            updatedAt: iso
                        )
                    }
                    try? OOBEBridge.saveInstalledFirmware(fwInfo, for: containerDir)
                }

                overallProgress = 1.0
                var updatedProfile = store.profile
                updatedProfile.name = ContainerProfile.defaultContainerName
                updatedProfile.applyDataDirectory(targetRoot, preferredContainerName: ContainerProfile.defaultContainerName)
                updatedProfile.sharedFolderPath = sharedDir.path
                store.profile = updatedProfile
                store.refreshDiskUsage()
                store.refreshInstalledFirmware()

                isInstalling = false
                stage = .completed
            } catch is CancellationError {
                isInstalling = false
            } catch let fwErr as OOBEFirmwareError where fwErr == .cancelled {
                if !isDownloadPaused {
                    isInstalling = false
                }
            } catch let maintErr as MaintenanceError where maintErr == .cancelled {
                isInstalling = false
            } catch {
                isInstalling = false
                if Task.isCancelled {
                    return
                }
                installError = OOBEBridge.localizedFirmwareError(error)
            }
        }
    }

    private func runResumableDownload(
        url: URL,
        expectedBytes: Int64?,
        destinationURL: URL
    ) async throws -> URL {
        activeDownloadPartURL = URL(fileURLWithPath: destinationURL.path + ".part")
        defer { activeDownloadPartURL = nil }
        while true {
            try Task.checkCancellation()
            let downloader = OOBEBridge.makeFirmwareDownloader()
            activeDownloader = downloader
            isDownloadPaused = false
            stageHeadline = L10n.tr("setup.progress.downloading")

            do {
                let resultURL = try await downloader.download(
                    url: url,
                    expectedBytes: expectedBytes,
                    destinationURL: destinationURL
                ) { progress in
                    Task { @MainActor in
                        downloadProgress = progress
                        overallProgress = progress.fractionCompleted * 0.45
                    }
                }
                activeDownloader = nil
                return resultURL
            } catch let fwErr as OOBEFirmwareError where fwErr == .cancelled && isDownloadPaused {
                while isDownloadPaused {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .milliseconds(150))
                }
            }
        }
    }

    private func toggleDownloadPauseResume() {
        if isDownloadPaused {
            isDownloadPaused = false
        } else {
            isDownloadPaused = true
            activeDownloader?.pause()
        }
    }

    private func applyMaintenanceProgress(_ progress: OOBEMaintenanceProgress, hadDownloadStep: Bool) {
        let baseOffset = hadDownloadStep ? 0.45 : 0.08
        let span = 1.0 - baseOffset
        overallProgress = min(0.99, baseOffset + (Double(max(0, min(100, progress.percent))) / 100.0) * span)
        switch progress.phase {
        case "format", "inspect":
            stageHeadline = L10n.tr("setup.progress.verifying")
        case "verify_fsck", "done":
            stageHeadline = L10n.tr("setup.progress.finalizing")
        default:
            stageHeadline = L10n.tr("setup.progress.deploying")
        }
        stageDetail = progress.detail
    }

    private func cancelActiveInstallation(resetUI: Bool) {
        let partURL = activeDownloadPartURL
        activeDownloader?.cancel()
        activeDownloader = nil
        installTask?.cancel()
        installTask = nil
        isDownloadPaused = false
        isInstalling = false
        isDownloadingPhase = false
        activeDownloadPartURL = nil
        if resetUI {
            if let partURL {
                try? FileManager.default.removeItem(at: partURL)
            }
            installError = nil
            overallProgress = 0.0
            downloadProgress = nil
            downloadExpectedBytes = nil
            stageDetail = ""
        }
    }

    private func abbreviatePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
