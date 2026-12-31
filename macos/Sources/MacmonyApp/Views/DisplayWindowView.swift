import SwiftUI

/// Dedicated full-bleed VM Display window with live auto-adaptive guest resolution,
/// edge-to-edge native macOS Space Full Screen support, minimalist pure-black HarmonyOS boot &
/// shutdown surfaces with realistic time-paced progress, Liquid Glass boot failure recovery,
/// and a consumer-friendly live performance & device status popover.
struct DisplayWindowView: View {
    @Bindable var store: MacmonyAppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var isDropTargeted = false
    @State private var showingStatusPopover = false
    @State private var showTechnicalStatusDetails = false

    private var showBootScreen: Bool {
        guard store.displayMetalError == nil, store.runState != .stopping else { return false }
        if case .error = store.runState { return false }
        if store.isAutoStartingOnLaunch || store.isUpgradingRuntime { return true }
        return store.runState == .starting
            || (store.runState == .running && !store.hasRenderedFirstFrame)
    }

    private var windowSubtitle: String {
        if store.isUpgradingRuntime {
            return L10n.tr("overlay.upgrading.shortTitle")
        }
        switch store.runState {
        case .paused, .stopping:
            return store.runState.label
        case .running, .starting, .stopped, .error:
            return ""
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let metalErr = store.displayMetalError {
                displayErrorOverlay(
                    title: L10n.tr("display.metalError.title"),
                    detail: metalErr
                )
            } else if case .error(let errText) = store.runState {
                displayErrorOverlay(
                    title: L10n.tr("display.vmError.title"),
                    detail: errText
                )
            } else if store.runState.isActive && !store.isUpgradingRuntime {
                DisplaySurfaceView(store: store) { message in
                    store.handleMetalSurfaceFailure(message)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea(store.isDisplayFullScreen ? .all : [])
            } else if !store.isUpgradingRuntime && store.runState != .stopping {
                ContentUnavailableView {
                    Label(L10n.tr("display.stopped.title"), systemImage: "desktopcomputer")
                } description: {
                    Text(store.lastStatusMessage)
                } actions: {
                    Button(L10n.tr("control.action.start")) {
                        store.startVM()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.profile.isReadyToBoot || store.isAnyMaintenanceBusy)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .preferredColorScheme(.dark)
            }

            // Minimalist pure-black boot screen — unmounts cleanly after fade-out so no transparent
            // SwiftUI/TimelineView layer remains overlaid above the 120 Hz Metal drawable.
            if showBootScreen {
                minimalistBootScreen
                    .transition(.opacity)
            }

            // Minimalist dark shutdown scrim — zero glass card.
            if store.runState == .stopping {
                minimalistShutdownScrim
                    .transition(.opacity)
            }

            // Sideload progress & completion toast at top edge.
            if let banner = store.sideloadBanner {
                VStack {
                    sideloadToast(banner)
                        .padding(.top, 12)
                    Spacer()
                }
            }
        }
        .animation(.easeOut(duration: 0.25), value: showBootScreen)
        .animation(.easeInOut(duration: 0.2), value: store.runState == .stopping)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            store.handleDroppedFileURLs(urls)
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
        .onAppear {
            if store.consumePendingAutoStartOnLaunch() {
                store.startVM()
            }
        }
        .onChange(of: store.runState) { _, newState in
            guard !store.isRebooting && !store.isUpgradingRuntime else { return }
            if case .stopped = newState {
                if !store.isTerminating && !store.displayClosedByUser && store.profile.isReadyToBoot {
                    store.beginWindowTransition()
                    openWindow(id: "control")
                }
                dismiss()
            }
        }
        .navigationTitle(L10n.tr("window.display.title"))
        .navigationSubtitle(windowSubtitle)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    store.togglePauseResume()
                } label: {
                    Label(
                        store.runState == .paused
                            ? L10n.tr("display.toolbar.resume")
                            : L10n.tr("display.toolbar.pause"),
                        systemImage: store.runState == .paused ? "play.fill" : "pause.fill"
                    )
                }
                .disabled(!(store.runState == .running || store.runState == .paused) || store.isUpgradingRuntime)

                Button {
                    store.stopVM()
                } label: {
                    Label(L10n.tr("display.toolbar.stop"), systemImage: "stop.fill")
                }
                .disabled(!store.runState.isActive && !store.isUpgradingRuntime)
            }

            ToolbarSpacer(.fixed)

            ToolbarItemGroup(placement: .primaryAction) {
                if store.profile.enableSideload {
                    Button {
                        store.chooseHAPPackageToSideload()
                    } label: {
                        Label(L10n.tr("display.toolbar.installApp"), systemImage: "shippingbox")
                    }
                    .help(L10n.tr("display.toolbar.installApp.help"))
                    .disabled(store.runState != .running || !store.hasRenderedFirstFrame)
                }

                Button {
                    showingStatusPopover.toggle()
                } label: {
                    Label(L10n.tr("display.toolbar.status"), systemImage: "info.circle")
                }
                .help(L10n.tr("display.toolbar.status.help"))
                .popover(isPresented: $showingStatusPopover, arrowEdge: .bottom) {
                    statusPopoverContent
                }

                SettingsLink {
                    Label(L10n.tr("display.toolbar.settings"), systemImage: "gearshape")
                }
                .help(L10n.tr("display.toolbar.settings.help"))
            }
        }
    }

    // MARK: - Minimalist Boot & Shutdown Surfaces (Zero Glass Cards)

    private var minimalistBootScreen: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TimelineView(.animation(minimumInterval: 0.1, paused: !showBootScreen)) { context in
                let progress = min(1.0, max(0.04, store.currentPacedBootProgress(at: context.date)))
                VStack(spacing: 52) {
                    // Larger, bolder pure-white HarmonyOS geometric ring + horizon bar.
                    VStack(spacing: 14) {
                        Circle()
                            .stroke(Color.white.opacity(0.95), lineWidth: 6.5)
                            .frame(width: 88, height: 88)

                        Capsule()
                            .fill(Color.white.opacity(0.92))
                            .frame(width: 48, height: 5)
                    }
                    .accessibilityHidden(true)

                    // Thin macOS-style pure-white horizontal progress bar placed 52 pt underneath.
                    VStack(spacing: 14) {
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.white.opacity(0.22))
                                .frame(width: 220, height: 4.5)

                            Capsule()
                                .fill(Color.white.opacity(0.96))
                                .frame(width: max(12, 220 * progress), height: 4.5)
                                .animation(.easeOut(duration: 0.25), value: progress)
                        }

                        if store.isUpgradingRuntime {
                            Text(L10n.tr("overlay.upgrading.caption"))
                                .font(.caption)
                                .foregroundStyle(Color.white.opacity(0.64))
                        }
                    }
                }
            }
        }
    }

    private var minimalistShutdownScrim: some View {
        ZStack {
            Color.black.opacity(0.88).ignoresSafeArea()

            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                Text(L10n.tr("overlay.stopping.caption"))
                    .font(.callout)
                    .foregroundStyle(Color.white.opacity(0.76))
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Boot Failure Screen (Liquid Glass Capsules + Colored Circular Actions)

    private func displayErrorOverlay(title: String, detail: String) -> some View {
        ZStack {
            RadialGradient(
                colors: [
                    Color(red: 0.14, green: 0.16, blue: 0.22).opacity(0.55),
                    Color.black,
                ],
                center: .center,
                startRadius: 20,
                endRadius: 420
            )
            .ignoresSafeArea()

            GeometryReader { proxy in
                ScrollView(.vertical) {
                    VStack(spacing: 22) {
                        VStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 42, weight: .semibold))
                                .foregroundStyle(.orange)
                                .symbolRenderingMode(.multicolor)

                            Text(title)
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)

                            Text(detail)
                                .font(.callout)
                                .foregroundStyle(Color.white.opacity(0.74))
                                .lineSpacing(4)
                                .multilineTextAlignment(.center)
                                .textSelection(.enabled)
                                .frame(maxWidth: 420)
                        }

                        if store.diskOperationInProgress {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(store.diskOperationStatus)
                                    .font(.caption)
                                    .foregroundStyle(Color.white.opacity(0.78))
                            }
                        } else if store.isExportingDiagnostics {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(L10n.tr("diagnostics.export.progress"))
                                    .font(.caption)
                                    .foregroundStyle(Color.white.opacity(0.78))
                            }
                        } else if let diagMsg = store.diagnosticsExportMessage {
                            Label(diagMsg, systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else if let diagErr = store.diagnosticsExportError {
                            Label(diagErr, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 420)
                        } else if let diskErr = store.diskOperationError {
                            Label(diskErr, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 420)
                        }

                        VMErrorRecoveryStack(
                            store: store,
                            compact: false,
                            onRetry: {
                                store.clearErrorDiagnostics()
                                store.startVM()
                            },
                            onClose: {
                                store.clearErrorDiagnostics()
                                if store.profile.isReadyToBoot {
                                    store.beginWindowTransition()
                                    openWindow(id: "control")
                                }
                                dismiss()
                            },
                            onRepairedAndStarted: nil
                        )
                    }
                    .padding(.horizontal, 32)
                    .padding(.vertical, 36)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .center)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .preferredColorScheme(.dark)
    }

    private func sideloadToast(_ banner: SideloadBanner) -> some View {
        HStack(spacing: 10) {
            Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "shippingbox.fill")
                .foregroundStyle(banner.isError ? .red : .accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(banner.title).font(.headline)
                Text(banner.detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button {
                store.sideloadBanner = nil
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.tr("common.dismiss"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .frame(maxWidth: 460)
    }

    // MARK: - Consumer-Friendly Live Status Popover

    private var statusPopoverContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                Text(L10n.tr("status.title"))
                    .font(.headline)
                Spacer()
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusBadgeColor)
                        .frame(width: 7, height: 7)
                    Text(store.runState.label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.06), in: Capsule())
            }

            // Top Performance Gauges (CPU, Memory, Display)
            VStack(alignment: .leading, spacing: 12) {
                performanceGaugeRow(
                    icon: "cpu",
                    title: L10n.tr("status.cpu"),
                    valueText: L10n.fmt("status.cpu.value", Int(store.cpuUsagePercent.rounded())),
                    fraction: store.cpuUsagePercent / 100.0,
                    tint: cpuTintColor
                )

                performanceGaugeRow(
                    icon: "memorychip",
                    title: L10n.tr("status.memory"),
                    valueText: formattedMemorySummary,
                    fraction: store.memoryUsageFraction,
                    tint: memoryTintColor
                )

                HStack(spacing: 8) {
                    Image(systemName: "display")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                    Text(L10n.tr("status.display"))
                        .font(.callout)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        Text(consumerDisplaySummary)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if let badge = activeDisplayBadge {
                            Text(badge.label)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(badge.color.opacity(0.16), in: Capsule())
                                .foregroundStyle(badge.color)
                        }
                    }
                }
            }
            .padding(12)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            // Clean Consumer Device & Connectivity Rows
            VStack(alignment: .leading, spacing: 9) {
                consumerStatusRow(
                    icon: networkIconName,
                    title: L10n.tr("status.network"),
                    value: store.consumerNetworkSummary
                )
                consumerStatusRow(
                    icon: "speaker.wave.2",
                    title: L10n.tr("status.audio"),
                    value: store.profile.enableAudio
                        ? L10n.tr("status.value.enabled")
                        : L10n.tr("status.value.disabled")
                )
                consumerStatusRow(
                    icon: "doc.on.clipboard",
                    title: L10n.tr("status.clipboard"),
                    value: store.profile.enableClipboard
                        ? L10n.tr("status.clipboard.bidirectional")
                        : L10n.tr("status.value.disabled")
                )
                consumerStatusRow(
                    icon: "camera",
                    title: L10n.tr("status.camera"),
                    value: consumerCameraStatus,
                    accentColor: (store.profile.enableCamera && store.cameraCapturing) ? .green : nil
                )
            }
            .padding(.horizontal, 2)

            Divider()

            // Collapsed Power-User Technical Details
            DisclosureGroup(L10n.tr("status.technicalDetails"), isExpanded: $showTechnicalStatusDetails) {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                    GridRow {
                        Text(L10n.tr("status.gpu")).foregroundStyle(.secondary)
                        Text(store.profile.enableHardwareGPU
                             ? store.profile.vulkanBackend.shortLabel
                             : L10n.tr("status.gpu.software"))
                    }
                    GridRow {
                        Text(L10n.tr("status.zeroCopy")).foregroundStyle(.secondary)
                        Text(L10n.fmt("status.zeroCopy.value", store.zeroCopyFrameCount))
                    }
                    GridRow {
                        Text(L10n.tr("status.videoToolbox")).foregroundStyle(.secondary)
                        Text(store.profile.enableVideoToolbox
                             ? L10n.fmt("status.videoToolbox.decoded", store.videoFramesDecoded)
                             : L10n.tr("status.value.disabled"))
                    }
                    GridRow {
                        Text(L10n.tr("status.hdr")).foregroundStyle(.secondary)
                        Text(edrStatusSummary)
                    }
                    GridRow {
                        Text(L10n.tr("status.displayDPI")).foregroundStyle(.secondary)
                        Text(L10n.fmt("status.display.value", store.currentResolution, store.activeDPI))
                    }
                    GridRow {
                        Text(L10n.tr("status.services")).foregroundStyle(.secondary)
                        Text(technicalServicesSummary)
                    }
                }
                .font(.caption)
                .padding(.top, 8)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 316)
        .onAppear {
            store.setStatusPopoverVisible(true)
        }
        .onDisappear {
            store.setStatusPopoverVisible(false)
        }
    }

    private func performanceGaugeRow(
        icon: String,
        title: String,
        valueText: String,
        fraction: Double,
        tint: Color
    ) -> some View {
        let clamped = min(1.0, max(0.0, fraction.isFinite ? fraction : 0.0))
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(title)
                    .font(.callout)
                Spacer(minLength: 8)
                Text(valueText)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.10))
                    Capsule()
                        .fill(tint.gradient)
                        .frame(width: clamped > 0.01 ? max(6, geo.size.width * clamped) : 0)
                        .animation(.easeOut(duration: 0.3), value: clamped)
                }
            }
            .frame(height: 5)
        }
    }

    private func consumerStatusRow(
        icon: String,
        title: String,
        value: String,
        accentColor: Color? = nil
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text(title)
                .font(.callout)
            Spacer(minLength: 10)
            if let accentColor {
                HStack(spacing: 5) {
                    Circle()
                        .fill(accentColor)
                        .frame(width: 6, height: 6)
                    Text(value)
                        .font(.callout)
                        .foregroundStyle(accentColor)
                }
            } else {
                Text(value)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private var statusBadgeColor: Color {
        switch store.runState {
        case .running: return .green
        case .paused, .starting, .stopping: return .orange
        case .error: return .red
        case .stopped: return .secondary
        }
    }

    private var cpuTintColor: Color {
        if store.cpuUsagePercent >= 90 { return .red }
        if store.cpuUsagePercent >= 75 { return .orange }
        return .blue
    }

    private var memoryTintColor: Color {
        if store.memoryUsageFraction >= 0.88 { return .orange }
        return .indigo
    }

    private var formattedMemorySummary: String {
        let usedGB = Double(store.memoryFootprintBytes) / (1024.0 * 1024.0 * 1024.0)
        let totalGB = max(1.0, Double(store.profile.memoryMB) / 1024.0)
        let totalStr = totalGB.rounded() == totalGB
            ? String(format: "%.0f GB", totalGB)
            : String(format: "%.1f GB", totalGB)
        let usedStr = String(format: "%.1f GB", max(0.0, usedGB))
        return "\(usedStr) / \(totalStr)"
    }

    private var consumerDisplaySummary: String {
        let fpsPart: String
        if store.liveFPS >= 0.5 {
            fpsPart = L10n.fmt("status.frameRate.integer", Int(store.liveFPS.rounded()))
        } else {
            fpsPart = "—"
        }
        return "\(fpsPart) · \(store.currentResolution)"
    }

    private var activeDisplayBadge: (label: String, color: Color)? {
        if store.profile.enableEDR && store.hostDisplayCapabilities.supportsEDR && store.activeEDRGain > 1.01 {
            return ("HDR", .orange)
        }
        if store.activeColorSpace == .displayP3 || store.hostDisplayCapabilities.supportsP3 {
            return ("P3", .blue)
        }
        return nil
    }

    private var networkIconName: String {
        guard store.profile.networkMode == .nat, store.currentNetworkSnapshot.connected != 0 else {
            return "wifi.slash"
        }
        switch store.currentNetworkSnapshot.kind {
        case .wifi: return "wifi"
        case .ethernet: return "cable.connector"
        case .offline: return "wifi.slash"
        }
    }

    private var consumerCameraStatus: String {
        guard store.profile.enableCamera else {
            return L10n.tr("status.value.disabled")
        }
        return store.cameraCapturing
            ? L10n.tr("status.camera.inUse")
            : L10n.tr("status.value.ready")
    }

    private var technicalServicesSummary: String {
        var active: [String] = []
        if store.inputConnected { active.append(L10n.tr("status.input")) }
        if store.clipboardConnected { active.append(L10n.tr("status.clipboard")) }
        if store.sideloadConnected { active.append(L10n.tr("status.sideload")) }
        if store.systemSyncConnected { active.append(L10n.tr("status.systemSync")) }
        return active.isEmpty ? L10n.tr("status.value.idle") : active.joined(separator: " · ")
    }

    private var edrStatusSummary: String {
        let caps = store.hostDisplayCapabilities
        let csLabel: String
        switch store.activeColorSpace {
        case .sRGB: csLabel = "sRGB"
        case .displayP3: csLabel = "P3"
        case .bt2020HLG: csLabel = "HLG"
        case .bt2020PQ: csLabel = "PQ"
        case .bt2020Linear: csLabel = "BT.2020"
        }
        guard store.profile.enableEDR && caps.supportsEDR else {
            return L10n.fmt("status.edr.sdr", csLabel)
        }
        let headroom = Double(caps.effectiveEDRHeadroom)
        let nits = Int(caps.peakLuminanceNits.rounded())
        if store.activeEDRGain > 1.01 {
            return L10n.fmt("status.edr.hdrActive", Double(store.activeEDRGain), headroom, nits, csLabel)
        }
        return L10n.fmt("status.edr.ready", headroom, nits, csLabel)
    }
}
