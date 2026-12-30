import SwiftUI

/// Compact single-machine Control Window showing live VM status, active hardware/display summary,
/// boot/error diagnostics, and primary Start / Show Display / Stop / Restore actions.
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
        switch store.runState {
        case .running: return .green
        case .paused, .starting, .stopping: return .orange
        case .error: return .red
        case .stopped: return .secondary
        }
    }

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 44, weight: .ultraLight))
                .foregroundStyle(store.runState == .running ? Color.accentColor : Color.primary)
                .frame(width: 82, height: 82)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Text(L10n.tr("window.display.title"))
                        .font(.title2.weight(.semibold))
                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 7, height: 7)
                        Text(store.runState.label)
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
            }

            if case .error(let errText) = store.runState {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(errText)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if !store.profile.isReadyToBoot {
                Text(store.profile.missingPathsSummary ?? L10n.tr("control.chooseDataHint"))
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 10) {
                if store.runState.isActive {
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
                        if store.runState.isActive {
                            openWindow(id: "display", value: "primary")
                        }
                    } label: {
                        Label(L10n.tr("control.action.start"), systemImage: "play.fill")
                            .frame(minWidth: 112)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    if store.profile.hasSavedState {
                        Button(L10n.tr("control.action.restoreSavedState")) {
                            store.startVM(restoreFromSavedState: true)
                            if store.runState.isActive {
                                openWindow(id: "display", value: "primary")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }
                } else {
                    Button {
                        store.chooseDataFolder()
                    } label: {
                        Label(L10n.tr("control.action.chooseDataFolder"), systemImage: "folder")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 26)
        .frame(width: 456)
        .navigationTitle(L10n.tr("window.control.title"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                SettingsLink {
                    Label(L10n.tr("control.toolbar.settings"), systemImage: "gearshape")
                }
                .help(L10n.tr("control.toolbar.settings.help"))
            }
        }
    }
}
