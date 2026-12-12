import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

struct EnvironmentVariablesView: View {
    @StateObject private var store = EnvVarStore.shared
    @StateObject private var privacy = EnvVarPrivacyStore.shared
    @ObservedObject private var deepLink = DeepLinkCoordinator.shared
    @State private var searchText = ""
    @State private var showingAddSheet = false
    @State private var editingEntry: EnvVarEntry?
    @State private var revealedKeys: Set<String> = []
    @State private var copiedId: String?
    @State private var prefillKey = ""
    @State private var prefillValue = ""
    @State private var prefillNote = ""
    /// [T-envvar-disable] A `create_key` deep link for a name that already
    /// exists opens that variable's editor; these carry the link's value (if
    /// any) and whether to call out its "Enabled" switch (it is off).
    @State private var deepLinkValue: String?
    @State private var highlightEnabledFor: String?
    /// [OpenMinis/OpenMinis#548] Import: the parsed rows shown in the preview,
    /// the file picker, and the message after a failed parse or an import.
    @State private var importPreview: ImportPreviewData?
    @State private var showingImportFile = false
    @State private var importMessage: String?
    /// [OpenMinis/OpenMinis#548] Export sheet (import-spec §8).
    @State private var showingExport = false

    private var filteredEntries: [EnvVarEntry] {
        if searchText.isEmpty {
            return store.entries
        }
        return store.entries.filter { $0.key.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        SettingsList {
            Section {
                Toggle("Privacy Mode", isOn: $privacy.enabled)
            } footer: {
                Text("When enabled, any environment variable value that appears in shell-execute output is replaced with a masked form (e.g. `sk-1********ajhks`) before reaching the model. Values shorter than 8 characters become all `*`. The user-visible output in chat is unchanged.")
            }

            // [FIX-261019-19] Not "no variables": the list was not readable yet.
            if store.waitingForProtectedData {
                ProtectedDataWaitingNotice()
            } else if store.entries.isEmpty {
                Section {
                    VStack(spacing: 8) {
                        Image(systemName: "terminal")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("No Environment Variables")
                            .font(.headline)
                        Text("Add variables like API keys or tokens that will be available in the shell environment.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                }
            } else {
                ForEach(filteredEntries) { entry in
                    envVarRow(entry)
                }
                .onDelete(perform: deleteEntries)
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $searchText, prompt: "Filter by name")
        .navigationTitle("Environment Variables")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingAddSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(store.waitingForProtectedData)
            }
            // [OpenMinis/OpenMinis#548] Import from the clipboard or a file
            // (.env or JSON); both open the preview, nothing is written first.
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        startImport(text: Pasteboard.string ?? "", fileName: nil)
                    } label: {
                        Label(AppLocalized("Paste", comment: "Env var import source"), systemImage: "doc.on.clipboard")
                    }
                    Button {
                        showingImportFile = true
                    } label: {
                        Label(AppLocalized("Choose File…", comment: "Env var import source"), systemImage: "doc")
                    }
                } label: {
                    Label(AppLocalized("Import", comment: "Env var import menu"), systemImage: "square.and.arrow.down")
                }
                .disabled(store.waitingForProtectedData)
            }
            // [OpenMinis/OpenMinis#548] Export: template / base64 / plain,
            // to the save panel or the clipboard (EnvVarExportSheet).
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingExport = true
                } label: {
                    Label(AppLocalized("Export", comment: "Env var export button"), systemImage: "square.and.arrow.up")
                }
                .disabled(store.waitingForProtectedData || store.entries.isEmpty)
            }
        }
        .fileImporter(isPresented: $showingImportFile, allowedContentTypes: [.json, .plainText, .data]) { result in
            switch result {
            case .success(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url) else {
                    importMessage = AppLocalized("Failed to read file.")
                    return
                }
                startImport(data: data, fileName: url.lastPathComponent)
            case .failure(let error):
                importMessage = error.localizedDescription
            }
        }
        .showingHiddenFilesInFileDialogs()
        .sheet(item: $importPreview) { preview in
            EnvVarImportPreview(rows: preview.rows, existing: preview.existing) { results in
                importMessage = Self.summary(results)
            }
        }
        .alert(AppLocalized("Import Variables", comment: "Env var import title"),
               isPresented: Binding(get: { importMessage != nil }, set: { if !$0 { importMessage = nil } })) {
            Button("OK") { importMessage = nil }
        } message: {
            Text(importMessage ?? "")
        }
        .sheet(isPresented: $showingExport) {
            EnvVarExportSheet(entries: store.entries)
        }
        .sheet(isPresented: $showingAddSheet) {
            EnvVarFormSheet(mode: .add, initialKey: prefillKey, initialValue: prefillValue, initialNote: prefillNote) { key, value, note, _ in
                store.add(key: key, value: value, note: note)
            }
            .onDisappear {
                prefillKey = ""
                prefillValue = ""
                prefillNote = ""
            }
        }
        .onAppear {
            if let pending = deepLink.pendingEnvVarCreate {
                let normalizedKey = pending.key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                deepLink.pendingEnvVarCreate = nil
                if let existing = store.entries.first(where: { $0.key == normalizedKey }) {
                    // [T-envvar-disable] Open the existing variable's editor
                    // instead of writing to it: the user sees (and decides
                    // about) its current value and its Enabled switch. Saving
                    // never turns a disabled variable back on by itself.
                    deepLinkValue = pending.value.isEmpty ? nil : pending.value
                    highlightEnabledFor = store.isEnabled(id: existing.id) ? nil : existing.id
                    editingEntry = existing
                } else {
                    prefillKey = pending.key
                    prefillValue = pending.value
                    prefillNote = pending.note
                    showingAddSheet = true
                }
            }
        }
        .sheet(item: $editingEntry) { entry in
            EnvVarFormSheet(
                mode: .edit,
                initialKey: entry.key,
                initialValue: deepLinkValue ?? store.value(forKey: entry.key) ?? "",
                initialNote: entry.note,
                initialEnabled: store.isEnabled(id: entry.id),
                highlightEnabled: highlightEnabledFor == entry.id,
                onSave: { key, value, note, enabled in
                    store.update(id: entry.id, key: key, value: value, note: note)
                    if let enabled { store.setEnabled(id: entry.id, enabled) }
                },
                onDelete: {
                    store.delete(id: entry.id)
                }
            )
            .onDisappear {
                deepLinkValue = nil
                highlightEnabledFor = nil
            }
        }
    }

    @ViewBuilder
    private func envVarRow(_ entry: EnvVarEntry) -> some View {
        let isRevealed = revealedKeys.contains(entry.id)
        let currentValue = store.value(forKey: entry.key) ?? ""
        // [T-envvar-disable]
        let isEnabled = store.isEnabled(id: entry.id)
        let isDuplicate = store.duplicateKeys.contains(entry.key)

        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.key)
                        .font(.system(.body, design: .monospaced))
                        .fontWeight(.medium)
                        .foregroundStyle(isEnabled ? .primary : .secondary)
                    if !isEnabled {
                        // Own key, not the shared "Disabled": zh-Hans reads 已禁用
                        // here (matching Android), while other screens keep 已停用.
                        EnvVarBadge(text: AppLocalized("Disabled (environment variable)"), color: .secondary)
                    }
                    if isDuplicate {
                        EnvVarBadge(text: AppLocalized("Duplicate name"), color: .orange)
                    }
                }
                Text(isRevealed ? currentValue : String(repeating: "\u{2022}", count: min(currentValue.count, 20)))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    // [T-shortcut-envvar] Shortcut-stored values can be long,
                    // multi-line text; keep the row compact when revealed.
                    .lineLimit(6)
                if !entry.note.isEmpty {
                    Text(entry.note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()

            HStack(spacing: 10) {
                Button {
                    if isRevealed {
                        revealedKeys.remove(entry.id)
                    } else {
                        revealedKeys.insert(entry.id)
                    }
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                Button {
                    Pasteboard.string = "\(entry.key)=\(currentValue)"
                    withAnimation { copiedId = entry.id }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        withAnimation { if copiedId == entry.id { copiedId = nil } }
                    }
                } label: {
                    Image(systemName: copiedId == entry.id ? "checkmark" : "doc.on.clipboard")
                        .font(.system(size: 13))
                        .foregroundStyle(copiedId == entry.id ? .green : .secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .opacity(isEnabled ? 1 : 0.6)
        .contentShape(Rectangle())
        .onTapGesture {
            editingEntry = entry
        }
        // [T-envvar-disable] Swiping left shows Delete and, beside it,
        // Disable / Enable. Declaring swipeActions replaces the implicit
        // onDelete swipe, so Delete is listed here (first = full swipe, as
        // before).
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                store.delete(id: entry.id)
            } label: {
                Label(AppLocalized("Delete"), systemImage: "trash")
            }
            Button {
                store.setEnabled(id: entry.id, !isEnabled)
            } label: {
                Label(isEnabled ? AppLocalized("Disable") : AppLocalized("Enable"),
                      systemImage: isEnabled ? "pause.circle" : "play.circle")
            }
            .tint(isEnabled ? .gray : .green)
        }
    }

    private func deleteEntries(at offsets: IndexSet) {
        let entriesToDelete = offsets.map { filteredEntries[$0] }
        for entry in entriesToDelete {
            store.delete(id: entry.id)
        }
    }
}

// MARK: - Form Sheet

private struct EnvVarFormSheet: View {
    enum Mode { case add, edit }

    let mode: Mode
    var initialKey: String = ""
    var initialValue: String = ""
    var initialNote: String = ""
    /// [T-envvar-disable] nil in add mode (a new variable starts enabled).
    var initialEnabled: Bool? = nil
    /// Call out the switch (a deep link landed on a disabled variable).
    var highlightEnabled: Bool = false
    /// key, value, note, enabled (nil in add mode).
    let onSave: (String, String, String, Bool?) -> Void
    var onDelete: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var value = ""
    @State private var note = ""
    @State private var enabled = true
    @State private var showingDeleteConfirm = false
    /// [FEAT-261029-01] Value typed into a password field; see the Value section.
    @State private var valueHidden = true
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case key, value, note }

    private var isValid: Bool {
        EnvVarStore.isValidKey(key)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("NAME", text: Binding(
                        get: { key },
                        set: { key = $0.uppercased() }
                    ))
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .key)
                    .submitLabel(.next)
                    .onSubmit { focusedField = .value }
                } header: {
                    Text("Name")
                } footer: {
                    if !key.isEmpty && !isValid {
                        Text("Must start with a letter and contain only letters, digits, and underscores.")
                            .foregroundStyle(.red)
                    }
                }

                Section("Value") {
                    if EnvVarStore.isShortcutKey(key) {
                        // [T-shortcut-envvar] Shortcut-stored text (an SMS, a
                        // note) can span lines; a single-line field would
                        // flatten it on save.
                        TextField("Value", text: $value, axis: .vertical)
                            .lineLimit(1...8)
                            .monospacedInput(value)
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .value)
                    } else {
                        // [FEAT-261029-01] The value can be typed into a
                        // password field so a secret is not shown on screen
                        // (screen sharing, someone looking over a shoulder).
                        // Always starts hidden, adding and editing alike; the
                        // eye shows it as plain text for reading and typing.
                        HStack {
                            Group {
                                if valueHidden {
                                    SecureField("Value", text: $value)
                                } else {
                                    TextField("Value", text: $value)
                                }
                            }
                            .monospacedInput(value)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .focused($focusedField, equals: .value)
                            .submitLabel(.next)
                            .onSubmit { focusedField = .note }

                            Button {
                                // Swapping the field drops focus; give it back
                                // so the keyboard stays up while typing.
                                let wasFocused = focusedField == .value
                                valueHidden.toggle()
                                if wasFocused {
                                    DispatchQueue.main.async { focusedField = .value }
                                }
                            } label: {
                                Image(systemName: valueHidden ? "eye" : "eye.slash")
                                    .font(.system(size: 14))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(valueHidden ? AppLocalized("Show Value") : AppLocalized("Hide Value"))
                        }
                    }
                }

                Section("Note") {
                    ZStack(alignment: .topLeading) {
                        if note.isEmpty {
                            Text("Describe what this variable is for (optional)")
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 8)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $note)
                            .frame(minHeight: 80)
                            .focused($focusedField, equals: .note)
                            .scrollContentBackground(.hidden)
                    }
                }

                if mode == .edit, initialEnabled != nil {
                    Section {
                        Toggle(AppLocalized("Enabled"), isOn: $enabled)
                            .listRowBackground(highlightEnabled && !enabled
                                               ? Color.orange.opacity(0.18) : nil)
                    }
                }

                if mode == .edit, onDelete != nil {
                    Section {
                        Button(role: .destructive) {
                            showingDeleteConfirm = true
                        } label: {
                            Label {
                                Text("Delete Variable")
                            } icon: {
                                Image(systemName: "trash.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.white)
                                    .frame(width: 21, height: 21)
                                    .background(.red, in: Circle())
                            }
                        }
                    }
                }
            }
            .navigationTitle(mode == .add ? "Add Variable" : "Edit Variable")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(mode == .add ? "Add" : "Save") {
                        onSave(key, value, note.trimmingCharacters(in: .whitespacesAndNewlines),
                               initialEnabled == nil ? nil : enabled)
                        dismiss()
                    }
                    .disabled(!isValid)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .alert(
            AppLocalized("Delete this variable?"),
            isPresented: $showingDeleteConfirm
        ) {
            Button(AppLocalized("Delete"), role: .destructive) {
                onDelete?()
                dismiss()
            }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        }
        .onAppear {
            key = initialKey
            value = initialValue
            note = initialNote
            enabled = initialEnabled ?? true
        }
        // Use .task instead of onAppear+DispatchQueue: the wait is cancellable
        // (sheet dismissed mid-animation cancels cleanly) and we can resign any
        // existing first responder in the parent view tree first — otherwise
        // the chat input / iSH terminal can keep firstResponder and iOS
        // suppresses the sheet's keyboard intermittently.
        .task {
            // Resign any first responder owned by the presenting view tree so
            // UIKit doesn't hand the keyboard back to it when the sheet's
            // TextField asks for focus.
            #if os(macOS)
            NSApp.keyWindow?.makeFirstResponder(nil)
            #else
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder),
                to: nil, from: nil, for: nil
            )
            #endif
            // Wait for the sheet's present/detent animation to settle before
            // requesting focus. 0.45s covers both .medium and .large detents
            // on slower devices; if the sheet is dismissed sooner, .task is
            // cancelled and focus is never set.
            try? await Task.sleep(nanoseconds: 450_000_000)
            if mode == .add {
                focusedField = .key
            }
        }
    }
}

/// [T-envvar-disable] Small capsule tag on a variable row.
private struct EnvVarBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(color.opacity(0.15), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}


// MARK: - Import [OpenMinis/OpenMinis#548]

/// The rows of one import and the stored values of the keys they share with
/// the list (read once, for the preview's conflict view).
struct ImportPreviewData: Identifiable {
    let id = UUID()
    let rows: [EnvVarImport.ParsedEntry]
    let existing: [String: String]
}

extension View {
    /// A file named `.env` is a dot file, which the Mac's open panel hides
    /// unless the user knows ⌘⇧. — so the import picker lists hidden files.
    fileprivate func showingHiddenFilesInFileDialogs() -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            return AnyView(fileDialogBrowserOptions(.includeHiddenFiles))
        }
        return AnyView(self)
    }
}

extension EnvironmentVariablesView {
    fileprivate func startImport(text: String, fileName: String?) {
        startImport(data: Data(text.utf8), fileName: fileName)
    }

    fileprivate func startImport(data: Data, fileName: String?) {
        // Stored values of every current key: needed to tell conflict from identical.
        var existing: [String: String] = [:]
        for entry in store.entries {
            existing[entry.key] = EnvVarStore.loadValueSync(forKey: entry.key) ?? ""
        }
        do {
            let rows = try EnvVarImport.parse(data, fileName: fileName, existing: existing)
            guard !rows.isEmpty else {
                importMessage = AppLocalized("No variables found. Use one KEY=VALUE per line, or a JSON object.", comment: "Env var import error")
                return
            }
            let shared = Set(rows.map(\.key))
            importPreview = ImportPreviewData(rows: rows, existing: existing.filter { shared.contains($0.key) })
        } catch let error as EnvVarImport.FileError {
            importMessage = Self.message(error)
        } catch {
            importMessage = error.localizedDescription
        }
    }

    fileprivate static func message(_ error: EnvVarImport.FileError) -> String {
        switch error {
        case .tooLarge: return AppLocalized("The file is larger than 1 MB.", comment: "Env var import error")
        case .tooManyEntries: return AppLocalized("The file has more than 500 variables.", comment: "Env var import error")
        case .notText: return AppLocalized("The file is not UTF-8 text.", comment: "Env var import error")
        case .invalidJSON: return AppLocalized("The JSON could not be read.", comment: "Env var import error")
        case .topLevelNotObject: return AppLocalized("The JSON must be an object of names and values.", comment: "Env var import error")
        }
    }

    fileprivate static func summary(_ results: [EnvVarStore.ImportResult]) -> String {
        let added = results.filter { $0.outcome == .added }.count
        let overwritten = results.filter { $0.outcome == .overwritten }.count
        let failed = results.compactMap { r -> String? in
            if case .failed(let why) = r.outcome { return "\(r.key): \(why)" }
            return nil
        }
        var text = AppLocalized("Added \(added), overwritten \(overwritten).", comment: "Env var import result")
        if !failed.isEmpty { text += "\n" + failed.joined(separator: "\n") }
        return text
    }
}

// MARK: - Export [OpenMinis/OpenMinis#548]

/// The export sheet (import-spec §8): pick template / base64 (default) /
/// plain, see how many variables go out, then save to a file through the
/// system save panel or copy to the clipboard (this device only, cleared
/// after 2 minutes). base64 and plain both carry usable secrets - base64 is an
/// encoding, not encryption - so both ask once more, naming the count; the
/// template carries none and does not ask. The text lives in memory only: it
/// is never written into the app container.
private struct EnvVarExportSheet: View {
    let entries: [EnvVarEntry]
    @Environment(\.dismiss) private var dismiss
    @State private var mode: EnvVarExport.ExportMode = .default
    @State private var pending: Destination?
    @State private var document: EnvVarExportDocument?
    @State private var showingSavePanel = false
    @State private var resultMessage: String?

    private enum Destination { case file, clipboard }

    /// One row per key, in list order (the Keychain holds one value per key).
    private var keyed: [EnvVarEntry] {
        var seen = Set<String>()
        return entries.filter { seen.insert($0.key).inserted }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(AppLocalized("Format", comment: "Env var export mode picker"), selection: $mode) {
                        Text(AppLocalized("Template", comment: "Env var export mode")).tag(EnvVarExport.ExportMode.template)
                        Text(AppLocalized("base64 (Default)", comment: "Env var export mode")).tag(EnvVarExport.ExportMode.base64)
                        Text(AppLocalized("Plain Text", comment: "Env var export mode")).tag(EnvVarExport.ExportMode.plain)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } footer: {
                    Text(modeFooter)
                }
                Section {
                    Text(AppLocalized("\(keyed.count) variables will be exported.", comment: "Env var export count"))
                    Button {
                        request(.file)
                    } label: {
                        Label(AppLocalized("Save to File…", comment: "Env var export destination"), systemImage: "square.and.arrow.down.on.square")
                    }
                    Button {
                        request(.clipboard)
                    } label: {
                        Label(AppLocalized("Copy to Clipboard", comment: "Env var export destination"), systemImage: "doc.on.doc")
                    }
                } footer: {
                    Text(AppLocalized("The clipboard copy stays on this device and is cleared after 2 minutes.", comment: "Env var export clipboard note"))
                }
            }
            .navigationTitle(AppLocalized("Export Variables", comment: "Env var export title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalized("Cancel")) { dismiss() }
                }
            }
            .alert(AppLocalized("Export Usable Secrets?", comment: "Env var export confirmation title"),
                   isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
                Button(AppLocalized("Cancel"), role: .cancel) { pending = nil }
                Button(AppLocalized("Export", comment: "Env var export button")) {
                    let destination = pending
                    pending = nil
                    if let destination { perform(destination) }
                }
            } message: {
                Text(AppLocalized("The file contains \(keyed.count) usable secrets. base64 is only an encoding, not encryption: anyone can decode it.", comment: "Env var export confirmation"))
            }
            .alert(AppLocalized("Export Variables", comment: "Env var export title"),
                   isPresented: Binding(get: { resultMessage != nil }, set: { if !$0 { resultMessage = nil } })) {
                Button("OK") { resultMessage = nil }
            } message: {
                Text(resultMessage ?? "")
            }
            .fileExporter(isPresented: $showingSavePanel, document: document,
                          contentType: EnvVarExportDocument.envType,
                          defaultFilename: EnvVarExport.fileName(mode: mode)) { result in
                document = nil   // drop the text as soon as the panel is done
                switch result {
                case .success:
                    resultMessage = AppLocalized("Exported \(keyed.count) variables.", comment: "Env var export result")
                case .failure(let error):
                    resultMessage = error.localizedDescription
                }
            }
        }
    }

    private var modeFooter: String {
        switch mode {
        case .template:
            return AppLocalized("Names and notes only, no values. Nothing secret leaves the device.", comment: "Env var export mode footer")
        case .base64:
            return AppLocalized("Every value base64-encoded, so line breaks and spaces survive a move to another Minis. Encoded, not encrypted.", comment: "Env var export mode footer")
        case .plain:
            return AppLocalized("Simple values as plain text for docker, dotenv or source; values with spaces, line breaks or symbols stay base64-encoded.", comment: "Env var export mode footer")
        }
    }

    /// base64 and plain ask first; the template goes straight out.
    private func request(_ destination: Destination) {
        if mode.carriesValues {
            pending = destination
        } else {
            perform(destination)
        }
    }

    private func perform(_ destination: Destination) {
        let text = EnvVarExport.render(exportEntries(), mode: mode)
        switch destination {
        case .file:
            document = EnvVarExportDocument(text: text)
            showingSavePanel = true
        case .clipboard:
            EnvVarExportClipboard.copy(text)
            resultMessage = AppLocalized("Copied \(keyed.count) variables. The clipboard clears in 2 minutes.", comment: "Env var export result")
        }
    }

    /// Values straight from the Keychain, read at the moment of export; the
    /// template reads none.
    private func exportEntries() -> [EnvVarExport.Entry] {
        keyed.map { entry in
            let value = mode.carriesValues ? (EnvVarStore.loadValueSync(forKey: entry.key) ?? "") : ""
            return EnvVarExport.Entry(key: entry.key, value: value, note: entry.note)
        }
    }
}

/// The export text for the system save panel. In memory only: SwiftUI writes
/// it to the place the user picks, never into the app container.
private struct EnvVarExportDocument: FileDocument {
    static let envType = UTType(filenameExtension: "env", conformingTo: .plainText) ?? .plainText
    static var readableContentTypes: [UTType] { [envType, .plainText] }
    static var writableContentTypes: [UTType] { [envType, .plainText] }

    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnsupportedScheme)   // export only
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

/// The clipboard destination: this device only (no Universal Clipboard) and
/// cleared after 2 minutes, unless something else was copied meanwhile.
enum EnvVarExportClipboard {
    static let lifetime: TimeInterval = 120

    static func copy(_ text: String) {
        #if os(iOS)
        let pasteboard = UIPasteboard.general
        // iOS 10+: local only, and the system drops it at the expiry date.
        pasteboard.setItems([[UTType.utf8PlainText.identifier: text]],
                            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(lifetime)])
        let stamp = pasteboard.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime) {
            // Belt and braces for a pasteboard that ignored the expiry.
            if UIPasteboard.general.changeCount == stamp { UIPasteboard.general.items = [] }
        }
        #else
        // macOS has no expiry: mark the copy concealed and transient
        // (nspasteboard.org) so clipboard managers skip it, and clear it after
        // the lifetime if it is still ours.
        let pasteboard = NSPasteboard.general
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, concealed, transient], owner: nil)
        pasteboard.setString(text, forType: .string)
        pasteboard.setString("", forType: concealed)
        pasteboard.setString("", forType: transient)
        let stamp = pasteboard.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime) {
            if NSPasteboard.general.changeCount == stamp { NSPasteboard.general.clearContents() }
        }
        #endif
    }
}
