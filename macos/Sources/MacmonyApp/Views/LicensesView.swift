import AppKit
import SwiftUI

/// Entry in bundled `Licenses/manifest.json`.
struct LicenseManifestEntry: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let version: String
    let license: String
    let file: String
    let url: String
    let notes: String

    init(
        id: String,
        name: String,
        version: String,
        license: String,
        file: String,
        url: String,
        notes: String = ""
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.license = license
        self.file = file
        self.url = url
        self.notes = notes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        license = try c.decodeIfPresent(String.self, forKey: .license) ?? ""
        file = try c.decodeIfPresent(String.self, forKey: .file) ?? ""
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
    }
}

/// Native macOS split-view browser presenting bundled open-source licenses and third-party notices
/// read from `Licenses/manifest.json` inside `Bundle.main` (or `Bundle.module`).
struct LicensesView: View {
    @State private var entries: [LicenseManifestEntry] = []
    @State private var licensesDirectory: URL?
    @State private var selectedID: String?
    @State private var searchText: String = ""
    @State private var loadedLicenseText: String = ""
    @State private var copiedConfirmation: Bool = false

    private var filteredEntries: [LicenseManifestEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return entries }
        return entries.filter { entry in
            entry.name.localizedCaseInsensitiveContains(query)
                || entry.license.localizedCaseInsensitiveContains(query)
                || entry.notes.localizedCaseInsensitiveContains(query)
        }
    }

    private var selectedEntry: LicenseManifestEntry? {
        guard let selectedID else { return filteredEntries.first }
        return entries.first(where: { $0.id == selectedID }) ?? filteredEntries.first
    }

    var body: some View {
        NavigationSplitView {
            List(filteredEntries, selection: $selectedID) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    Text(entry.license)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.vertical, 2)
                .tag(entry.id)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 300)
        } detail: {
            if let entry = selectedEntry {
                licenseDetailView(entry)
            } else {
                ContentUnavailableView(
                    L10n.tr("licenses.empty.title"),
                    systemImage: "doc.plaintext",
                    description: Text(L10n.tr("licenses.empty.detail"))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 700, maxWidth: .infinity, minHeight: 460, maxHeight: .infinity)
        .searchable(text: $searchText, prompt: L10n.tr("licenses.search.prompt"))
        .navigationTitle(L10n.tr("licenses.window.title"))
        .onAppear {
            loadManifest()
        }
        .onChange(of: selectedID) { _, _ in
            loadSelectedLicenseText()
        }
    }

    private func licenseDetailView(_ entry: LicenseManifestEntry) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(entry.name)
                        .font(.title2.weight(.semibold))
                        .lineLimit(1)
                    if !entry.version.isEmpty {
                        Text(entry.version)
                            .font(.caption.monospaced())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.quaternary, in: Capsule())
                    }
                    if !entry.license.isEmpty {
                        Text(entry.license)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                    Spacer(minLength: 8)
                    Button {
                        copyLicenseText()
                    } label: {
                        Label(
                            copiedConfirmation ? L10n.tr("licenses.copied") : L10n.tr("licenses.copy"),
                            systemImage: copiedConfirmation ? "checkmark" : "doc.on.doc"
                        )
                    }
                    .controlSize(.small)
                    .disabled(loadedLicenseText.isEmpty)
                }

                if let projectURL = URL(string: entry.url), !entry.url.isEmpty {
                    Link(entry.url, destination: projectURL)
                        .font(.caption)
                }

                if !entry.notes.isEmpty {
                    Text(entry.notes)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            LicenseTextView(
                text: loadedLicenseText.isEmpty ? L10n.tr("licenses.textUnavailable") : loadedLicenseText
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func loadManifest() {
        let fm = FileManager.default
        var candidateDirs: [URL] = []
        if let mainRes = Bundle.main.resourceURL {
            candidateDirs.append(mainRes.appendingPathComponent("Licenses"))
        }
        if let modRes = Bundle.module.resourceURL {
            candidateDirs.append(modRes.appendingPathComponent("Licenses"))
            // SwiftPM `.process("Resources")` flattens subdirectories into the resource bundle root.
            candidateDirs.append(modRes)
        }

        for dir in candidateDirs {
            let manifestURL = dir.appendingPathComponent("manifest.json")
            guard fm.fileExists(atPath: manifestURL.path),
                  let data = try? Data(contentsOf: manifestURL),
                  let decoded = try? JSONDecoder().decode([LicenseManifestEntry].self, from: data),
                  !decoded.isEmpty
            else {
                continue
            }
            licensesDirectory = dir
            entries = decoded
            if selectedID == nil || !decoded.contains(where: { $0.id == selectedID }) {
                selectedID = decoded.first?.id
            }
            loadSelectedLicenseText()
            return
        }

        // Clean built-in fallback for raw SwiftPM dev runs before Licenses/manifest.json is bundled.
        licensesDirectory = nil
        entries = [
            LicenseManifestEntry(
                id: "macmony",
                name: "Macmony",
                version: "0.3.0",
                license: "AGPL-3.0",
                file: "",
                url: "https://github.com/HongyuS/Macmony",
                notes: L10n.tr("licenses.fallback.macmonyNotes")
            )
        ]
        selectedID = entries.first?.id
        loadedLicenseText = L10n.tr("licenses.fallback.fullTextNotice")
    }

    private func loadSelectedLicenseText() {
        copiedConfirmation = false
        guard let entry = selectedEntry else {
            loadedLicenseText = ""
            return
        }
        guard let dir = licensesDirectory, !entry.file.isEmpty else {
            loadedLicenseText = L10n.tr("licenses.fallback.fullTextNotice")
            return
        }
        let fileURL = dir.appendingPathComponent(entry.file)
        if let text = try? String(contentsOf: fileURL, encoding: .utf8) {
            loadedLicenseText = text
        } else {
            loadedLicenseText = L10n.tr("licenses.textUnavailable")
        }
    }

    private func copyLicenseText() {
        guard !loadedLicenseText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(loadedLicenseText, forType: .string)
        copiedConfirmation = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            await MainActor.run {
                copiedConfirmation = false
            }
        }
    }
}

/// Bounded, read-only native AppKit `NSTextView` inside an `NSScrollView` so multi-hundred-line
/// license texts scroll smoothly with native selection/Find without inflating SwiftUI split-view height.
private struct LicenseTextView: NSViewRepresentable {
    let text: String

    final class Coordinator {
        var lastText: String = ""
        weak var textView: NSTextView?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isRichText = false
        textView.usesFindBar = true
        textView.font = NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        textView.textColor = NSColor.labelColor
        textView.textContainerInset = NSSize(width: 18, height: 16)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.string = text

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.lastText = text
        return scrollView
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        CGSize(
            width: proposal.width ?? 520,
            height: proposal.height ?? 400
        )
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        if context.coordinator.lastText != text {
            context.coordinator.lastText = text
            textView.string = text
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }
}
