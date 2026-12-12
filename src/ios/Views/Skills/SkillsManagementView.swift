//
//  SkillsManagementView.swift
//  MinisApp
//
//  Settings-level skill management: list, import, edit, delete.
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import UniformTypeIdentifiers

/// Sort options for the skills list. Mirrors the file browser's sort menu
/// (FileSortKey) with the two keys that make sense for skills.
enum SkillSortKey: String, CaseIterable, Identifiable {
    case name
    case modified

    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .name: return "Name"
        case .modified: return "Date Modified"
        }
    }
}

struct SkillsManagementView: View {
    @ObservedObject private var store = SkillStore.shared
    @State private var showImportSheet = false
    @State private var showSkillsBrowser = false
    @State private var searchQuery = ""
    /// Top toast shared by "Force iCloud Sync All" and "Copy Source URL".
    @State private var toastMessage: String?
    /// Bumped per toast so an older toast's timer cannot clear a newer one.
    @State private var toastToken = 0
    /// Subscribed mirror of `SyncV2Bootstrap.isEnabled` so the
    /// Force-iCloud-Sync menu entry shows / hides reactively when
    /// the user flips the toggle in Settings.
    @AppStorage("cloudSync.v2.enabled") private var iCloudSyncEnabled: Bool = false
    @AppStorage("skillsList.sortKey") private var sortKeyRaw: String = SkillSortKey.name.rawValue
    @AppStorage("skillsList.sortAscending") private var sortAscending: Bool = true

    private var filteredSkills: [Skill] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = q.isEmpty ? store.skills : store.skills.filter {
            $0.name.lowercased().contains(q) || $0.description.lowercased().contains(q)
        }
        let key = SkillSortKey(rawValue: sortKeyRaw) ?? .name
        let sorted: [Skill]
        switch key {
        case .name:
            sorted = base.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .modified:
            sorted = base.sorted { $0.updatedAt < $1.updatedAt }
        }
        return sortAscending ? sorted : sorted.reversed()
    }

    var body: some View {
        List {
            if store.skills.isEmpty {
                Section {
                    Text(AppLocalized("No skills installed. Tap + to import a SKILL.md from GitHub or paste one manually."))
                        .foregroundStyle(.secondary)
                        .font(.subheadline)
                }
            } else if filteredSkills.isEmpty {
                Section {
                    Text(AppLocalized("No skills match \"\(searchQuery)\"."))
                        .foregroundStyle(.secondary)
                        .font(.subheadline)
                }
            }

            ForEach(filteredSkills) { skill in
                NavigationLink {
                    SkillDetailView(skillId: skill.id)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                Text(skill.name).font(.body)
                                importSourceBadge(skill.importSource)
                            }
                            if !skill.description.isEmpty {
                                Text(skill.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            SkillPromptLengthNote(description: skill.description, triggers: skill.triggers)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { skill.isEnabled },
                            set: { store.setEnabled(skill.id, enabled: $0) }
                        ))
                        .labelsHidden()
                    }
                }
                .modifier(SkillSourceURLContextMenu(url: skill.importSource.copyableURL,
                                                    folder: store.skillDirectoryURL(for: skill.id)) {
                    showToast(AppLocalized("Source URL copied"))
                })
            }
            .onDelete { offsets in
                let ids = offsets.map { filteredSkills[$0].id }
                for id in ids { store.deleteSkill(id) }
            }
        }
        .navigationTitle("Skills")
        .searchable(text: $searchQuery, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: Text(AppLocalized("Search skills")))
        .onAppear { store.reload() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // Sort menu — same structure as the file browser's (sort-key
                // picker + direction toggle), persisted via AppStorage.
                Menu {
                    Picker(selection: $sortKeyRaw) {
                        ForEach(SkillSortKey.allCases) { key in
                            Text(key.label).tag(key.rawValue)
                        }
                    } label: {
                        Text("Sort By")
                    }
                    Button {
                        sortAscending.toggle()
                    } label: {
                        Label(
                            sortAscending ? "Ascending" : "Descending",
                            systemImage: sortAscending ? "arrow.up" : "arrow.down"
                        )
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showImportSheet = true
                    } label: {
                        Label(AppLocalized("Import Skill"), systemImage: "square.and.arrow.down")
                    }
                    Button {
                        showSkillsBrowser = true
                    } label: {
                        Label(AppLocalized("Minis Skills"), systemImage: "globe")
                    }
                    // Skill iCloud sync is wired through SyncV2; hide the
                    // force-sync entry entirely when the user has the
                    // feature off in Settings (no-op otherwise).
                    if #available(iOS 17.0, *), iCloudSyncEnabled {
                        Divider()
                        Button {
                            forceSyncAllSkills()
                        } label: {
                            Label(AppLocalized("Force iCloud Sync All"), systemImage: "icloud.and.arrow.up")
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $showImportSheet) {
            ImportSkillSheet()
        }
        .fullScreenCover(isPresented: $showSkillsBrowser, onDismiss: {
            store.reload()
        }) {
            MinisSkillsBrowserView()
        }
        .overlay(alignment: .top) {
            if let msg = toastMessage {
                Text(msg)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.accentColor, in: Capsule())
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.3), value: toastMessage)
    }

    private func forceSyncAllSkills() {
        let count = store.skills.count
        for s in store.skills { store.forceMarkDirty(s.id) }
        SyncCore.shared.scheduleSend(delay: 0.5)
        showToast(AppLocalized("Queued \(count) skills for sync"), seconds: 3)
    }

    private func showToast(_ message: String, seconds: Double = 2) {
        toastToken += 1
        let token = toastToken
        toastMessage = message
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            if toastToken == token { toastMessage = nil }
        }
    }

    @ViewBuilder
    private func importSourceBadge(_ source: SkillImportSource) -> some View {
        switch source {
        case .url:
            Image(systemName: "link")
                .font(.caption2)
                .foregroundStyle(.blue)
        case .file:
            Image(systemName: "doc")
                .font(.caption2)
                .foregroundStyle(.orange)
        case .bundled:
            Image(systemName: "shippingbox")
                .font(.caption2)
                .foregroundStyle(.green)
        case .session:
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.caption2)
                .foregroundStyle(.purple)
        }
    }
}

// MARK: - Copy Source URL

/// [T-skill-copy-source-url] Long-press "Copy Source URL" for a skill that was
/// installed from a URL. With no URL the view is returned untouched — no empty
/// context menu, so tap / swipe-to-delete / toggle behave exactly as before.
struct SkillSourceURLContextMenu: ViewModifier {
    let url: String?
    /// Menu title; the in-chat MCP detail reuses this for "Copy URL".
    var title: String = AppLocalized("Copy Source URL")
    /// [FEAT-261108-05] The skill's folder: adds "Show in Finder" where the
    /// platform has one (the Mac; SETTINGS_PARITY #8). Nil elsewhere.
    var folder: URL? = nil
    let onCopied: () -> Void

    private var reveal: URL? { AppLifecycle.canRevealInFinder ? folder : nil }

    func body(content: Content) -> some View {
        if url != nil || reveal != nil {
            content.contextMenu {
                if let url {
                    Button {
                        Pasteboard.string = url
                        Haptics.notify(.success)
                        onCopied()
                    } label: {
                        Label(title, systemImage: "link")
                    }
                }
                if let reveal {
                    Button {
                        AppLifecycle.revealInFinder(reveal)
                    } label: {
                        Label(AppLocalized("Show in Finder"), systemImage: "folder")
                    }
                }
            }
        } else {
            content
        }
    }
}

// MARK: - Import Sheet

private struct ImportSkillSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var importMode: ImportMode = .url
    @State private var urlText = ""
    @State private var pastedContent = ""
    @State private var isImporting = false
    @State private var errorMessage: String?
    @State private var showFilePicker = false

    enum ImportMode: String, CaseIterable {
        case url = "URL"
        case paste = "Paste"
        case file = "File"
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Import Method", selection: $importMode) {
                    ForEach(ImportMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                // A segmented picker shows its label beside the segments on the Mac.
                .labelsHidden()
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .padding(.horizontal)

                switch importMode {
                case .url:
                    Section("GitHub URL") {
                        TextField("", text: $urlText, prompt: Text("github.com/user/repo/blob/main/SKILL.md").foregroundColor(.secondary))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .tint(.primary)
                    }

                case .paste:
                    Section("SKILL.md Content") {
                        TextEditor(text: $pastedContent)
                            .font(.system(.caption, design: .monospaced))
                            .keepsLeftToRight()  // [FEAT-261105-11]
                            .frame(minHeight: 200)
                    }

                case .file:
                    Section(footer: Text(AppLocalized("Supports SKILL.md, .skill, and .zip files."))) {
                        Button(AppLocalized("Choose File…")) {
                            SkillFileDocumentPicker.choose(present: { showFilePicker = true }, onImport: importPicked)
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                }
            }
            .navigationTitle(AppLocalized("Import Skill"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .sheetCancel) {
                    Button(AppLocalized("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .sheetConfirm) {
                    if importMode != .file {
                        Button(AppLocalized("Import")) { performImport() }
                            .disabled(isImporting || (importMode == .url ? urlText.isEmpty : pastedContent.isEmpty))
                    }
                }
            }
            .overlay {
                if isImporting {
                    ProgressView("Importing…")
                        .padding()
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .sheet(isPresented: $showFilePicker) {
                SkillFileDocumentPicker(onImport: importPicked)
            }
        }
        .settingsSheetForm()
    }

    private func importPicked(_ result: SkillFilePickResult) {
        do {
            switch result {
            case .text(let content):
                _ = try SkillStore.shared.importSkill(content: content, source: .file)
            case .archiveURL(let url):
                _ = try SkillStore.shared.importFromArchive(at: url)
                try? FileManager.default.removeItem(at: url)
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func performImport() {
        errorMessage = nil
        isImporting = true

        Task { @MainActor in
            do {
                switch importMode {
                case .url:
                    _ = try await SkillStore.shared.importFromGitHub(urlString: urlText.trimmingCharacters(in: .whitespacesAndNewlines))
                case .paste:
                    _ = try SkillStore.shared.importSkill(content: pastedContent, source: .file)
                case .file:
                    break // handled by file picker
                }
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            isImporting = false
        }
    }
}

// MARK: - File Picker

/// Callback receives either a plain-text SKILL.md content string or a file URL for archives.
private enum SkillFilePickResult {
    case text(String)
    case archiveURL(URL)
}

/// The file types the skill import picker offers: text, zip, and `.skill`
/// (a zip with its own extension).
private func skillImportTypes() -> [UTType] {
    var types: [UTType] = [.plainText, .zip]
    if let skillType = UTType(filenameExtension: "skill", conformingTo: .zip) { types.append(skillType) }
    return types
}

/// A picked file as the importer takes it: an archive copied to temp (so it
/// outlives the security scope), or a text file's contents.
private func skillFilePick(_ url: URL) -> SkillFilePickResult? {
    let accessed = url.startAccessingSecurityScopedResource()
    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
    let ext = url.pathExtension.lowercased()
    if ext == "zip" || ext == "skill" {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: tmp)
        return (try? FileManager.default.copyItem(at: url, to: tmp)) != nil ? .archiveURL(tmp) : nil
    }
    return (try? String(contentsOf: url, encoding: .utf8)).map(SkillFilePickResult.text)
}

#if os(iOS)
private struct SkillFileDocumentPicker: UIViewControllerRepresentable {
    let onImport: (SkillFilePickResult) -> Void

    /// iOS presents the document picker as a sheet.
    static func choose(present: () -> Void, onImport: @escaping (SkillFilePickResult) -> Void) {
        present()
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: skillImportTypes())
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onImport: onImport) }

    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onImport: (SkillFilePickResult) -> Void
        init(onImport: @escaping (SkillFilePickResult) -> Void) { self.onImport = onImport }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first, let result = skillFilePick(url) else { return }
            onImport(result)
        }
    }
}
#else
/// The Mac's open panel, shown as the sheet appears; the sheet closes after.
/// Import Skill does not present it: there `choose` runs the panel itself.
private struct SkillFileDocumentPicker: View {
    let onImport: (SkillFilePickResult) -> Void
    @Environment(\.dismiss) private var dismiss

    /// The Mac runs the open panel straight from the button: a sheet nested
    /// in the Import Skill sheet never opens there.
    static func choose(present: () -> Void, onImport: @escaping (SkillFilePickResult) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = skillImportTypes()
        if panel.runModal() == .OK, let url = panel.url, let result = skillFilePick(url) { onImport(result) }
    }

    var body: some View {
        Color.clear.frame(width: 1, height: 1).onAppear {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = skillImportTypes()
            if panel.runModal() == .OK, let url = panel.url, let result = skillFilePick(url) { onImport(result) }
            dismiss()
        }
    }
}
#endif

// MARK: - Settings-style row icon

/// A circular colored badge with a white SF Symbol centered inside, used for
/// the skill detail action rows instead of a bare tinted glyph.
/// [T-skill-detail-icons][T-skill-icon-circular] Spec is copied VERBATIM from
/// the main Settings page rows (ContentView Agent Runtime / Appearance
/// sections): 9pt default-weight white glyph in a 21×21 colored circle —
/// keep the two surfaces identical; don't retune one without the other.
private struct SettingsActionIcon: View {
    let systemImage: String
    let color: Color

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 9))
            .foregroundStyle(.white)
            .frame(width: 21, height: 21)
            .background(color, in: Circle())
    }
}

// MARK: - Skill Detail View

/// [FEAT-261107-01] (OpenMinis#531) A visible note when a skill's
/// description or triggers are longer than what the model is shown
/// (`SkillPromptText` limits): the current length over the limit, and - on
/// the detail page - that the part past it never reaches the model.
private struct SkillPromptLengthNote: View {
    let description: String
    let triggers: [String]
    var explains = false

    var body: some View {
        let descCount = description.count
        let trigCount = SkillPromptText.triggersLength(triggers)
        let descLimit = SkillPromptText.descriptionLimit
        let trigLimit = SkillPromptText.triggersLimit
        let descOver = descCount > descLimit
        let trigOver = trigCount > trigLimit
        if descOver || trigOver {
            VStack(alignment: .leading, spacing: 2) {
                if descOver {
                    Label("Description \(descCount)/\(descLimit)", systemImage: "exclamationmark.triangle")
                }
                if trigOver {
                    Label("Triggers \(trigCount)/\(trigLimit)", systemImage: "exclamationmark.triangle")
                }
                if explains {
                    Text("The model only sees the first \(descLimit) characters of the description and \(trigLimit) of the triggers. The rest is cut off.")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .foregroundStyle(.orange)
        }
    }
}

private struct SkillDetailView: View {
    let skillId: String
    @ObservedObject private var store = SkillStore.shared
    @State private var isUpdating = false
    @State private var showFilePicker = false
    @State private var updateError: String?
    @State private var updatedAgoText: String = ""
    @State private var shareZipURL: URL?
    @State private var editingName: String = ""
    @State private var isEditingName = false
    @State private var showRescanDone = false
    @State private var showForceSyncDone = false
    @State private var showSourceURLCopied = false
    @State private var showDeleteConfirm = false
    @Environment(\.dismiss) private var dismiss
    /// Mirrors `SyncV2Bootstrap.isEnabled` so the per-skill Force iCloud
    /// Sync button shows / hides reactively when the user flips the
    /// iCloud Sync toggle in Settings. Same gating predicate used by
    /// the parent SkillsManagementView plus-menu (commit 47fd61ef).
    @AppStorage("cloudSync.v2.enabled") private var iCloudSyncEnabled: Bool = false

    private var skill: Skill? {
        store.skills.first(where: { $0.id == skillId })
    }

    /// First 5 non-empty lines of the skill body (frontmatter already stripped)
    private var bodyPreview: String {
        guard let skill else { return "" }
        let nonEmpty = skill.body
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let lines = Array(nonEmpty.prefix(5))
        let preview = lines.joined(separator: "\n")
        let hasMore = nonEmpty.count > 5
        return hasMore ? preview + "\n…" : preview
    }

    private var skillFiles: [String] {
        store.listSkillFiles(skillId)
    }

    private static func relativeTime(_ date: Date) -> String {
        let seconds = Int(Date().timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) min ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours) hr ago" }
        let days = hours / 24
        return "\(days) day\(days == 1 ? "" : "s") ago"
    }

    /// Latest modification date across all files in the skill directory.
    private var latestFileModDate: Date? {
        let dir = store.skillDirectoryURL(for: skillId)
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        var latest: Date?
        for case let fileURL as URL in enumerator {
            if let date = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
                if latest == nil || date > latest! { latest = date }
            }
        }
        return latest
    }

    var body: some View {
        List {
            if let skill {
                // ── Meta ──────────────────────────────────────────────
                Section {
                    HStack {
                        Text(AppLocalized("Name"))
                        Spacer()
                        if isEditingName {
                            TextField("Skill name", text: $editingName, onCommit: {
                                commitNameEdit()
                            })
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 200)
                            .submitLabel(.done)
                        } else {
                            Text(skill.name)
                                .foregroundStyle(skill.name == SkillStore.defaultSkillName ? .red : .secondary)
                            Button {
                                editingName = skill.name == SkillStore.defaultSkillName ? "" : skill.name
                                isEditingName = true
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    LabeledContent("Version", value: skill.version)
                    // [FEAT-261107-01] What the model is told besides the name.
                    if !skill.triggers.isEmpty {
                        LabeledContent(AppLocalized("Triggers")) {
                            Text(skill.triggers.joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    SkillPromptLengthNote(description: skill.description, triggers: skill.triggers, explains: true)
                    if let modDate = latestFileModDate {
                        LabeledContent("Last Modified") {
                            Text(Self.relativeTime(modDate))
                                .foregroundStyle(.secondary)
                        }
                    }
                    LabeledContent("Source") {
                        switch skill.importSource {
                        case .url(let url):
                            if showSourceURLCopied {
                                Text(AppLocalized("Copied"))
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            } else {
                                Text(url)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        case .file:
                            Text(AppLocalized("File import")).foregroundStyle(.secondary)
                        case .bundled:
                            Text(AppLocalized("Built-in")).foregroundStyle(.secondary)
                        case .session:
                            Text(AppLocalized("Session created")).foregroundStyle(.secondary)
                        }
                    }
                    // [T-skill-copy-source-url] Long-press the Source row; the
                    // URL itself is truncated to one line, so copying is the
                    // only way to get all of it.
                    .modifier(SkillSourceURLContextMenu(url: skill.importSource.copyableURL) {
                        withAnimation { showSourceURLCopied = true }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            withAnimation { showSourceURLCopied = false }
                        }
                    })
                    LabeledContent(AppLocalized("Usage")) {
                        let freq = store.usageFrequency(for: skill.id)
                        Text(usageFrequencyLabel(freq))
                            .foregroundStyle(usageFrequencyColor(freq))
                    }
                }

                // ── Update actions ────────────────────────────────────
                Section {
                    if case .url = skill.importSource {
                        Button { updateFromURL() } label: {
                            HStack {
                                Label("Update from URL", systemImage: "arrow.triangle.2.circlepath")
                                Spacer()
                                if isUpdating {
                                    ProgressView()
                                } else {
                                    Text(updatedAgoText)
                                        .foregroundStyle(.secondary)
                                        .font(.caption)
                                }
                            }
                        }
                        .disabled(isUpdating)
                    }

                    Button { showFilePicker = true } label: {
                        Label {
                            Text("Update from File…")
                        } icon: {
                            SettingsActionIcon(systemImage: "doc.badge.arrow.up", color: .blue)
                        }
                    }

                    Button {
                        store.rescanFromDisk(skillId)
                        showRescanDone = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { showRescanDone = false }
                    } label: {
                        HStack {
                            Label {
                                Text("Rescan from Disk")
                            } icon: {
                                SettingsActionIcon(systemImage: "arrow.clockwise", color: .orange)
                            }
                            Spacer()
                            if showRescanDone {
                                Text(AppLocalized("Done")).foregroundStyle(.green).font(.caption)
                            }
                        }
                    }

                    // Same iCloud-toggle gate the parent SkillsManagementView
                    // plus-menu uses (47fd61ef). Hide the button outright
                    // when iCloud sync is disabled — the action would no-op
                    // (markDirty + scheduleSend on a disabled engine).
                    if #available(iOS 17.0, *), iCloudSyncEnabled {
                        Button {
                            store.forceMarkDirty(skillId)
                            SyncCore.shared.scheduleSend(delay: 0.5)
                            showForceSyncDone = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { showForceSyncDone = false }
                        } label: {
                            HStack {
                                Label {
                                    Text(AppLocalized("Force iCloud Sync"))
                                } icon: {
                                    SettingsActionIcon(systemImage: "icloud.and.arrow.up", color: .indigo)
                                }
                                Spacer()
                                if showForceSyncDone {
                                    Text(AppLocalized("Queued")).foregroundStyle(.green).font(.caption)
                                }
                            }
                        }
                    }
                }

                // ── Body preview ──────────────────────────────────────
                if !bodyPreview.isEmpty {
                    Section("Description") {
                        Text(bodyPreview)
                            .font(.system(.caption, design: .monospaced))
                            .keepsLeftToRight()  // [FEAT-261105-11]
                            .foregroundStyle(.secondary)
                            .lineLimit(nil)
                    }
                }

                // ── File list ─────────────────────────────────────────
                Section("Files") {
                    ForEach(skillFiles, id: \.self) { relativePath in
                        NavigationLink {
                            SkillFileDetailView(skillId: skillId, relativePath: relativePath)
                        } label: {
                            Label {
                                Text(relativePath)
                                    .font(.system(.subheadline, design: .monospaced))
                            } icon: {
                                Image(systemName: fileIcon(for: relativePath))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if let updateError {
                    Section {
                        Text(updateError).foregroundStyle(.red).font(.caption)
                    }
                }

                // ── Delete ───────────────────────────────────────────
                Section {
                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: {
                        HStack {
                            Spacer()
                            Label(AppLocalized("Delete Skill"), systemImage: "trash")
                            Spacer()
                        }
                    }
                }
            } else {
                Text(AppLocalized("Skill not found.")).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(skill?.name ?? "Skill")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { shareSkill() } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .disabled(skill == nil)
            }
        }
        .onAppear { refreshUpdatedAgo() }
        .sheet(isPresented: Binding(get: { shareZipURL != nil }, set: { if !$0 { cleanupShareZip() } })) {
            if let url = shareZipURL {
                ActivityView(activityItems: [url]) {
                    cleanupShareZip()
                }
            }
        }
        .sheet(isPresented: $showFilePicker) {
            SkillFileDocumentPicker { result in
                do {
                    switch result {
                    case .text(let newContent):
                        try store.updateSkillContent(skillId, newContent: newContent)
                    case .archiveURL(let url):
                        _ = try store.importFromArchive(at: url)
                        try? FileManager.default.removeItem(at: url)
                    }
                    updateError = nil
                } catch {
                    updateError = error.localizedDescription
                }
            }
        }
        .alert(AppLocalized("Delete Skill"), isPresented: $showDeleteConfirm) {
            Button(AppLocalized("Delete"), role: .destructive) {
                store.deleteSkill(skillId)
                dismiss()
            }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        } message: {
            Text(AppLocalized("Are you sure you want to delete this skill? This action cannot be undone."))
        }
    }

    private func usageFrequencyLabel(_ freq: SkillStore.UsageFrequency) -> String {
        switch freq {
        case .never:  return AppLocalized("Never Used")
        case .low:    return AppLocalized("Low Usage")
        case .regular: return AppLocalized("Regular Usage")
        case .high:   return AppLocalized("High Usage")
        }
    }

    private func usageFrequencyColor(_ freq: SkillStore.UsageFrequency) -> Color {
        switch freq {
        case .never:  return .secondary
        case .low:    return .blue
        case .regular: return .orange
        case .high:   return .green
        }
    }

    private func commitNameEdit() {
        isEditingName = false
        let newName = editingName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, let skill, newName != skill.name else { return }
        store.renameSkill(skillId, newName: newName)
    }

    private func fileIcon(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "md":   return "doc.text"
        case "py":   return "doc.plaintext"
        case "sh":   return "terminal"
        case "json": return "curlybraces"
        case "yaml", "yml": return "list.bullet.indent"
        case "png", "jpg", "jpeg", "gif", "webp": return "photo"
        default:     return "doc"
        }
    }

    private func updateFromURL() {
        isUpdating = true
        updateError = nil
        Task { @MainActor in
            do {
                try await store.updateFromURL(skillId)
            } catch {
                updateError = error.localizedDescription
            }
            isUpdating = false
            refreshUpdatedAgo()
        }
    }

    private func cleanupShareZip() {
        // [T-mac-share-save-race] Do NOT delete the exported zip here. On Mac
        // (Designed for iPad) the share popover closes — firing BOTH this
        // sheet-dismiss path and completionWithItemsHandler — BEFORE the
        // out-of-process "Save" folder panel / "Copy" file-promise consumer
        // has actually read the file. Deleting on dismissal raced that
        // consumer: the user picked a folder and nothing landed (and pasting
        // into a mounted folder failed), intermittently — small zips
        // sometimes won the race. Exports live in per-share directories
        // under tmp/ and are swept by sweepStaleSkillExports() after 24h
        // (plus the system's own tmp purge), so nothing leaks.
        shareZipURL = nil
    }

    /// [T-mac-share-save-race] Remove skill-export tmp directories older than
    /// 24h. Called before each new export — by then any pending Save/Copy/
    /// AirDrop consumer of an old export has long finished.
    private static func sweepStaleSkillExports() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        for url in entries where url.lastPathComponent.hasPrefix("skill-export-") {
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if mod < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }

    private func shareSkill() {
        guard let skill else { return }
        let skillDir = store.skillDirectoryURL(for: skill.id)
        let fm = FileManager.default
        Self.sweepStaleSkillExports()
        // [T-mac-share-save-race] Unique per-export directory so consecutive
        // shares of the same skill never overwrite/delete a zip an earlier
        // share's consumer might still be reading.
        let exportDir = fm.temporaryDirectory
            .appendingPathComponent("skill-export-\(UUID().uuidString)", isDirectory: true)
        // Sanitize the name for a filesystem-safe, single-component zip name.
        let safeName = skill.name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let zipName = "\(safeName.isEmpty ? "skill" : safeName).zip"
        let zipURL = exportDir.appendingPathComponent(zipName)
        do {
            try fm.createDirectory(at: exportDir, withIntermediateDirectories: true)
        } catch {
            updateError = "Failed to create zip: \(error.localizedDescription)"
            return
        }
        do {
            let coordinator = NSFileCoordinator()
            var error: NSError?
            // Surface a copy failure instead of swallowing it with `try?` — a
            // missing/empty zip is exactly what produced the empty save.
            var copyError: Error?
            coordinator.coordinate(readingItemAt: skillDir, options: [.forUploading], error: &error) { tempZipURL in
                do {
                    try FileManager.default.copyItem(at: tempZipURL, to: zipURL)
                } catch {
                    copyError = error
                }
            }
            if let error { throw error }
            if let copyError { throw copyError }
            // Verify the zip materialized and is non-empty before presenting
            // the share sheet, so we never vend an empty file.
            let attrs = try FileManager.default.attributesOfItem(atPath: zipURL.path)
            let size = (attrs[.size] as? Int64) ?? 0
            guard size > 0 else {
                throw NSError(domain: "SkillExport", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Exported zip is empty"])
            }
            shareZipURL = zipURL
        } catch {
            updateError = "Failed to create zip: \(error.localizedDescription)"
        }
    }

    private func refreshUpdatedAgo() {
        guard let skill else { updatedAgoText = ""; return }
        let elapsed = Date().timeIntervalSince(skill.updatedAt)
        switch elapsed {
        case ..<60:      updatedAgoText = "just now"
        case ..<3600:    updatedAgoText = "\(Int(elapsed / 60)) min ago"
        case ..<86400:   updatedAgoText = "\(Int(elapsed / 3600)) hr ago"
        default:         updatedAgoText = "\(Int(elapsed / 86400)) days ago"
        }
    }
}

// MARK: - Skill File Detail View

private struct SkillFileDetailView: View {
    let skillId: String
    let relativePath: String

    @ObservedObject private var store = SkillStore.shared
    @State private var content: String = ""
    /// [FIX-261105-03] The text as it is on disk (last load or save). Save
    /// shows only when the editor differs from it. The old `hasChanges` flag
    /// flipped in `onChange(of: content)`, and loading the file in onAppear
    /// is itself a change, so Save appeared before any edit.
    @State private var savedContent: String = ""
    @State private var saveError: String?

    private var hasChanges: Bool { content != savedContent }

    private var fileName: String {
        (relativePath as NSString).lastPathComponent
    }

    var body: some View {
        TextEditor(text: $content)
            .font(.system(.caption, design: .monospaced))
            .keepsLeftToRight()  // [FEAT-261105-11] skill file source
            .padding(.horizontal, 8)
            .overlay(alignment: .bottom) {
                if let saveError {
                    Text(saveError)
                        .foregroundStyle(.red)
                        .font(.caption)
                        .padding(8)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                        .padding()
                }
            }
            .navigationTitle(fileName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if hasChanges {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(AppLocalized("Save")) { save() }
                    }
                }
            }
            .onAppear {
                let loaded = store.readSkillFile(skillId, relativePath: relativePath) ?? ""
                savedContent = loaded
                content = loaded
            }
    }

    private func save() {
        do {
            try store.writeSkillFile(skillId, relativePath: relativePath, content: content)
            savedContent = content
            saveError = nil
            // [FIX-261104-33] Confirm the write, as the GLOBAL.md editor does.
            // The editor stays open and only the Save button disappears, which
            // users read as "nothing happened".
            MinisToast.show(AppLocalized("Saved"))
        } catch {
            saveError = error.localizedDescription
        }
    }
}

// MARK: - Minis Skills Browser

import WebKit

struct MinisSkillsBrowserView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var coordinator = SkillBrowserCoordinator()

    var body: some View {
        NavigationStack {
            ZStack {
                SkillBrowserWebView(coordinator: coordinator)
                    .ignoresSafeArea(edges: .bottom)

                // HUD overlay
                if coordinator.hudState != .hidden {
                    VStack {
                        Spacer()
                        hudView
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        Spacer().frame(height: 60)
                    }
                    .animation(.spring(response: 0.3), value: coordinator.hudState)
                }
            }
            .navigationTitle("Minis Skills")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(AppLocalized("Done")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(AppLocalized("Import This")) {
                        coordinator.importCurrentSkill()
                    }
                    .disabled(coordinator.hudState == .importing)
                }
            }
            .alert(AppLocalized("Skill Already Exists"), isPresented: $coordinator.showOverwriteConfirm) {
                Button(AppLocalized("Update"), role: .destructive) {
                    coordinator.confirmOverwrite()
                }
                Button(AppLocalized("Cancel"), role: .cancel) {}
            } message: {
                Text(AppLocalized("\"\(coordinator.pendingOverwriteName)\" is already installed. Update to the latest version?"))
            }
        }
    }

    @ViewBuilder
    private var hudView: some View {
        HStack(spacing: 10) {
            switch coordinator.hudState {
            case .importing:
                ProgressView()
                    .tint(.white)
                Text(AppLocalized("Importing…"))
                    .foregroundStyle(.white)
            case .success(let name):
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(AppLocalized("\(name) imported"))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            case .error(let msg):
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.red)
                Text(msg)
                    .foregroundStyle(.white)
                    .lineLimit(2)
            case .hint(let msg):
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(.blue)
                Text(msg)
                    .foregroundStyle(.white)
                    .lineLimit(2)
            case .hidden:
                EmptyView()
            }
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.black.opacity(0.75), in: Capsule())
    }
}

// MARK: - Skill Browser Coordinator

@MainActor
private class SkillBrowserCoordinator: ObservableObject {
    enum HUDState: Equatable {
        case hidden, importing, success(String), error(String), hint(String)
    }

    @Published var currentURL: URL?
    @Published var hudState: HUDState = .hidden
    @Published var showOverwriteConfirm = false
    var pendingImportURL: String = ""
    var pendingImportContent: String = ""
    var pendingOverwriteName: String = ""

    func updateURL(_ url: URL?) {
        currentURL = url
    }

    private func isSkillDirectoryURL(_ url: URL) -> Bool {
        let s = url.absoluteString
        guard s.contains("github.com") else { return true } // Non-GitHub, let it try
        if s.hasSuffix("SKILL.md") { return true }
        // Must contain /tree/ or /blob/ with a path after the branch name
        let pattern = #"github\.com/[^/]+/[^/]+/(tree|blob)/[^/]+/.+"#
        if s.range(of: pattern, options: .regularExpression) != nil { return true }
        // Reject known non-skill pages
        let nonSkill = ["/issues", "/pulls", "/pull/", "/actions", "/settings", "/wiki"]
        if nonSkill.contains(where: { s.contains($0) }) { return false }
        return false
    }

    func importCurrentSkill() {
        guard let url = currentURL else { return }
        let urlString = url.absoluteString

        // Check if URL points to a specific skill directory
        if !isSkillDirectoryURL(url) {
            hudState = .hint(AppLocalized("Select a skill folder first"))
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if case .hint = hudState { hudState = .hidden }
            }
            return
        }

        hudState = .importing

        Task {
            do {
                // Download and parse first to get the real skill name
                let preflight = try await SkillStore.shared.preflightGitHubImport(urlString: urlString)

                // Check if skill already exists
                if SkillStore.shared.skills.contains(where: { $0.id == preflight.id }) {
                    hudState = .hidden
                    pendingImportURL = urlString
                    pendingImportContent = preflight.content
                    pendingOverwriteName = preflight.name
                    showOverwriteConfirm = true
                    return
                }

                // No conflict — import directly
                let skill = try await SkillStore.shared.commitGitHubImport(urlString: urlString, content: preflight.content)
                hudState = .success(skill.name)
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if case .success = hudState { hudState = .hidden }
            } catch {
                hudState = .error(error.localizedDescription)
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if case .error = hudState { hudState = .hidden }
            }
        }
    }

    func confirmOverwrite() {
        hudState = .importing
        Task {
            do {
                let skill = try await SkillStore.shared.commitGitHubImport(urlString: pendingImportURL, content: pendingImportContent)
                hudState = .success(skill.name)
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if case .success = hudState { hudState = .hidden }
            } catch {
                hudState = .error(error.localizedDescription)
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if case .error = hudState { hudState = .hidden }
            }
        }
    }
}

// MARK: - WKWebView Wrapper

/// Tracks the web view's URL (GitHub is a single-page app that uses pushState).
private final class SkillBrowserWebViewDelegate: NSObject {
    let coordinator: SkillBrowserCoordinator
    private var urlObservation: NSKeyValueObservation?

    init(coordinator: SkillBrowserCoordinator) {
        self.coordinator = coordinator
    }

    func observe(_ webView: WKWebView) {
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor in
                self?.coordinator.updateURL(wv.url)
            }
        }
    }
}

#if os(iOS)
private struct SkillBrowserWebView: UIViewRepresentable {
    let coordinator: SkillBrowserCoordinator

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Use mobile UA so GitHub serves mobile-friendly pages with standard URL routing
        config.applicationNameForUserAgent = "MinisApp Mobile Safari"
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        webView.allowsBackForwardNavigationGestures = true
        // KVO to track URL changes (GitHub SPA uses pushState)
        context.coordinator.observe(webView)
        if let url = URL(string: "https://github.com/OpenMinis/MinisSkills") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    func makeCoordinator() -> SkillBrowserWebViewDelegate {
        SkillBrowserWebViewDelegate(coordinator: coordinator)
    }
}
#else
/// The Mac's web view: Safari's desktop pages, the same URL tracking.
private struct SkillBrowserWebView: NSViewRepresentable {
    let coordinator: SkillBrowserCoordinator

    func makeNSView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.allowsBackForwardNavigationGestures = true
        context.coordinator.observe(webView)
        if let url = URL(string: "https://github.com/OpenMinis/MinisSkills") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {}

    func makeCoordinator() -> SkillBrowserWebViewDelegate {
        SkillBrowserWebViewDelegate(coordinator: coordinator)
    }
}
#endif

#if os(iOS)
// MARK: - File Activity Item Source

/// Vends a local file (e.g. an exported skill `.zip`) to the share sheet with
/// its concrete file URL **and** UTI declared up front.
///
/// Passing a bare `URL` to `UIActivityViewController` makes "Save to Files" on
/// iPad try to fetch the file through a file-provider domain — which fails for
/// an app-`tmp/` URL (`error fetching file provider domain … (null)`), and the
/// archive UTI isn't handled by the pasteboard fallback (`CopyToPasteboard:
/// Not handling archive UTI`), so the picker saved an empty file. Declaring the
/// item as a file with `dataTypeIdentifierForActivityType` = the file's UTI
/// (`public.zip`) lets the document picker copy the real bytes to the chosen
/// destination. [T-ios-ipad-skill-export-file-empty-save]
private final class FileActivityItemSource: NSObject, UIActivityItemSource {
    private let fileURL: URL
    private let typeIdentifier: String

    init(fileURL: URL) {
        self.fileURL = fileURL
        // Resolve a concrete UTI from the extension; fall back to public.zip
        // (skill exports are always zip archives) then public.data.
        let ext = fileURL.pathExtension
        let resolved = UTType(filenameExtension: ext)
            ?? (ext.lowercased() == "skill" ? UTType.zip : nil)
            ?? UTType.zip
        self.typeIdentifier = resolved.identifier
        super.init()
    }

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any {
        fileURL
    }

    func activityViewController(_ controller: UIActivityViewController,
                                itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        fileURL
    }

    func activityViewController(_ controller: UIActivityViewController,
                                dataTypeIdentifierForActivityType activityType: UIActivity.ActivityType?) -> String {
        typeIdentifier
    }

    func activityViewController(_ controller: UIActivityViewController,
                                subjectForActivityType activityType: UIActivity.ActivityType?) -> String {
        fileURL.lastPathComponent
    }
}

// MARK: - Activity View (UIActivityViewController wrapper)

private struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]
    var onDismiss: (() -> Void)?

    func makeUIViewController(context: Context) -> UIActivityViewController {
        // Wrap file URLs in a FileActivityItemSource so "Save to Files" gets a
        // declared UTI and copies the real bytes (fixes empty saves on iPad).
        let items: [Any] = activityItems.map { item in
            if let url = item as? URL, url.isFileURL {
                return FileActivityItemSource(fileURL: url)
            }
            return item
        }
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            onDismiss?()
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#else
/// The Mac's share sheet for an exported skill: the file, the system share
/// menu and Show in Finder; Done closes it.
private struct ActivityView: View {
    let activityItems: [Any]
    var onDismiss: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let url = activityItems.compactMap { $0 as? URL }.first
        VStack(alignment: .leading, spacing: 12) {
            if let url { Label(url.lastPathComponent, systemImage: "doc.zipper").font(.headline) }
            HStack {
                if let url {
                    ShareLink(item: url)
                    Button(String(localized: "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
                Spacer()
                Button(String(localized: "Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 380)
        .onDisappear { onDismiss?() }
    }
}
#endif
