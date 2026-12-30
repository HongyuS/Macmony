import SwiftUI

/// Dedicated full-bleed VM Display window with live auto-adaptive guest resolution,
/// native macOS Space Full Screen support, translucent boot/shutdown/upgrade overlays,
/// actionable error recovery, and clean Liquid Glass toolbar grouping.
/// Closing this window gracefully shuts down the VM to prevent rootfs disk corruption.
struct DisplayWindowView: View {
    @Bindable var store: MacmonyAppStore
    @Environment(\.dismiss) private var dismiss
    @State private var isDropTargeted = false
    @State private var showingStatusPopover = false

    private var showBootOverlay: Bool {
        guard !store.isUpgradingRuntime, store.displayMetalError == nil else { return false }
        return store.runState == .starting
            || (store.runState == .running && !store.hasRenderedFirstFrame)
    }

    private var windowSubtitle: String {
        if store.isUpgradingRuntime {
            return L10n.tr("overlay.upgrading.shortTitle")
        }
        switch store.runState {
        case .running:
            if !store.hasRenderedFirstFrame {
                return store.bootPhase.localizedTitle
            }
            return L10n.fmt("display.subtitle.running", store.currentResolution, store.liveFPS)
        case .paused, .starting, .stopping:
            return store.runState.label
        case .stopped, .error:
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
                    .disabled(!store.profile.isReadyToBoot || store.diskOperationInProgress)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .preferredColorScheme(.dark)
            }

            // Live Boot Progress Overlay — smoothly fades out (0.25s) on first rendered frame.
            bootProgressOverlay
                .opacity(showBootOverlay ? 1.0 : 0.0)
                .allowsHitTesting(showBootOverlay)
                .animation(.easeOut(duration: 0.25), value: showBootOverlay)

            // Automatic Runtime Driver Upgrade Overlay.
            if store.isUpgradingRuntime && store.runState != .stopping {
                runtimeUpgradeOverlay
                    .transition(.opacity)
            }

            // Graceful Shutdown Overlay.
            if store.runState == .stopping {
                shutdownOverlay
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
        .animation(.easeInOut(duration: 0.2), value: store.isUpgradingRuntime)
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
        .onChange(of: store.runState) { _, newState in
            guard !store.isRebooting && !store.isUpgradingRuntime else { return }
            if case .stopped = newState {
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

    // MARK: - Translucent Lifecycle Overlays

    private var bootProgressOverlay: some View {
        VStack(spacing: 18) {
            MacmonyAppIconView(size: 68)

            VStack(spacing: 6) {
                Text(L10n.tr("overlay.boot.title"))
                    .font(.title3.weight(.semibold))
                Text(store.bootPhase.localizedTitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }

            VStack(spacing: 8) {
                ProgressView(value: store.bootPhase.progressFraction, total: 1.0)
                    .progressViewStyle(.linear)
                    .frame(width: 240)
                ProgressView()
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 28)
        .frame(minWidth: 340)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .preferredColorScheme(.dark)
    }

    private var shutdownOverlay: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.regular)
            Text(L10n.tr("overlay.stopping.title"))
                .font(.headline)
            Text(L10n.tr("overlay.stopping.subtitle"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 24)
        .frame(minWidth: 320)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .preferredColorScheme(.dark)
    }

    private var runtimeUpgradeOverlay: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.triangle.2.circlepath.circle")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(Color.accentColor)

            VStack(spacing: 6) {
                Text(L10n.tr("overlay.upgrading.title"))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text(store.runtimeUpgradeDetail.isEmpty
                     ? L10n.tr("overlay.upgrading.subtitle")
                     : store.runtimeUpgradeDetail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            if store.runtimeUpgradeProgress > 0.01 {
                ProgressView(value: store.runtimeUpgradeProgress, total: 1.0)
                    .progressViewStyle(.linear)
                    .frame(width: 260)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 34)
        .padding(.vertical, 26)
        .frame(maxWidth: 440)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .preferredColorScheme(.dark)
    }

    private func displayErrorOverlay(title: String, detail: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 36))
                .foregroundStyle(.red)

            VStack(spacing: 6) {
                Text(title)
                    .font(.title3.weight(.semibold))
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            }

            if store.diskOperationInProgress {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(store.diskOperationStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VMErrorRecoveryButtons(store: store, openDisplayOnRetry: false)

            HStack(spacing: 10) {
                Button(L10n.tr("common.retry")) {
                    store.clearErrorDiagnostics()
                    store.startVM()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!store.profile.isReadyToBoot || store.diskOperationInProgress)

                Button(L10n.tr("common.close")) {
                    store.clearErrorDiagnostics()
                    dismiss()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(28)
        .frame(maxWidth: 480)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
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

    private var statusPopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.tr("status.title"))
                .font(.headline)

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    Text(L10n.tr("status.frameRate")).foregroundStyle(.secondary)
                    Text(L10n.fmt("status.frameRate.value", store.liveFPS))
                }
                GridRow {
                    Text(L10n.tr("status.zeroCopy")).foregroundStyle(.secondary)
                    Text(L10n.fmt("status.zeroCopy.value", store.zeroCopyFrameCount))
                }
                GridRow {
                    Text(L10n.tr("status.display")).foregroundStyle(.secondary)
                    Text(L10n.fmt("status.display.value", store.currentResolution, store.activeDPI))
                }
                GridRow {
                    Text(L10n.tr("status.hdr")).foregroundStyle(.secondary)
                    Text(edrStatusSummary)
                }
                GridRow {
                    Text(L10n.tr("status.gpu")).foregroundStyle(.secondary)
                    Text(store.profile.enableHardwareGPU
                         ? store.profile.vulkanBackend.shortLabel
                         : L10n.tr("status.gpu.software"))
                }
                GridRow {
                    Text(L10n.tr("status.videoToolbox")).foregroundStyle(.secondary)
                    Text(store.profile.enableVideoToolbox
                         ? L10n.fmt("status.videoToolbox.decoded", store.videoFramesDecoded)
                         : L10n.tr("status.value.disabled"))
                }
                GridRow {
                    Text(L10n.tr("status.network")).foregroundStyle(.secondary)
                    Text(
                        store.profile.networkMode == .nat && store.profile.syncNetwork
                            ? store.networkStatusSummary
                            : store.profile.networkMode.shortLabel
                    )
                }
                GridRow {
                    Text(L10n.tr("status.audio")).foregroundStyle(.secondary)
                    Text(store.profile.enableAudio
                         ? L10n.tr("status.audio.coreAudio")
                         : L10n.tr("status.value.disabled"))
                }
                GridRow {
                    Text(L10n.tr("status.input")).foregroundStyle(.secondary)
                    Text(store.inputConnected
                         ? L10n.tr("status.value.connected")
                         : L10n.tr("status.value.idle"))
                }
                GridRow {
                    Text(L10n.tr("status.clipboard")).foregroundStyle(.secondary)
                    Text(!store.profile.enableClipboard
                         ? L10n.tr("status.value.disabled")
                         : (store.clipboardConnected ? L10n.tr("status.value.synced") : L10n.tr("status.value.idle")))
                }
                GridRow {
                    Text(L10n.tr("status.sideload")).foregroundStyle(.secondary)
                    Text(!store.profile.enableSideload
                         ? L10n.tr("status.value.disabled")
                         : (store.sideloadConnected ? L10n.tr("status.value.ready") : L10n.tr("status.value.idle")))
                }
                GridRow {
                    Text(L10n.tr("status.systemSync")).foregroundStyle(.secondary)
                    Text(!store.profile.hasAnySystemSyncEnabled
                         ? L10n.tr("status.value.disabled")
                         : (store.systemSyncConnected ? L10n.tr("status.value.synced") : L10n.tr("status.value.idle")))
                }
                GridRow {
                    Text(L10n.tr("status.camera")).foregroundStyle(.secondary)
                    Text(!store.profile.enableCamera
                         ? L10n.tr("status.value.disabled")
                         : (store.cameraCapturing ? L10n.tr("status.value.capturing") : L10n.tr("status.value.ready")))
                }
            }
            .font(.callout)
        }
        .padding(16)
        .frame(minWidth: 290)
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
