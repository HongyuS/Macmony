import SwiftUI

/// Compact single-machine Control Window showing live VM status, active hardware/display summary,
/// actionable error recovery, quick Shared Folder access, and automatic 4-step OOBE Setup Wizard
/// presentation when no HarmonyOS PC container is ready yet.
struct ControlWindowView: View {
    @Bindable var store: MacmonyAppStore
    @Environment(\.openWindow) private var openWindow

    private var summaryLine: String {
        let resText = store.profile.enableRetinaHiDPI
            ? L10n.fmt("control.summary.retina", store.profile.width, store.profile.height)
            : L10n.fmt("control.summary.standard", store.profile.width, store.profile.height)
        var parts: [String] = [
            L10n.fmt("control.summary.vcpus", store.profile.cpuCount),
            L10n.fmt("control.summary.memory", store.profile.memoryMB / 1024),
            store.profile.enableHardwareGPU
                ? store.profile.vulkanBackend.shortLabel
                : L10n.tr("control.summary.softwareGPU"),
            resText,
            L10n.fmt("control.summary.refreshHz", store.profile.refreshHz),
            store.profile.networkMode.shortLabel,
        ]
        if !store.profile.enableAudio {
            parts.append(L10n.tr("control.summary.noAudio"))
        }
        return parts.joined(separator: " · ")
    }

    private var statusColor: Color {
        if store.isUpgradingRuntime && store.runState != .stopping {
            return .accentColor
        }
        switch store.runState {
        case .running: return .green
        case .paused, .starting, .stopping: return .orange
        case .error: return .red
        case .stopped: return .secondary
        }
    }

    private var statusText: String {
        if store.isUpgradingRuntime && store.runState != .stopping {
            return L10n.tr("overlay.upgrading.shortTitle")
        }
        return store.runState.label
    }

    var body: some View {
        Group {
            if store.showingOnboardingWizard {
                OnboardingWizardView(store: store)
            } else {
                controlDashboard
            }
        }
        .onAppear {
            store.onRequestOpenDisplayWindow = {
                openWindow(id: "display", value: "primary")
            }
        }
    }

    private var controlDashboard: some View {
        VStack(spacing: 18) {
            MacmonyAppIconView(size: 92)

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Text(L10n.tr("window.display.title"))
                        .font(.title2.weight(.semibold))
                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 7, height: 7)
                        Text(statusText)
                            .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(statusColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(statusColor)
                }

                Text(summaryLine)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                if let usage = store.diskUsage, store.profile.isReadyToBoot {
                    Text(L10n.fmt("settings.storage.diskCapacity.summary", usage.formattedLogical, usage.formattedAllocated))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            if let banner = store.sideloadBanner {
                controlSideloadBanner(banner)
            }

            if store.isUpgradingRuntime && store.runState != .stopping {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr("overlay.upgrading.title"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if store.diskOperationInProgress {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(store.diskOperationStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if case .error(let errText) = store.runState {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(errText)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    VMErrorRecoveryButtons(store: store, openDisplayOnRetry: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if let diskErr = store.diskOperationError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(diskErr)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if !store.profile.isReadyToBoot {
                Text(store.profile.missingPathsSummary ?? L10n.tr("control.chooseDataHint"))
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 10) {
                if store.runState.isActive || store.isUpgradingRuntime {
                    Button {
                        openWindow(id: "display", value: "primary")
                    } label: {
                        Label(L10n.tr("control.action.showDisplay"), systemImage: "macwindow")
                            .frame(minWidth: 120)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button(role: .destructive) {
                        store.stopVM()
                    } label: {
                        Label(L10n.tr("control.action.stop"), systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                } else if store.profile.isReadyToBoot {
                    Button {
                        store.startVM()
                        if store.runState.isActive || store.isUpgradingRuntime {
                            openWindow(id: "display", value: "primary")
                        }
                    } label: {
                        Label(L10n.tr("control.action.start"), systemImage: "play.fill")
                            .frame(minWidth: 112)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(store.diskOperationInProgress)

                    if store.profile.sharedFolderExists {
                        Button {
                            store.openSharedFolderInFinder()
                        } label: {
                            Label(L10n.tr("control.action.openSharedFolder"), systemImage: "folder")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }
                } else {
                    Button {
                        store.openOnboardingWizard()
                    } label: {
                        Label(L10n.tr("control.action.setupAssistant"), systemImage: "wand.and.stars")
                            .frame(minWidth: 140)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button {
                        store.chooseDataFolder()
                    } label: {
                        Label(L10n.tr("control.action.chooseDataFolder"), systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 26)
        .frame(width: 472)
        .navigationTitle(L10n.tr("window.control.title"))
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if store.profile.sharedFolderExists {
                    Button {
                        store.openSharedFolderInFinder()
                    } label: {
                        Label(L10n.tr("control.toolbar.sharedFolder"), systemImage: "folder")
                    }
                    .help(L10n.tr("control.toolbar.sharedFolder.help"))
                }

                if !store.runState.isActive && !store.isUpgradingRuntime {
                    Button {
                        store.openOnboardingWizard()
                    } label: {
                        Label(L10n.tr("control.toolbar.setupAssistant"), systemImage: "wand.and.stars")
                    }
                    .help(L10n.tr("control.toolbar.setupAssistant.help"))
                }

                SettingsLink {
                    Label(L10n.tr("control.toolbar.settings"), systemImage: "gearshape")
                }
                .help(L10n.tr("control.toolbar.settings.help"))
            }
        }
    }

    private func controlSideloadBanner(_ banner: SideloadBanner) -> some View {
        HStack(spacing: 10) {
            Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "shippingbox.fill")
                .foregroundStyle(banner.isError ? .red : .accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(banner.title).font(.callout.weight(.semibold))
                Text(banner.detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button {
                store.sideloadBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.tr("common.dismiss"))
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Reusable actionable recovery buttons shown alongside VM errors in both `ControlWindowView`
/// and `DisplayWindowView`, wrapping cleanly when multiple recovery actions apply simultaneously.
struct VMErrorRecoveryButtons: View {
    let store: MacmonyAppStore
    let openDisplayOnRetry: Bool
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        WrappingHStack(horizontalSpacing: 8, verticalSpacing: 8) {
            if store.canRetryWithMoltenVK {
                Button {
                    store.retryWithMoltenVK()
                    if openDisplayOnRetry && (store.runState.isActive || store.isUpgradingRuntime) {
                        openWindow(id: "display", value: "primary")
                    }
                } label: {
                    Label(L10n.tr("recovery.retryMoltenVK"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            if store.canRepairSystemDisk {
                Button {
                    store.repairRootfsDisk()
                } label: {
                    Label(L10n.tr("recovery.repairDisk"), systemImage: "wrench.and.screwdriver")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(store.diskOperationInProgress)
            }

            Button {
                store.revealBootLogInFinder()
            } label: {
                Label(L10n.tr("recovery.showBootLog"), systemImage: "doc.text.magnifyingglass")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!store.bootSerialLogExists && !FileManager.default.fileExists(atPath: store.profile.containerDirectoryURL.path))

            SettingsLink {
                Label(L10n.tr("recovery.settings"), systemImage: "gearshape")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }
}

/// Lightweight flow layout wrapping action buttons onto subsequent rows without clipping.
private struct WrappingHStack: Layout {
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                maxRowWidth = max(maxRowWidth, x - horizontalSpacing)
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
        maxRowWidth = max(maxRowWidth, max(0, x - horizontalSpacing))
        return CGSize(width: maxRowWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
