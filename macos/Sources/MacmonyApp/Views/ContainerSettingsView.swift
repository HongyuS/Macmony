import AVFoundation
import CoreLocation
import MacmonyVMM
import SwiftUI
import Virtualization

/// Native macOS 27 sidebar-split Settings scene (`⌘,`) with four airy panes:
/// General, Display, Devices & Sharing, and System & Storage.
struct ContainerSettingsView: View {
    @Bindable var store: MacmonyAppStore
    @State private var selectedPane: SettingsPane? = .general
    @State private var showAdvancedOptions = false
    @State private var showingExpandPopover = false
    @State private var selectedExpandGB: Int = 64
    @State private var showingResetConfirmation = false
    @State private var showingReinstallConfirmation = false
    @State private var pendingOnlineUpgradeEntry: OOBEFirmwareCatalogEntry?

    enum SettingsPane: String, CaseIterable, Identifiable {
        case general
        case display
        case devicesSharing
        case systemStorage

        var id: String { rawValue }

        var title: String {
            switch self {
            case .general: return L10n.tr("settings.tab.general")
            case .display: return L10n.tr("settings.tab.display")
            case .devicesSharing: return L10n.tr("settings.tab.devices")
            case .systemStorage: return L10n.tr("settings.tab.systemStorage")
            }
        }

        var symbolName: String {
            switch self {
            case .general: return "gearshape.fill"
            case .display: return "display"
            case .devicesSharing: return "switch.2"
            case .systemStorage: return "internaldrive.fill"
            }
        }

        var badgeColor: Color {
            switch self {
            case .general: return .gray
            case .display: return .blue
            case .devicesSharing: return .indigo
            case .systemStorage: return .orange
            }
        }
    }

    private var activePane: SettingsPane {
        selectedPane ?? .general
    }

    private var hostCPUCount: Int {
        max(2, ProcessInfo.processInfo.processorCount)
    }

    private var maxConfigurableCPUCount: Int {
        max(2, min(hostCPUCount, VZVirtualMachineConfiguration.maximumAllowedCPUCount))
    }

    private var hostMemoryGiB: Int {
        max(8, Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)))
    }

    private var maxConfigurableMemoryGiB: Int {
        max(4, min(32, max(hostMemoryGiB / 2, 16)))
    }

    private var formattedDiskSummary: String {
        guard let usage = store.diskUsage else {
            return L10n.tr("settings.storage.unavailable")
        }
        return L10n.fmt("settings.storage.diskUsageSummary", usage.formattedAllocated, usage.formattedLogical)
    }

    private var maintenanceDisabled: Bool {
        store.runState.isActive || store.runState == .stopping || store.isUpgradingRuntime || store.isAnyMaintenanceBusy
    }

    private var shouldShowLocationPermissionRow: Bool {
        store.profile.syncLocation || (store.profile.syncNetwork && !store.isLocationAuthorized)
    }

    var body: some View {
        HStack(spacing: 0) {
            List(SettingsPane.allCases, selection: $selectedPane) { pane in
                HStack(spacing: 9) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(pane.badgeColor.gradient)
                            .frame(width: 20, height: 20)
                        Image(systemName: pane.symbolName)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    Text(pane.title)
                        .lineLimit(1)
                }
                .padding(.vertical, 2)
                .tag(pane)
            }
            .listStyle(.sidebar)
            .frame(width: 212)

            Divider()

            VStack(alignment: .leading, spacing: 0) {
                Text(activePane.title)
                    .font(.title2.weight(.semibold))
                    .padding(.horizontal, 22)
                    .padding(.top, 14)
                    .padding(.bottom, 4)

                Group {
                    switch activePane {
                    case .general:
                        generalPane
                    case .display:
                        displayPane
                    case .devicesSharing:
                        devicesSharingPane
                    case .systemStorage:
                        systemStoragePane
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .confirmationDialog(
            L10n.tr("settings.storage.resetDialog.title"),
            isPresented: $showingResetConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.tr("settings.storage.resetDialog.confirm"), role: .destructive) {
                store.resetRootfsToFactoryBase()
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.tr("settings.storage.resetDialog.message"))
        }
        .confirmationDialog(
            L10n.tr("settings.storage.reinstallDialog.title"),
            isPresented: $showingReinstallConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.tr("settings.storage.reinstallDialog.confirm"), role: .destructive) {
                store.eraseAndReinstall()
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.tr("settings.storage.reinstallDialog.message"))
        }
        .confirmationDialog(
            L10n.tr("settings.system.upgradeConfirm.title"),
            isPresented: Binding(
                get: { store.pendingLocalUpgradeCandidate != nil },
                set: { if !$0 { store.pendingLocalUpgradeCandidate = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let candidate = store.pendingLocalUpgradeCandidate {
                Button(L10n.tr("settings.system.upgradeConfirm.action")) {
                    store.startLocalFirmwareUpgrade(candidate)
                }
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {
                store.pendingLocalUpgradeCandidate = nil
            }
        } message: {
            if let candidate = store.pendingLocalUpgradeCandidate {
                Text(localUpgradeConfirmationMessage(for: candidate))
            }
        }
        .confirmationDialog(
            L10n.tr("settings.system.upgradeConfirm.title"),
            isPresented: Binding(
                get: { pendingOnlineUpgradeEntry != nil },
                set: { if !$0 { pendingOnlineUpgradeEntry = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let entry = pendingOnlineUpgradeEntry {
                Button(L10n.tr("settings.system.downloadAndUpdate")) {
                    pendingOnlineUpgradeEntry = nil
                    store.startOnlineFirmwareUpgrade(entry)
                }
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {
                pendingOnlineUpgradeEntry = nil
            }
        } message: {
            if let entry = pendingOnlineUpgradeEntry {
                Text(L10n.fmt("settings.system.upgradeConfirm.onlineMessage", entry.version, entry.model))
            }
        }
    }

    @ViewBuilder
    private var activeVMRestartBanner: some View {
        if store.runState.isActive {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(L10n.tr("settings.banner.restartRequired"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - 1. General Pane

    private var cpuSliderBinding: Binding<Double> {
        Binding(
            get: { Double(min(maxConfigurableCPUCount, max(2, store.profile.cpuCount))) },
            set: { store.profile.cpuCount = Int($0.rounded()) }
        )
    }

    private var memoryGiBSliderBinding: Binding<Double> {
        Binding(
            get: { Double(min(maxConfigurableMemoryGiB, max(2, store.profile.memoryMB / 1024))) },
            set: { store.profile.memoryMB = Int($0.rounded()) * 1024 }
        )
    }

    private var generalPane: some View {
        Form {
            activeVMRestartBanner

            Section(L10n.tr("settings.general.section.startup")) {
                Toggle(L10n.tr("settings.general.autoStart"), isOn: $store.profile.autoStartOnLaunch)
                Toggle(L10n.tr("settings.display.rememberWindowState"), isOn: $store.profile.rememberWindowState)
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L10n.tr("settings.general.cpuLabel"))
                        Spacer()
                        Text(L10n.fmt("settings.general.cpuCeiling", store.profile.cpuCount, hostCPUCount))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: cpuSliderBinding,
                        in: 2...Double(maxConfigurableCPUCount),
                        step: 1
                    )
                    .disabled(store.runState.isActive)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L10n.tr("settings.general.memoryLabel"))
                        Spacer()
                        Text(L10n.fmt("settings.general.memoryCeiling", store.profile.memoryMB / 1024, hostMemoryGiB))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: memoryGiBSliderBinding,
                        in: 2...Double(maxConfigurableMemoryGiB),
                        step: 1
                    )
                    .disabled(store.runState.isActive)
                }
            } header: {
                Text(L10n.tr("settings.general.section.compute"))
            } footer: {
                if store.runState.isActive {
                    Text(L10n.tr("settings.general.computeDisabledFooter"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section(L10n.tr("settings.general.section.network")) {
                Picker(L10n.tr("settings.general.networkMode"), selection: $store.profile.networkMode) {
                    ForEach(NetworkMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
            }

            Section {
                DisclosureGroup(L10n.tr("settings.general.advanced.title"), isExpanded: $showAdvancedOptions) {
                    Toggle(L10n.tr("settings.general.advanced.virtioGPU"), isOn: $store.profile.enableHardwareGPU)
                        .disabled(store.runState.isActive)

                    Picker(L10n.tr("settings.general.advanced.vulkanBackend"), selection: $store.profile.vulkanBackend) {
                        ForEach(VulkanBackendChoice.allCases) { choice in
                            Text(choice.shortLabel).tag(choice)
                        }
                    }
                    .disabled(store.runState.isActive || !store.profile.enableHardwareGPU)

                    Picker(L10n.tr("settings.general.advanced.gpuShm"), selection: $store.profile.gpuSharedMemoryMB) {
                        Text(L10n.tr("settings.general.advanced.gpuShm.512m")).tag(512)
                        Text(L10n.tr("settings.general.advanced.gpuShm.1g")).tag(1024)
                        Text(L10n.tr("settings.general.advanced.gpuShm.2g")).tag(2048)
                        Text(L10n.tr("settings.general.advanced.gpuShm.4g")).tag(4096)
                    }
                    .disabled(store.runState.isActive || !store.profile.enableHardwareGPU)

                    Toggle(L10n.tr("settings.general.advanced.videoToolbox"), isOn: $store.profile.enableVideoToolbox)
                        .disabled(store.runState.isActive)

                    Toggle(L10n.tr("settings.general.advanced.vkValidation"), isOn: $store.profile.enableVulkanValidation)
                        .disabled(store.runState.isActive || !store.profile.enableHardwareGPU)

                    LabeledContent(L10n.tr("settings.general.advanced.macAddress")) {
                        HStack(spacing: 8) {
                            TextField(
                                L10n.tr("settings.general.advanced.macAddress"),
                                text: $store.profile.macAddress,
                                prompt: Text("52:54:00:4d:43:01")
                            )
                            .labelsHidden()
                            .font(.system(.body, design: .monospaced))
                            .frame(width: 155)
                            .disabled(store.runState.isActive || store.profile.networkMode == .disabled)

                            Button(L10n.tr("settings.general.advanced.randomize")) {
                                store.randomizeMACAddress()
                            }
                            .disabled(store.runState.isActive || store.profile.networkMode == .disabled)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 2. Display Pane

    private var displayPane: some View {
        Form {
            activeVMRestartBanner

            Section {
                Picker(L10n.tr("settings.display.resolution"), selection: $store.profile.resolutionPresetID) {
                    ForEach(DisplayResolutionPreset.allPresets) { preset in
                        Text(preset.label).tag(preset.id)
                    }
                }
                .disabled(store.runState.isActive)

                Toggle(L10n.tr("settings.display.retinaHiDPI"), isOn: $store.profile.enableRetinaHiDPI)
                    .disabled(store.runState.isActive)

                Picker(L10n.tr("settings.display.dpiScaling"), selection: $store.profile.dpiScaleMode) {
                    ForEach(DPIScaleMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .disabled(store.runState.isActive)
            } header: {
                Text(L10n.tr("settings.display.section.resolution"))
            } footer: {
                Text(L10n.tr("settings.display.autoAdaptFooter"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(L10n.tr("settings.display.section.refresh")) {
                Picker(L10n.tr("settings.display.refreshRate"), selection: $store.profile.refreshHz) {
                    Text(L10n.tr("settings.display.refreshRate.60")).tag(60)
                    Text(L10n.tr("settings.display.refreshRate.120")).tag(120)
                }
                .disabled(store.runState.isActive)

                Toggle(L10n.tr("settings.display.edr"), isOn: $store.profile.enableEDR)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 3. Devices & Sharing Pane

    private var devicesSharingPane: some View {
        Form {
            activeVMRestartBanner

            // Shared Folder
            Section(L10n.tr("settings.storage.section.sharedFolder")) {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent(L10n.tr("settings.storage.sharedFolder")) {
                        Text(store.profile.sharedFolderPath.isEmpty
                             ? L10n.tr("settings.storage.none")
                             : abbreviatePath(store.profile.sharedFolderPath))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(store.profile.sharedFolderPath)
                    }

                    HStack(spacing: 8) {
                        Button(L10n.tr("settings.storage.openInFinder")) {
                            store.openSharedFolderInFinder()
                        }
                        .disabled(store.profile.sharedFolderPath.isEmpty)

                        Button(L10n.tr("settings.storage.changeEllipsis")) {
                            store.browseDirectory(
                                title: L10n.tr("settings.storage.chooseSharedFolder"),
                                initialPath: store.profile.sharedFolderPath
                            ) { chosen in
                                store.profile.sharedFolderPath = chosen
                            }
                        }
                        .disabled(store.runState.isActive)

                        if !store.profile.sharedFolderPath.isEmpty {
                            Button(L10n.tr("settings.storage.clear")) {
                                store.profile.sharedFolderPath = ""
                            }
                            .disabled(store.runState.isActive)
                        }

                        Spacer()
                    }
                    .controlSize(.small)
                }

                Toggle(L10n.tr("settings.storage.mountReadOnly"), isOn: $store.profile.sharedFolderReadOnly)
                    .disabled(store.runState.isActive || store.profile.sharedFolderPath.isEmpty)
            }

            // Peripherals & Integration (concise labels + inline 1-line captions)
            Section(L10n.tr("settings.devices.section.peripherals")) {
                toggleRow(
                    title: L10n.tr("settings.devices.clipboard"),
                    subtitle: L10n.tr("settings.devices.clipboard.caption"),
                    isOn: $store.profile.enableClipboard
                )
                .disabled(store.runState.isActive)

                toggleRow(
                    title: L10n.tr("settings.devices.audio"),
                    subtitle: L10n.tr("settings.devices.audio.caption"),
                    isOn: $store.profile.enableAudio
                )
                .disabled(store.runState.isActive)

                toggleRow(
                    title: L10n.tr("settings.devices.microphone"),
                    subtitle: L10n.tr("settings.devices.microphone.caption"),
                    isOn: $store.profile.enableMicrophone
                )
                .disabled(store.runState.isActive)
                if store.profile.enableMicrophone {
                    LabeledContent(L10n.tr("settings.devices.microphonePermission")) {
                        avPermissionControl(
                            status: store.microphoneAuthStatus,
                            onRequest: { store.requestMicrophonePermission() },
                            onOpenSettings: { store.openMicrophonePrivacySettings() }
                        )
                    }
                }

                toggleRow(
                    title: L10n.tr("settings.devices.camera"),
                    subtitle: L10n.tr("settings.devices.camera.caption"),
                    isOn: $store.profile.enableCamera
                )
                if store.profile.enableCamera {
                    LabeledContent(L10n.tr("settings.devices.cameraPermission")) {
                        avPermissionControl(
                            status: store.cameraAuthStatus,
                            onRequest: { store.requestCameraPermission() },
                            onOpenSettings: { store.openCameraPrivacySettings() }
                        )
                    }
                }

                toggleRow(
                    title: L10n.tr("settings.devices.sideload"),
                    subtitle: L10n.tr("settings.devices.sideload.caption"),
                    isOn: $store.profile.enableSideload
                )
                .disabled(store.runState.isActive)
            }

            // System Sync
            Section(L10n.tr("settings.devices.section.systemSync")) {
                toggleRow(
                    title: L10n.tr("settings.devices.syncBattery"),
                    subtitle: L10n.tr("settings.devices.syncBattery.caption"),
                    isOn: $store.profile.syncBattery
                )

                toggleRow(
                    title: L10n.tr("settings.devices.syncNetwork"),
                    subtitle: L10n.tr("settings.devices.syncNetwork.caption"),
                    isOn: $store.profile.syncNetwork
                )
                if store.profile.syncNetwork {
                    LabeledContent(L10n.tr("settings.devices.detectedNetwork")) {
                        Text(store.networkStatusSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.trailing)
                    }
                }

                toggleRow(
                    title: L10n.tr("settings.devices.syncTimezoneAppearance"),
                    subtitle: L10n.tr("settings.devices.syncTimezoneAppearance.caption"),
                    isOn: $store.profile.syncTimezoneAndAppearance
                )

                toggleRow(
                    title: L10n.tr("settings.devices.syncLocation"),
                    subtitle: L10n.tr("settings.devices.syncLocation.caption"),
                    isOn: $store.profile.syncLocation
                )

                if shouldShowLocationPermissionRow {
                    LabeledContent(L10n.tr("settings.devices.locationPermission")) {
                        locationPermissionControl
                    }
                }
            }

            // USB Accessories
            Section {
                if store.usbPassthroughEntitled {
                    Toggle(L10n.tr("settings.devices.usb.autoAttach"), isOn: $store.profile.autoAttachUSB)

                    if store.usbAccessories.isEmpty {
                        Text(L10n.tr("settings.devices.usb.noDevices"))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.usbAccessories) { item in
                            LabeledContent {
                                HStack(spacing: 8) {
                                    if item.isAttached {
                                        Label(L10n.tr("settings.devices.usb.connectedBadge"), systemImage: "checkmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.green)
                                    }
                                    Button(
                                        item.isAttached
                                            ? L10n.tr("settings.devices.usb.detach")
                                            : L10n.tr("settings.devices.usb.attach")
                                    ) {
                                        store.toggleUSBAccessoryAttachment(item)
                                    }
                                    .disabled(store.runState != .running || store.usbBusyAccessoryIDs.contains(item.id))
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.displayTitle)
                                    Text(item.vendorName.isEmpty ? item.formattedID : "\(item.vendorName) · \(item.formattedID)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if let usbErr = store.usbPassthroughError {
                        Label(usbErr, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } else {
                    LabeledContent(L10n.tr("settings.devices.usb.status")) {
                        Text(L10n.tr("settings.devices.usb.notAvailable"))
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text(L10n.tr("settings.devices.section.usb"))
            } footer: {
                Text(
                    store.usbPassthroughEntitled
                        ? L10n.tr("settings.devices.usb.readyFooter")
                        : L10n.tr("settings.devices.usb.unavailableFooter")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            store.refreshSystemPermissions()
        }
    }

    private func toggleRow(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 4. System & Storage Pane

    private var systemStoragePane: some View {
        Form {
            activeVMRestartBanner

            // Section 1: System Update
            Section(L10n.tr("settings.system.section.update")) {
                LabeledContent(L10n.tr("settings.system.currentVersion")) {
                    Text(store.installedFirmwareDetailLabel)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    Button {
                        store.checkForFirmwareUpdates()
                    } label: {
                        if store.isCheckingFirmwareUpdates {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text(L10n.tr("settings.system.checkingUpdates"))
                            }
                        } else {
                            Text(L10n.tr("settings.system.checkUpdates"))
                        }
                    }
                    .disabled(store.isCheckingFirmwareUpdates || store.isUpgradingFirmware || !store.profile.rootfsExists)

                    Button(L10n.tr("settings.system.updateFromLocal")) {
                        store.chooseLocalFirmwareForUpgrade()
                    }
                    .disabled(maintenanceDisabled || !store.profile.rootfsExists)

                    Spacer()
                }

                if store.isUpgradingFirmware {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(store.firmwareUpgradeStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Button(L10n.tr("common.cancel")) {
                                store.cancelFirmwareUpgrade()
                            }
                            .controlSize(.small)
                        }
                        ProgressView(value: store.firmwareUpgradeProgress, total: 1.0)
                            .progressViewStyle(.linear)
                    }
                } else if case .updateAvailable(_, let entry) = store.firmwareUpdateCheckResult {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.fmt("settings.system.updateAvailable.title", entry.version))
                                    .font(.callout.weight(.semibold))
                                Text(
                                    L10n.fmt(
                                        "settings.system.updateAvailable.meta",
                                        entry.model,
                                        OOBEFormatters.byteCount(entry.expectedBytes)
                                    )
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(L10n.tr("settings.system.downloadAndUpdate")) {
                                pendingOnlineUpgradeEntry = entry
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(maintenanceDisabled)
                        }
                        if let notes = entry.releaseNotes, !notes.isEmpty {
                            Text(notes)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(10)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else if let okMsg = store.firmwareUpgradeSuccessMessage {
                    Label(okMsg, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else if case .upToDate = store.firmwareUpdateCheckResult {
                    Label(L10n.tr("settings.system.upToDate"), systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }

                if let fwErr = store.firmwareUpdateError {
                    Label(fwErr, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Section 2: Storage & Data (Opaque — zero button soup, zero internal file pickers)
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent(L10n.tr("settings.storage.dataLocation")) {
                        Text(abbreviatePath(store.profile.resolvedDataDirectoryURL.path))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(store.profile.resolvedDataDirectoryURL.path)
                    }

                    HStack(spacing: 8) {
                        Button(L10n.tr("settings.storage.showInFinder")) {
                            store.revealDataDirectoryInFinder()
                        }

                        Menu(L10n.tr("settings.storage.locationMenu")) {
                            Button(L10n.tr("settings.storage.moveLocation")) {
                                store.chooseDestinationAndMigrateDataDirectory()
                            }
                            Button(L10n.tr("settings.storage.switchExisting")) {
                                _ = store.chooseExistingDataDirectory()
                            }
                        }
                        .fixedSize()
                        .disabled(maintenanceDisabled)

                        Spacer()
                    }
                    .controlSize(.small)

                    if store.isMigratingData, let prog = store.dataMigrationProgress {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(OOBEBridge.localizedMigrationPhase(prog.phase))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if prog.totalBytes > 0 {
                                    Text("\(OOBEFormatters.byteCount(prog.bytesCopied)) / \(OOBEFormatters.byteCount(prog.totalBytes))")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Button(L10n.tr("common.cancel")) {
                                    store.cancelDataMigration()
                                }
                                .controlSize(.mini)
                            }
                            ProgressView(value: prog.fractionCompleted, total: 1.0)
                                .progressViewStyle(.linear)
                        }
                    } else if let ok = store.dataDirectoryStatusMessage {
                        Label(ok, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else if let err = store.dataDirectoryError {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent(L10n.tr("settings.storage.systemDisk")) {
                        Text(formattedDiskSummary)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 8) {
                        Button(L10n.tr("settings.storage.reclaimSpace")) {
                            store.reclaimUnusedDiskSpace()
                        }
                        .disabled(maintenanceDisabled || !store.profile.rootfsExists)

                        Button(L10n.tr("settings.storage.expandEllipsis")) {
                            let curBytes = store.diskUsage?.logicalBytes ?? 0
                            let available = [32, 64, 128, 256, 512].filter {
                                DiskImageManager.alignedDecimalBytes(forGB: $0) > curBytes
                            }
                            selectedExpandGB = available.first ?? 512
                            showingExpandPopover = true
                        }
                        .disabled(
                            maintenanceDisabled
                                || !store.profile.rootfsExists
                                || (store.diskUsage?.logicalBytes ?? 0) >= DiskImageManager.alignedDecimalBytes(forGB: 512)
                        )
                        .popover(isPresented: $showingExpandPopover, arrowEdge: .bottom) {
                            expandDiskPopover
                        }

                        Spacer()
                    }
                    .controlSize(.small)

                    if store.diskOperationInProgress {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(store.diskOperationStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if let ok = store.diskSuccessMessage {
                        Label(ok, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else if let err = store.diskOperationError {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: {
                Text(L10n.tr("settings.storage.section.dataAndDisk"))
            } footer: {
                if store.runState.isActive {
                    Text(L10n.tr("settings.storage.disabledWhileRunningFooter"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            // Section 3: Reset & Recovery (isolated so destructive actions are never misclicked)
            if store.profile.rootfsExists {
                Section(L10n.tr("settings.storage.section.recovery")) {
                    LabeledContent {
                        Button(L10n.tr("settings.storage.repairDisk")) {
                            store.repairRootfsDisk()
                        }
                        .controlSize(.small)
                        .disabled(maintenanceDisabled)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("settings.storage.repairRow.title"))
                            Text(L10n.tr("settings.storage.repairRow.caption"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if store.hasFactoryBaseImage {
                        LabeledContent {
                            Button(L10n.tr("settings.storage.resetEllipsis"), role: .destructive) {
                                showingResetConfirmation = true
                            }
                            .controlSize(.small)
                            .disabled(maintenanceDisabled)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("settings.storage.resetRow.title"))
                                Text(L10n.tr("settings.storage.resetRow.caption"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    LabeledContent {
                        Button(L10n.tr("settings.storage.eraseAndReinstall"), role: .destructive) {
                            showingReinstallConfirmation = true
                        }
                        .controlSize(.small)
                        .disabled(maintenanceDisabled)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("settings.storage.reinstallRow.title"))
                            Text(L10n.tr("settings.storage.reinstallRow.caption"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            store.refreshDiskUsage()
            store.refreshInstalledFirmware()
        }
    }

    private func localUpgradeConfirmationMessage(for candidate: OOBEFirmwareUpgradeCandidate) -> String {
        let model = candidate.inspected.model.isEmpty ? "HAD-W24" : candidate.inspected.model
        let ver = candidate.inspected.version.isEmpty ? candidate.inspected.url.lastPathComponent : candidate.inspected.version
        if candidate.isDowngrade {
            return L10n.fmt("settings.system.upgradeConfirm.downgradeMessage", ver, model)
        }
        if candidate.isSameVersion {
            return L10n.fmt("settings.system.upgradeConfirm.sameVersionMessage", ver, model)
        }
        return L10n.fmt("settings.system.upgradeConfirm.localMessage", ver, model)
    }

    // MARK: - Shared Controls & Popovers

    @ViewBuilder
    private var locationPermissionControl: some View {
        if store.isLocationAuthorized {
            Label(L10n.tr("settings.devices.permission.authorized"), systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        } else if store.locationAuthStatus == .notDetermined {
            HStack(spacing: 8) {
                Label(L10n.tr("settings.devices.permission.needed"), systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Button(L10n.tr("settings.devices.permission.authorizeWiFi")) {
                    store.requestLocationPermission()
                }
                Button(L10n.tr("settings.devices.permission.openSettings")) {
                    store.openLocationPrivacySettings()
                }
            }
        } else {
            HStack(spacing: 8) {
                Label(L10n.tr("settings.devices.permission.denied"), systemImage: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                Button(L10n.tr("settings.devices.permission.openSettings")) {
                    store.openLocationPrivacySettings()
                }
            }
        }
    }

    @ViewBuilder
    private func avPermissionControl(
        status: AVAuthorizationStatus,
        onRequest: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void
    ) -> some View {
        switch status {
        case .authorized:
            Label(L10n.tr("settings.devices.permission.authorized"), systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .notDetermined:
            HStack(spacing: 8) {
                Label(L10n.tr("settings.devices.permission.needed"), systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Button(L10n.tr("settings.devices.permission.request")) {
                    onRequest()
                }
            }
        default:
            HStack(spacing: 8) {
                Label(L10n.tr("settings.devices.permission.denied"), systemImage: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                Button(L10n.tr("settings.devices.permission.openSettings")) {
                    onOpenSettings()
                }
            }
        }
    }

    private var expandDiskPopover: some View {
        let currentBytes = store.diskUsage?.logicalBytes ?? 0
        let currentGB = store.diskUsage?.logicalGB ?? 20
        let choices = [32, 64, 128, 256, 512].filter {
            DiskImageManager.alignedDecimalBytes(forGB: $0) > currentBytes
        }
        let currentCapText = store.diskUsage?.formattedLogical ?? L10n.fmt("settings.storage.expandPopover.gb", currentGB)
        return VStack(alignment: .leading, spacing: 12) {
            Text(L10n.tr("settings.storage.expandPopover.title"))
                .font(.headline)
            Text(L10n.fmt("settings.storage.expandPopover.detail", currentCapText))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Picker(L10n.tr("settings.storage.expandPopover.newSize"), selection: $selectedExpandGB) {
                ForEach(choices, id: \.self) { gb in
                    Text(L10n.fmt("settings.storage.expandPopover.gb", gb)).tag(gb)
                }
            }
            HStack {
                Spacer()
                Button(L10n.tr("common.cancel")) {
                    showingExpandPopover = false
                }
                Button(L10n.tr("settings.storage.expandPopover.confirm")) {
                    showingExpandPopover = false
                    store.expandRootfsDisk(toGB: selectedExpandGB)
                }
                .buttonStyle(.borderedProminent)
                .disabled(choices.isEmpty || DiskImageManager.alignedDecimalBytes(forGB: selectedExpandGB) <= currentBytes)
            }
        }
        .padding(14)
        .frame(width: 290)
    }

    private func abbreviatePath(_ path: String) -> String {
        guard !path.isEmpty else { return L10n.tr("settings.storage.none") }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
