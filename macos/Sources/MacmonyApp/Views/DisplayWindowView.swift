import SwiftUI

/// Dedicated full-bleed VM Display window with live auto-adaptive guest resolution,
/// native macOS Space Full Screen support, and clean Liquid Glass toolbar grouping.
/// Closing this window gracefully shuts down the VM to prevent rootfs disk corruption.
struct DisplayWindowView: View {
    @Bindable var store: MacmonyAppStore
    @Environment(\.dismiss) private var dismiss
    @State private var isDropTargeted = false
    @State private var showingStatusPopover = false

    private var windowSubtitle: String {
        switch store.runState {
        case .running:
            return L10n.fmt("display.subtitle.running", store.currentResolution, store.liveFPS)
        case .paused, .starting, .stopping:
            return store.runState.label
        case .stopped, .error:
            return ""
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()

            if store.runState.isActive {
                DisplaySurfaceView(store: store)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label(L10n.tr("display.stopped.title"), systemImage: "desktopcomputer")
                } description: {
                    Text(store.lastStatusMessage)
                } actions: {
                    Button(L10n.tr("control.action.start")) {
                        store.startVM()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.profile.isReadyToBoot)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if let banner = store.sideloadBanner {
                sideloadToast(banner)
                    .padding(.top, 12)
            }
        }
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
            guard !store.isRebooting else { return }
            if case .stopped = newState {
                dismiss()
            } else if case .error = newState {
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
                .disabled(!(store.runState == .running || store.runState == .paused))

                Button {
                    store.stopVM()
                } label: {
                    Label(L10n.tr("display.toolbar.stop"), systemImage: "stop.fill")
                }
                .disabled(!store.runState.isActive)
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
                    .disabled(store.runState != .running)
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
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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
