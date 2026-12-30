import AppKit
import MacmonyVMM
import Metal
import SwiftUI
import UniformTypeIdentifiers

/// 4-step native macOS 27 Setup Wizard guiding new users from host compatibility check and
/// official HarmonyOS PC firmware acquisition (official HOTA download or local `.zip` import)
/// through automated microVM provisioning to first-boot preferences.
struct OnboardingWizardView: View {
    @Bindable var store: MacmonyAppStore
    @Environment(\.openWindow) private var openWindow

    enum Step: Int, CaseIterable, Identifiable {
        case welcome = 0
        case firmware = 1
        case install = 2
        case preferences = 3

        var id: Int { rawValue }

        var title: String {
            switch self {
            case .welcome: return L10n.tr("onboarding.step.welcome")
            case .firmware: return L10n.tr("onboarding.step.firmware")
            case .install: return L10n.tr("onboarding.step.install")
            case .preferences: return L10n.tr("onboarding.step.preferences")
            }
        }
    }

    enum FirmwareSourceMode: String, CaseIterable, Identifiable {
        case downloadOfficial
        case importLocal

        var id: String { rawValue }
    }

    enum InstallChecklistStage: Int, CaseIterable, Identifiable {
        case download = 0
        case formatDisk = 1
        case verifyArchive = 2
        case unpackSystem = 3
        case installDrivers = 4
        case verifyFilesystem = 5

        var id: Int { rawValue }

        var title: String {
            switch self {
            case .download: return L10n.tr("onboarding.install.stage.download")
            case .formatDisk: return L10n.tr("onboarding.install.stage.format")
            case .verifyArchive: return L10n.tr("onboarding.install.stage.verify")
            case .unpackSystem: return L10n.tr("onboarding.install.stage.unpack")
            case .installDrivers: return L10n.tr("onboarding.install.stage.drivers")
            case .verifyFilesystem: return L10n.tr("onboarding.install.stage.fsck")
            }
        }
    }

    @State private var currentStep: Step = .welcome

    // Step 1: Host checks
    @State private var bundledRuntime: OOBEGuestRuntimeBundle? = OOBEBridge.discoverBundledRuntime()
    @State private var targetDataDirectoryPath: String = ""
    @State private var availableDiskBytes: Int64 = 0

    // Step 2: Firmware acquisition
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

    // Step 3: Download & Automated Installation
    @State private var activeStage: InstallChecklistStage = .download
    @State private var completedStages: Set<InstallChecklistStage> = []
    @State private var overallProgress: Double = 0.0
    @State private var downloadProgress: OOBEFirmwareDownloadProgress?
    @State private var downloadExpectedBytes: Int64?
    @State private var isDownloadPaused: Bool = false
    @State private var installStatusText: String = ""
    @State private var installLogLines: [String] = []
    @State private var showInstallLog: Bool = false
    @State private var installError: String?
    @State private var isInstalling: Bool = false
    @State private var activeDownloader: OOBEFirmwareDownloader?
    @State private var activeDownloadPartURL: URL?
    @State private var installTask: Task<Void, Never>?

    private static let peakRequiredBytes: Int64 = 25 * 1024 * 1024 * 1024

    private var isAppleSilicon: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    private var osVersion: OperatingSystemVersion {
        ProcessInfo.processInfo.operatingSystemVersion
    }

    private var isMacOS27OrLater: Bool {
        osVersion.majorVersion >= 27
    }

    private var metalDeviceName: String? {
        MTLCreateSystemDefaultDevice()?.name
    }

    private var effectiveTargetDataDir: URL {
        if !targetDataDirectoryPath.isEmpty {
            return URL(fileURLWithPath: targetDataDirectoryPath)
        }
        if !store.profile.dataDirectoryPath.isEmpty {
            return URL(fileURLWithPath: store.profile.dataDirectoryPath)
        }
        return ContainerProfile.defaultApplicationSupportDataDirectory()
    }

    private var canProceedFromWelcome: Bool {
        isAppleSilicon && metalDeviceName != nil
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

    var body: some View {
        VStack(spacing: 0) {
            stepHeader
                .padding(.horizontal, 28)
                .padding(.top, 22)
                .padding(.bottom, 16)

            Divider()

            ScrollView {
                Group {
                    switch currentStep {
                    case .welcome:
                        welcomeStepView
                    case .firmware:
                        firmwareStepView
                    case .install:
                        installStepView
                    case .preferences:
                        preferencesStepView
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            footerBar
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
        }
        .frame(width: 700, height: 590)
        .navigationTitle(L10n.tr("onboarding.window.title"))
        .onAppear {
            if targetDataDirectoryPath.isEmpty {
                targetDataDirectoryPath = effectiveTargetDataDir.path
            }
            refreshHostEnvironment()
        }
        .onDisappear {
            cancelActiveInstallation(resetUI: false)
        }
    }

    // MARK: - Top 4-Step Indicator

    private var stepHeader: some View {
        HStack(spacing: 0) {
            ForEach(Step.allCases) { step in
                let isCurrent = step == currentStep
                let isDone = step.rawValue < currentStep.rawValue
                HStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill(isDone || isCurrent ? Color.accentColor : Color.secondary.opacity(0.2))
                            .frame(width: 24, height: 24)
                        if isDone {
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                        } else {
                            Text("\(step.rawValue + 1)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isCurrent ? .white : .secondary)
                        }
                    }
                    Text(step.title)
                        .font(.callout.weight(isCurrent ? .semibold : .regular))
                        .foregroundStyle(isCurrent ? .primary : .secondary)
                        .lineLimit(1)
                }
                if step != Step.allCases.last {
                    Rectangle()
                        .fill(isDone ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.2))
                        .frame(height: 1.5)
                        .padding(.horizontal, 10)
                }
            }
        }
    }

    // MARK: - Step 1: Welcome & Host Check

    private var welcomeStepView: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 16) {
                MacmonyAppIconView(size: 76)

                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.tr("onboarding.welcome.title"))
                        .font(.title2.weight(.semibold))
                    Text(L10n.tr("onboarding.welcome.subtitle"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.tr("onboarding.welcome.checksTitle"))
                    .font(.headline)

                VStack(spacing: 0) {
                    hostCheckRow(
                        title: L10n.tr("onboarding.check.architecture"),
                        detail: isAppleSilicon
                            ? L10n.fmt(
                                "onboarding.check.appleSiliconValue",
                                ProcessInfo.processInfo.processorCount,
                                Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024))
                            )
                            : L10n.tr("onboarding.check.unsupportedArch"),
                        status: isAppleSilicon ? .ok : .error
                    )
                    Divider().padding(.leading, 36)

                    hostCheckRow(
                        title: L10n.tr("onboarding.check.macos"),
                        detail: "macOS \(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)",
                        status: isMacOS27OrLater ? .ok : .warning
                    )
                    Divider().padding(.leading, 36)

                    hostCheckRow(
                        title: L10n.tr("onboarding.check.metal"),
                        detail: metalDeviceName ?? L10n.tr("onboarding.check.metalUnavailable"),
                        status: metalDeviceName != nil ? .ok : .error
                    )
                    Divider().padding(.leading, 36)

                    hostCheckRow(
                        title: L10n.tr("onboarding.check.runtime"),
                        detail: runtimeCheckDetail,
                        status: runtimeCheckStatus
                    )
                    Divider().padding(.leading, 36)

                    hostCheckRow(
                        title: L10n.tr("onboarding.check.diskSpace"),
                        detail: L10n.fmt(
                            "onboarding.check.diskSpaceValue",
                            OOBEFormatters.byteCount(availableDiskBytes)
                        ),
                        subtitle: L10n.tr("onboarding.check.diskSpaceNote"),
                        status: availableDiskBytes >= Self.peakRequiredBytes ? .ok : .warning
                    )
                }
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color.accentColor)
                Text(
                    L10n.fmt(
                        "onboarding.welcome.recommendedProfile",
                        store.profile.cpuCount,
                        store.profile.memoryMB / 1024,
                        store.profile.width,
                        store.profile.height,
                        store.profile.refreshHz
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private enum CheckStatus {
        case ok, warning, error
    }

    private var runtimeCheckDetail: String {
        guard let bundle = bundledRuntime else {
            return L10n.tr("onboarding.check.runtimeMissing")
        }
        if bundle.supportsProvisioning {
            if let ver = bundle.manifest?.runtimeVersion, !ver.isEmpty {
                return L10n.fmt("onboarding.check.runtimeReadyVersion", String(ver.prefix(8)))
            }
            return L10n.tr("onboarding.check.runtimeReady")
        }
        return L10n.tr("onboarding.check.runtimeKernelOnly")
    }

    private var runtimeCheckStatus: CheckStatus {
        guard let bundle = bundledRuntime else { return .warning }
        return bundle.supportsProvisioning ? .ok : .warning
    }

    private func hostCheckRow(
        title: String,
        detail: String,
        subtitle: String? = nil,
        status: CheckStatus
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: iconName(for: status))
                .foregroundStyle(color(for: status))
                .frame(width: 18)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(title)
                        .font(.callout.weight(.medium))
                    Spacer()
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func iconName(for status: CheckStatus) -> String {
        switch status {
        case .ok: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private func color(for status: CheckStatus) -> Color {
        switch status {
        case .ok: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }

    // MARK: - Step 2: HarmonyOS PC Firmware

    private var firmwareStepView: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(Color.accentColor)
                    .padding(.top, 1)
                Text(L10n.tr("onboarding.firmware.notice"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            Picker(L10n.tr("onboarding.firmware.modeLabel"), selection: $firmwareMode) {
                Text(L10n.tr("onboarding.firmware.modeDownload")).tag(FirmwareSourceMode.downloadOfficial)
                Text(L10n.tr("onboarding.firmware.modeImport")).tag(FirmwareSourceMode.importLocal)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if firmwareMode == .downloadOfficial {
                officialDownloadCard
            } else {
                localImportCard
            }

            // Storage destination row
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("onboarding.firmware.storageLocation"))
                        .font(.callout.weight(.medium))
                    Text(abbreviatePath(effectiveTargetDataDir.path))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(effectiveTargetDataDir.path)
                }
                Spacer()
                Text(L10n.fmt("onboarding.firmware.freeSpaceBadge", OOBEFormatters.byteCount(availableDiskBytes)))
                    .font(.caption)
                    .foregroundStyle(availableDiskBytes >= Self.peakRequiredBytes ? Color.secondary : Color.orange)
                Button(L10n.tr("onboarding.firmware.changeFolder")) {
                    chooseTargetStorageFolder()
                }
                .controlSize(.small)
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            if bundledRuntime?.supportsProvisioning != true {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(L10n.tr("onboarding.firmware.noMaintRuntimeWarning"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var officialDownloadCard: some View {
        let offer = OOBEFirmwareOffer.matebookProDefault
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("onboarding.firmware.officialTitle"))
                        .font(.headline)
                    Text(
                        L10n.fmt(
                            "onboarding.firmware.officialSubtitle",
                            offer.name,
                            offer.model,
                            offer.version,
                            OOBEFormatters.byteCount(offer.expectedBytes)
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Divider()

            Toggle(L10n.tr("onboarding.firmware.deleteAfterSetup"), isOn: $deleteArchiveAfterSetup)
                .font(.callout)

            DisclosureGroup(L10n.tr("onboarding.firmware.customURL.title"), isExpanded: $showCustomURLDisclosure) {
                VStack(alignment: .leading, spacing: 6) {
                    TextField(
                        L10n.tr("onboarding.firmware.customURL.placeholder"),
                        text: $customURLText,
                        prompt: Text("https://update.dbankcdn.com/…/update_full_base.zip")
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .onChange(of: customURLText) { _, newValue in
                        validateCustomURLInput(newValue)
                    }

                    if let err = customURLError {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if !customURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Label(L10n.tr("onboarding.firmware.customURL.valid"), systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else {
                        Text(L10n.tr("onboarding.firmware.customURL.hint"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 6)
            }
            .font(.callout)
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var localImportCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 10) {
                Image(systemName: inspectedLocalZip != nil ? "doc.zipper" : "tray.and.arrow.down")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(inspectedLocalZip != nil ? .green : Color.accentColor)

                if inspectingLocalZip {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L10n.tr("onboarding.firmware.inspecting"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } else if let zip = inspectedLocalZip {
                    VStack(spacing: 4) {
                        Text(zip.url.lastPathComponent)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(
                            L10n.fmt(
                                "onboarding.firmware.inspectedMeta",
                                zip.model.isEmpty ? "HAD-W24" : zip.model,
                                zip.version.isEmpty ? L10n.tr("onboarding.firmware.unknownVersion") : zip.version,
                                OOBEFormatters.byteCount(zip.fileSizeBytes)
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                } else {
                    Text(L10n.tr("onboarding.firmware.dropHint"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                Button(L10n.tr("onboarding.firmware.chooseArchive")) {
                    chooseLocalFirmwareArchive()
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
            .padding(.horizontal, 16)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.3),
                        style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: [6])
                    )
            )
            .dropDestination(for: URL.self) { urls, _ in
                guard let first = urls.first(where: { $0.pathExtension.lowercased() == "zip" }) else {
                    localZipError = L10n.tr("onboarding.firmware.onlyZipAllowed")
                    return false
                }
                inspectSelectedZip(first)
                return true
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }

            if let err = localZipError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - Step 3: Download & Automated Installation

    private var installStepView: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(installStatusText.isEmpty ? activeStage.title : installStatusText)
                        .font(.headline)
                    Spacer()
                    Text("\(Int((overallProgress * 100).rounded()))%")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                ProgressView(value: overallProgress, total: 1.0)
                    .progressViewStyle(.linear)

                if activeStage == .download, firmwareMode == .downloadOfficial, let dl = downloadProgress {
                    let displayTotal = dl.totalBytes > 0 ? dl.totalBytes : (downloadExpectedBytes ?? 0)
                    HStack(spacing: 12) {
                        Text(
                            displayTotal > 0
                                ? "\(OOBEFormatters.byteCount(dl.bytesDownloaded)) / \(OOBEFormatters.byteCount(displayTotal))"
                                : OOBEFormatters.byteCount(dl.bytesDownloaded)
                        )
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        if isDownloadPaused {
                            Text(L10n.tr("onboarding.install.paused"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.orange)
                        } else {
                            Text("\(OOBEFormatters.speed(dl.bytesPerSecond)) · \(OOBEFormatters.eta(dl.etaSeconds))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Button(isDownloadPaused ? L10n.tr("onboarding.install.resume") : L10n.tr("onboarding.install.pause")) {
                            toggleDownloadPauseResume()
                        }
                        .controlSize(.small)
                    }
                }
            }
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            // 6-stage checklist
            VStack(alignment: .leading, spacing: 8) {
                ForEach(InstallChecklistStage.allCases) { stage in
                    checklistRow(stage)
                }
            }
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            if let err = installError {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.tr("onboarding.install.failedTitle"))
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.red)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            DisclosureGroup(L10n.tr("onboarding.install.logTitle"), isExpanded: $showInstallLog) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(installLogLines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(8)
                }
                .frame(height: 110)
                .background(Color.black.opacity(0.15), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.top, 6)
            }
            .font(.callout)
        }
    }

    private func checklistRow(_ stage: InstallChecklistStage) -> some View {
        let isDone = completedStages.contains(stage)
        let isCurrent = isInstalling && activeStage == stage && !isDone
        let isFailed = installError != nil && activeStage == stage && !isDone
        return HStack(spacing: 10) {
            Group {
                if isDone {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else if isFailed {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.red)
                } else if isCurrent {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "circle")
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: 18, height: 18)

            Text(stage.title)
                .font(.callout.weight(isCurrent ? .semibold : .regular))
                .foregroundStyle(isDone || isCurrent ? .primary : .secondary)

            Spacer()

            if stage == .download && firmwareMode == .importLocal && isDone {
                Text(L10n.tr("onboarding.install.localArchiveBadge"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Step 4: Quick Preferences & Permissions

    private var preferencesStepView: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 38))
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.tr("onboarding.ready.title"))
                        .font(.title2.weight(.semibold))
                    Text(L10n.tr("onboarding.ready.subtitle"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 0) {
                // Shared Folder
                HStack(spacing: 12) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.tr("onboarding.prefs.sharedFolder"))
                            .font(.callout.weight(.medium))
                        Text(store.profile.sharedFolderPath.isEmpty
                             ? L10n.tr("settings.storage.none")
                             : abbreviatePath(store.profile.sharedFolderPath))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button(L10n.tr("onboarding.firmware.changeFolder")) {
                        store.browseDirectory(
                            title: L10n.tr("settings.storage.chooseSharedFolder"),
                            initialPath: store.profile.sharedFolderPath
                        ) { chosen in
                            store.profile.sharedFolderPath = chosen
                        }
                    }
                    .controlSize(.small)
                }
                .padding(14)

                Divider().padding(.leading, 48)

                // Real Wi-Fi Name (Location Permission)
                HStack(spacing: 12) {
                    Image(systemName: "wifi")
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.tr("onboarding.prefs.realWifi"))
                            .font(.callout.weight(.medium))
                        Text(L10n.tr("onboarding.prefs.realWifiNote"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if store.isLocationAuthorized {
                        Label(L10n.tr("settings.devices.permission.authorized"), systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else {
                        Button(L10n.tr("onboarding.prefs.authorize")) {
                            store.requestLocationPermission()
                        }
                        .controlSize(.small)
                    }
                }
                .padding(14)

                Divider().padding(.leading, 48)

                // Camera & Microphone opt-in toggles
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Image(systemName: "video.fill")
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 22)
                        Toggle(L10n.tr("onboarding.prefs.camera"), isOn: $store.profile.enableCamera)
                            .font(.callout.weight(.medium))
                    }
                    HStack(spacing: 12) {
                        Image(systemName: "mic.fill")
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 22)
                        Toggle(L10n.tr("onboarding.prefs.microphone"), isOn: $store.profile.enableMicrophone)
                            .font(.callout.weight(.medium))
                    }
                    Text(L10n.tr("onboarding.prefs.avPrivacyNote"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 34)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
            }
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .onAppear {
            store.refreshSystemPermissions()
            store.profile.ensureDefaultSharedFolderIfNeeded()
        }
    }

    // MARK: - Footer Bar

    private var footerBar: some View {
        HStack {
            switch currentStep {
            case .welcome:
                if store.profile.isReadyToBoot {
                    Button(L10n.tr("common.cancel")) {
                        store.showingOnboardingWizard = false
                    }
                }
                Spacer()
                Button(L10n.tr("onboarding.action.continue")) {
                    currentStep = .firmware
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!canProceedFromWelcome)

            case .firmware:
                Button(L10n.tr("onboarding.action.back")) {
                    currentStep = .welcome
                }
                Button(L10n.tr("onboarding.action.useExistingFolder")) {
                    if store.chooseDataFolder() {
                        store.showingOnboardingWizard = false
                    }
                }
                .buttonStyle(.bordered)
                Spacer()
                Button(
                    firmwareMode == .downloadOfficial
                        ? L10n.tr("onboarding.action.downloadAndInstall")
                        : L10n.tr("onboarding.action.installFirmware")
                ) {
                    beginInstallation()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!canStartInstallation)

            case .install:
                Button(L10n.tr("common.cancel"), role: .destructive) {
                    cancelActiveInstallation(resetUI: true)
                    currentStep = .firmware
                }
                Spacer()
                if installError != nil {
                    Button(L10n.tr("onboarding.action.back")) {
                        cancelActiveInstallation(resetUI: true)
                        currentStep = .firmware
                    }
                    Button(L10n.tr("common.retry")) {
                        beginInstallation()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }

            case .preferences:
                Button(L10n.tr("onboarding.action.finishLater")) {
                    store.showingOnboardingWizard = false
                }
                Spacer()
                Button {
                    store.profile.ensureDefaultSharedFolderIfNeeded()
                    store.showingOnboardingWizard = false
                    store.startVM()
                    if store.runState.isActive || store.isUpgradingRuntime {
                        openWindow(id: "display", value: "primary")
                    }
                } label: {
                    Label(L10n.tr("onboarding.action.startHarmonyOS"), systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!store.profile.isReadyToBoot)
            }
        }
    }

    // MARK: - Actions & Pipeline Orchestration

    private func refreshHostEnvironment() {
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
        panel.title = L10n.tr("onboarding.firmware.chooseStorageTitle")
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

    private func chooseLocalFirmwareArchive() {
        let panel = NSOpenPanel()
        panel.title = L10n.tr("onboarding.firmware.chooseArchiveTitle")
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

    private func beginInstallation() {
        guard let runtime = bundledRuntime, runtime.supportsProvisioning else {
            installError = OOBEBridge.localizedMaintenanceError(MaintenanceError.runtimeMissingProvisioningSupport)
            return
        }

        currentStep = .install
        installError = nil
        completedStages = []
        activeStage = .download
        overallProgress = 0.0
        downloadProgress = nil
        isDownloadPaused = false
        installLogLines = []
        isInstalling = true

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
                    appendLog(L10n.fmt("onboarding.log.startingDownload", remoteURL.host ?? ""))
                    zipURL = try await runResumableDownload(
                        url: remoteURL,
                        expectedBytes: expectedBytes,
                        destinationURL: firmwareDir.appendingPathComponent("update_full_base.zip")
                    )
                    completedStages.insert(.download)
                    overallProgress = 0.45
                } else {
                    guard let local = importedURL else {
                        throw FirmwareError.invalidArchive(L10n.tr("error.firmware.fileNotFound"))
                    }
                    zipURL = local
                    completedStages.insert(.download)
                    overallProgress = 0.10
                    appendLog(L10n.fmt("onboarding.log.usingLocalArchive", local.lastPathComponent))
                }

                activeStage = .formatDisk
                installStatusText = activeStage.title
                appendLog(L10n.tr("onboarding.log.startingMaintenance"))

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
                        detail: result.error.isEmpty ? L10n.tr("onboarding.install.genericError") : result.error
                    )
                }

                if let version = result.runtimeVersion ?? runtime.manifest?.runtimeVersion, !version.isEmpty {
                    try? OOBEBridge.saveInstalledRuntimeVersion(version, for: containerDir)
                }

                for stage in InstallChecklistStage.allCases {
                    completedStages.insert(stage)
                }
                overallProgress = 1.0
                installStatusText = L10n.tr("onboarding.ready.title")
                appendLog(L10n.tr("onboarding.log.completed"))

                var updatedProfile = store.profile
                updatedProfile.name = ContainerProfile.defaultContainerName
                updatedProfile.applyDataDirectory(targetRoot, preferredContainerName: ContainerProfile.defaultContainerName)
                updatedProfile.sharedFolderPath = sharedDir.path
                store.profile = updatedProfile
                store.refreshDiskUsage()

                isInstalling = false
                currentStep = .preferences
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
                let localized = OOBEBridge.localizedFirmwareError(error)
                installError = localized
                appendLog("ERROR: \(localized)")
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
            installStatusText = InstallChecklistStage.download.title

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
                // Stay parked cleanly while paused until user clicks Resume or Cancel.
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
            appendLog(L10n.tr("onboarding.log.downloadResumed"))
        } else {
            isDownloadPaused = true
            activeDownloader?.pause()
            appendLog(L10n.tr("onboarding.log.downloadPaused"))
        }
    }

    private func applyMaintenanceProgress(_ progress: OOBEMaintenanceProgress, hadDownloadStep: Bool) {
        let baseOffset = hadDownloadStep ? 0.45 : 0.10
        let span = 1.0 - baseOffset
        overallProgress = min(0.99, baseOffset + (Double(max(0, min(100, progress.percent))) / 100.0) * span)

        let mappedStage: InstallChecklistStage
        switch progress.phase {
        case "format":
            mappedStage = .formatDisk
        case "inspect":
            mappedStage = .verifyArchive
        case "unpack_system", "unpack_vendor", "unpack_sys_prod", "unpack_chip_prod", "unpack_cust", "unpack_recovery", "identity":
            mappedStage = .unpackSystem
        case "stage_runtime":
            mappedStage = .installDrivers
        case "verify_fsck", "done":
            mappedStage = .verifyFilesystem
        default:
            mappedStage = activeStage
        }

        // Advance stage strictly monotonically so out-of-order status lines never regress the checklist.
        if mappedStage.rawValue > activeStage.rawValue {
            for prior in InstallChecklistStage.allCases where prior.rawValue < mappedStage.rawValue {
                completedStages.insert(prior)
            }
            activeStage = mappedStage
        }
        installStatusText = progress.detail.isEmpty ? activeStage.title : progress.detail
        if !progress.detail.isEmpty {
            appendLog("[\(progress.phase)] \(progress.detail) (\(progress.percent)%)")
        }
    }

    private func cancelActiveInstallation(resetUI: Bool) {
        let partURL = activeDownloadPartURL
        // Cancel downloader FIRST so FirmwareDownloader removes `.part` before Swift Task cancellation triggers pause().
        activeDownloader?.cancel()
        activeDownloader = nil
        installTask?.cancel()
        installTask = nil
        isDownloadPaused = false
        isInstalling = false
        activeDownloadPartURL = nil
        if resetUI {
            if let partURL {
                try? FileManager.default.removeItem(at: partURL)
            }
            installError = nil
            overallProgress = 0.0
            downloadProgress = nil
            downloadExpectedBytes = nil
            completedStages = []
        }
    }

    private func appendLog(_ line: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let stamp = formatter.string(from: Date())
        installLogLines.append("[\(stamp)] \(line)")
        if installLogLines.count > 200 {
            installLogLines.removeFirst(installLogLines.count - 200)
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
