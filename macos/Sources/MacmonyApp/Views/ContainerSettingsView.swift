import AVFoundation
import CoreLocation
import MacmonyVMM
import SwiftUI
import Virtualization

/// Native macOS 27 Settings scene (`⌘,`) organizing every real VM capability into four crisp,
/// non-overlapping tabs: Display, Hardware, Devices, and Storage.
struct ContainerSettingsView: View {
    @Bindable var store: MacmonyAppStore
    @State private var selectedTab: SettingsTab = .display
    @State private var showingExpandPopover = false
    @State private var selectedExpandGB: Int = 64
    @State private var showingResetConfirmation = false

    enum SettingsTab: String, CaseIterable, Identifiable {
        case display
        case hardware
        case devices
        case storage

        var id: String { rawValue }
    }

    private var maxConfigurableMemoryMB: Int {
        let halfHostMB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024)) / 2
        let roundedGiB = max(16, min(32, (halfHostMB / 1024))) * 1024
        return max(16384, roundedGiB)
    }

    private var formattedDiskCapacity: String {
        if store.diskOperationInProgress {
            return store.diskOperationStatus
        }
        guard let usage = store.diskUsage else {
            return L10n.tr("settings.storage.unavailable")
        }
        return L10n.fmt("settings.storage.diskCapacity.summary", usage.formattedLogical, usage.formattedAllocated)
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            displayTab
                .tabItem {
                    Label(L10n.tr("settings.tab.display"), systemImage: "display")
                }
                .tag(SettingsTab.display)

            hardwareTab
                .tabItem {
                    Label(L10n.tr("settings.tab.hardware"), systemImage: "cpu")
                }
                .tag(SettingsTab.hardware)

            devicesTab
                .tabItem {
                    Label(L10n.tr("settings.tab.devices"), systemImage: "network")
                }
                .tag(SettingsTab.devices)

            storageTab
                .tabItem {
                    Label(L10n.tr("settings.tab.storage"), systemImage: "externaldrive")
                }
                .tag(SettingsTab.storage)
        }
        .padding(.top, 4)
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

    // MARK: - 1. Display Tab

    private var displayTab: some View {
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

                LabeledContent(L10n.tr("settings.display.effectiveBoot")) {
                    Text(
                        L10n.fmt(
                            "settings.display.effectiveBoot.value",
                            store.profile.effectiveBootWidth,
                            store.profile.effectiveBootHeight,
                            store.profile.effectiveDPI,
                            store.profile.width,
                            store.profile.height
                        )
                    )
                    .foregroundStyle(.secondary)
                }
            } header: {
                Text(L10n.tr("settings.display.section.resolution"))
            } footer: {
                Text(L10n.tr("settings.display.autoAdaptFooter"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle(L10n.tr("settings.display.rememberWindowState"), isOn: $store.profile.rememberWindowState)
            } header: {
                Text(L10n.tr("settings.display.section.window"))
            } footer: {
                Text(L10n.tr("settings.display.rememberWindowState.footer"))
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

    // MARK: - 2. Hardware Tab

    private var hardwareTab: some View {
        Form {
            activeVMRestartBanner

            Section(L10n.tr("settings.hardware.section.compute")) {
                Stepper(
                    L10n.fmt("settings.hardware.vcpus", store.profile.cpuCount),
                    value: $store.profile.cpuCount,
                    in: 2...max(2, VZVirtualMachineConfiguration.maximumAllowedCPUCount)
                )
                .disabled(store.runState.isActive)

                Stepper(
                    L10n.fmt("settings.hardware.memory", store.profile.memoryMB / 1024),
                    value: $store.profile.memoryMB,
                    in: 2048...maxConfigurableMemoryMB,
                    step: 1024
                )
                .disabled(store.runState.isActive)
            }

            Section(L10n.tr("settings.hardware.section.graphics")) {
                Toggle(L10n.tr("settings.hardware.virtioGPU"), isOn: $store.profile.enableHardwareGPU)
                    .disabled(store.runState.isActive)

                Picker(L10n.tr("settings.hardware.vulkanBackend"), selection: $store.profile.vulkanBackend) {
                    ForEach(VulkanBackendChoice.allCases) { choice in
                        Text(choice.shortLabel).tag(choice)
                    }
                }
                .disabled(store.runState.isActive || !store.profile.enableHardwareGPU)

                Picker(L10n.tr("settings.hardware.gpuShm"), selection: $store.profile.gpuSharedMemoryMB) {
                    Text(L10n.tr("settings.hardware.gpuShm.512m")).tag(512)
                    Text(L10n.tr("settings.hardware.gpuShm.1g")).tag(1024)
                    Text(L10n.tr("settings.hardware.gpuShm.2g")).tag(2048)
                    Text(L10n.tr("settings.hardware.gpuShm.4g")).tag(4096)
                }
                .disabled(store.runState.isActive || !store.profile.enableHardwareGPU)

                Toggle(L10n.tr("settings.hardware.videoToolbox"), isOn: $store.profile.enableVideoToolbox)
                    .disabled(store.runState.isActive)

                Toggle(L10n.tr("settings.hardware.vkValidation"), isOn: $store.profile.enableVulkanValidation)
                    .disabled(store.runState.isActive || !store.profile.enableHardwareGPU)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 3. Devices Tab

    private var devicesTab: some View {
        Form {
            Section(L10n.tr("settings.devices.section.network")) {
                Picker(L10n.tr("settings.devices.networkMode"), selection: $store.profile.networkMode) {
                    ForEach(NetworkMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                LabeledContent(L10n.tr("settings.devices.macAddress")) {
                    HStack(spacing: 8) {
                        TextField(
                            L10n.tr("settings.devices.macAddress"),
                            text: $store.profile.macAddress,
                            prompt: Text("52:54:00:4d:43:01")
                        )
                        .labelsHidden()
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 165)
                        .disabled(store.runState.isActive || store.profile.networkMode == .disabled)

                        Button(L10n.tr("settings.devices.randomize")) {
                            store.randomizeMACAddress()
                        }
                        .disabled(store.runState.isActive || store.profile.networkMode == .disabled)
                    }
                }
            }

            Section {
                Toggle(L10n.tr("settings.devices.syncBattery"), isOn: $store.profile.syncBattery)
                Toggle(L10n.tr("settings.devices.syncNetwork"), isOn: $store.profile.syncNetwork)
                if store.profile.syncNetwork {
                    LabeledContent(L10n.tr("settings.devices.detectedNetwork")) {
                        Text(store.networkStatusSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.trailing)
                    }
                }
                Toggle(L10n.tr("settings.devices.syncTimezoneAppearance"), isOn: $store.profile.syncTimezoneAndAppearance)
                Toggle(L10n.tr("settings.devices.syncLocation"), isOn: $store.profile.syncLocation)
                LabeledContent(L10n.tr("settings.devices.locationPermission")) {
                    locationPermissionControl
                }
            } header: {
                Text(L10n.tr("settings.devices.section.systemSync"))
            } footer: {
                Text(L10n.tr("settings.devices.systemSync.footer"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(L10n.tr("settings.devices.section.peripherals")) {
                Toggle(L10n.tr("settings.devices.audio"), isOn: $store.profile.enableAudio)
                    .disabled(store.runState.isActive)

                Toggle(L10n.tr("settings.devices.microphone"), isOn: $store.profile.enableMicrophone)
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

                Toggle(L10n.tr("settings.devices.camera"), isOn: $store.profile.enableCamera)
                if store.profile.enableCamera {
                    LabeledContent(L10n.tr("settings.devices.cameraPermission")) {
                        avPermissionControl(
                            status: store.cameraAuthStatus,
                            onRequest: { store.requestCameraPermission() },
                            onOpenSettings: { store.openCameraPrivacySettings() }
                        )
                    }
                }

                Toggle(L10n.tr("settings.devices.clipboard"), isOn: $store.profile.enableClipboard)
                    .disabled(store.runState.isActive)

                Toggle(L10n.tr("settings.devices.sideload"), isOn: $store.profile.enableSideload)
                    .disabled(store.runState.isActive)
            }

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

    // MARK: - 4. Storage Tab

    private var storageTab: some View {
        Form {
            activeVMRestartBanner

            Section(L10n.tr("settings.storage.section.dataFolder")) {
                LabeledContent(L10n.tr("settings.storage.location")) {
                    Text(store.profile.dataDirectoryPath.isEmpty
                         ? L10n.tr("settings.storage.notSelected")
                         : abbreviatePath(store.profile.dataDirectoryPath))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(store.profile.dataDirectoryPath)
                }

                LabeledContent(L10n.tr("settings.storage.quickSetup")) {
                    HStack(spacing: 8) {
                        Button(L10n.tr("settings.storage.autoDetect")) {
                            store.autoDetectDataDirectory()
                        }
                        .disabled(store.runState.isActive)

                        Button(L10n.tr("settings.storage.chooseDataFolder")) {
                            store.chooseDataFolder()
                        }
                        .disabled(store.runState.isActive)
                    }
                }
            }

            Section(L10n.tr("settings.storage.section.systemFiles")) {
                pathRow(
                    title: L10n.tr("settings.storage.kernelImage"),
                    path: $store.profile.kernelPath,
                    exists: store.profile.kernelExists,
                    usingBundled: store.profile.usingBundledKernel,
                    isDirectory: false
                )
                pathRow(
                    title: L10n.tr("settings.storage.initramfs"),
                    path: $store.profile.initrdPath,
                    exists: store.profile.initrdExists,
                    usingBundled: store.profile.usingBundledInitrd,
                    isDirectory: false
                )
                pathRow(
                    title: L10n.tr("settings.storage.rootfsDisk"),
                    path: $store.profile.rootfsDiskPath,
                    exists: store.profile.rootfsExists,
                    usingBundled: false,
                    isDirectory: false
                )

                LabeledContent(L10n.tr("settings.storage.diskCapacity")) {
                    HStack(spacing: 8) {
                        Text(formattedDiskCapacity)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Button(L10n.tr("settings.storage.expandEllipsis")) {
                            let curBytes = store.diskUsage?.logicalBytes ?? 0
                            let available = [32, 64, 128, 256, 512].filter {
                                DiskImageManager.alignedDecimalBytes(forGB: $0) > curBytes
                            }
                            selectedExpandGB = available.first ?? 512
                            showingExpandPopover = true
                        }
                        .disabled(
                            store.runState.isActive
                                || store.diskOperationInProgress
                                || !store.profile.rootfsExists
                                || (store.diskUsage?.logicalBytes ?? 0) >= DiskImageManager.alignedDecimalBytes(forGB: 512)
                        )
                        .popover(isPresented: $showingExpandPopover, arrowEdge: .bottom) {
                            expandDiskPopover
                        }

                        Button(L10n.tr("settings.storage.repairDisk")) {
                            store.repairRootfsDisk()
                        }
                        .disabled(
                            store.runState.isActive
                                || store.diskOperationInProgress
                                || !store.profile.rootfsExists
                        )

                        if store.hasFactoryBaseImage {
                            Button(L10n.tr("settings.storage.resetEllipsis"), role: .destructive) {
                                showingResetConfirmation = true
                            }
                            .disabled(store.runState.isActive || store.diskOperationInProgress)
                        }
                    }
                }

                if let err = store.diskOperationError {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section(L10n.tr("settings.storage.section.sharedDirs")) {
                pathRow(
                    title: L10n.tr("settings.storage.sideloadFolder"),
                    path: $store.profile.sideloadDirPath,
                    exists: !store.profile.sideloadDirPath.isEmpty,
                    usingBundled: false,
                    isDirectory: true
                )

                LabeledContent(L10n.tr("settings.storage.sharedFolder")) {
                    HStack(spacing: 8) {
                        Text(store.profile.sharedFolderPath.isEmpty
                             ? L10n.tr("settings.storage.none")
                             : abbreviatePath(store.profile.sharedFolderPath))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 230, alignment: .trailing)
                            .help(store.profile.sharedFolderPath)
                        if !store.profile.sharedFolderPath.isEmpty {
                            Button(L10n.tr("settings.storage.clear")) {
                                store.profile.sharedFolderPath = ""
                            }
                            .disabled(store.runState.isActive)
                        }
                        Button(L10n.tr("settings.storage.browseEllipsis")) {
                            store.browseDirectory(
                                title: L10n.tr("settings.storage.chooseSharedFolder"),
                                initialPath: store.profile.sharedFolderPath
                            ) { chosen in
                                store.profile.sharedFolderPath = chosen
                            }
                        }
                        .disabled(store.runState.isActive)
                    }
                }

                Toggle(L10n.tr("settings.storage.mountReadOnly"), isOn: $store.profile.sharedFolderReadOnly)
                    .disabled(store.runState.isActive || store.profile.sharedFolderPath.isEmpty)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            store.refreshDiskUsage()
        }
        .confirmationDialog(
            L10n.tr("settings.storage.resetDialog.title"),
            isPresented: $showingResetConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.tr("settings.storage.resetDialog.confirm"), role: .destructive) {
                store.resetRootfsToFactoryBase()
            }
            Button(L10n.tr("settings.storage.resetDialog.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.tr("settings.storage.resetDialog.message"))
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
                Button(L10n.tr("settings.storage.expandPopover.cancel")) {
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
        guard !path.isEmpty else { return L10n.tr("settings.storage.notSet") }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func pathRow(
        title: String,
        path: Binding<String>,
        exists: Bool,
        usingBundled: Bool,
        isDirectory: Bool
    ) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Image(systemName: exists ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(exists ? .green : .orange)
                Text(usingBundled ? L10n.tr("settings.storage.bundledRuntime") : abbreviatePath(path.wrappedValue))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 260, alignment: .trailing)
                    .help(usingBundled ? L10n.tr("settings.storage.bundledRuntime.help") : path.wrappedValue)
                Button(L10n.tr("settings.storage.browseEllipsis")) {
                    let chooseTitle = L10n.fmt("settings.storage.chooseItem", title)
                    if isDirectory {
                        store.browseDirectory(title: chooseTitle, initialPath: path.wrappedValue) { chosen in
                            path.wrappedValue = chosen
                        }
                    } else {
                        store.browseFile(title: chooseTitle, initialPath: path.wrappedValue) { chosen in
                            path.wrappedValue = chosen
                        }
                    }
                }
                .disabled(store.runState.isActive)
            }
        }
    }
}
