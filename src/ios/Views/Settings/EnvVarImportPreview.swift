import SwiftUI

/// [OpenMinis/OpenMinis#548] The import preview of Settings › Environment
/// Variables: what a pasted text or a picked `.env` / JSON file would change,
/// row by row, before anything is written (src/shared/envvars/import-spec.md
/// §6, §7). Values stay masked (EnvVarRedactor.mask) until the eye is tapped.
/// Writing goes through `EnvVarStore.importBatch` in one call.
struct EnvVarImportPreview: View {
    let rows: [EnvVarImport.ParsedEntry]
    /// Stored values of the keys that already exist (for the conflict view).
    let existing: [String: String]
    var onDone: ([EnvVarStore.ImportResult]) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = EnvVarStore.shared
    @State private var policy: EnvVarStore.ImportPolicy = .skip
    /// Rows ticked by hand; nil = follow the defaults (and the policy for conflicts).
    @State private var picked: [Int: Bool] = [:]
    @State private var revealed: Set<Int> = []
    @State private var expanded: Set<Int> = []

    init(rows: [EnvVarImport.ParsedEntry], existing: [String: String],
         onDone: @escaping ([EnvVarStore.ImportResult]) -> Void) {
        self.rows = rows
        self.existing = existing
        self.onDone = onDone
    }

    private func selectable(_ row: EnvVarImport.ParsedEntry) -> Bool {
        switch row.status {
        case .new, .conflict: return true
        case .identical, .invalidKey, .invalidValue, .sanitized, .empty, .duplicateInFile: return false
        }
    }

    private func isChecked(_ row: EnvVarImport.ParsedEntry) -> Bool {
        guard selectable(row) else { return false }
        if let p = picked[row.id] { return p }
        return row.status == .conflict ? policy == .overwrite : row.status.checkedByDefault
    }

    private var chosen: [EnvVarImport.ParsedEntry] { rows.filter(isChecked) }
    private var newCount: Int { rows.filter { $0.status == .new }.count }
    private var conflictCount: Int { rows.filter { $0.status == .conflict }.count }
    private var invalidCount: Int { rows.filter { !selectable($0) && $0.status != .identical }.count }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    let n = rows.count, x = newCount, y = conflictCount, z = invalidCount
                    Text(AppLocalized("\(n) entries: \(x) new, \(y) conflicts, \(z) invalid", comment: "Env var import summary"))
                        .font(.subheadline)
                    if conflictCount > 0 {
                        Picker(AppLocalized("Existing Variables", comment: "Env var import conflict policy"), selection: $policy) {
                            Text(AppLocalized("Skip", comment: "Env var import conflict policy")).tag(EnvVarStore.ImportPolicy.skip)
                            Text(AppLocalized("Overwrite", comment: "Env var import conflict policy")).tag(EnvVarStore.ImportPolicy.overwrite)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: policy) { _ in
                            // The global switch resets per-row choices of conflicts.
                            for r in rows where r.status == .conflict { picked[r.id] = nil }
                        }
                    }
                } footer: {
                    if conflictCount > 0 {
                        Text(AppLocalized("Overwriting keeps each variable's note and its on/off switch.", comment: "Env var import footer"))
                    }
                }
                Section {
                    ForEach(rows) { row in rowView(row) }
                }
            }
            .navigationTitle(AppLocalized("Import Variables", comment: "Env var import title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalized("Cancel")) { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                let n = chosen.count
                Button {
                    // Rows reach importBatch only when ticked, so a ticked
                    // conflict is an overwrite even with the policy on Skip.
                    let results = store.importBatch(chosen, policy: .overwrite)
                    onDone(results)
                    dismiss()
                } label: {
                    Text(AppLocalized("Import \(n) Variable(s)", comment: "Env var import button"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(n == 0 || store.waitingForProtectedData)
                .padding()
                .background(.bar)
            }
        }
        // Mac: a sheet is only as tall as its content's ideal size, and a List
        // has none, so the rows collapsed to nothing above the Import button.
        // iOS: unchanged.
        .settingsSheetForm()
    }

    @ViewBuilder private func rowView(_ row: EnvVarImport.ParsedEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                Button {
                    picked[row.id] = !isChecked(row)
                } label: {
                    Image(systemName: isChecked(row) ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selectable(row) ? Color.accentColor : Color.secondary.opacity(0.4))
                }
                .buttonStyle(.plain)
                .disabled(!selectable(row))
                .accessibilityLabel(isChecked(row) ? AppLocalized("Selected") : AppLocalized("Not selected"))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(row.key).font(.system(.body, design: .monospaced)).lineLimit(1)
                        badge(row.status)
                    }
                    HStack(spacing: 6) {
                        Text(display(row.value, id: row.id))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(revealed.contains(row.id) ? 4 : 1)
                        if !row.value.isEmpty {
                            Button {
                                if revealed.contains(row.id) { revealed.remove(row.id) } else { revealed.insert(row.id) }
                            } label: {
                                Image(systemName: revealed.contains(row.id) ? "eye.slash" : "eye").font(.caption)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    if let note = row.note, !note.isEmpty {
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }
                    if row.warnings.contains(.noExpansion) {
                        Text(AppLocalized("${…} is kept as written, not expanded.", comment: "Env var import warning"))
                            .font(.caption2).foregroundStyle(.orange)
                    }
                    if row.warnings.contains(.coerced) {
                        Text(AppLocalized("Converted from a number or true/false.", comment: "Env var import warning"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if row.status == .conflict {
                    Button {
                        if expanded.contains(row.id) { expanded.remove(row.id) } else { expanded.insert(row.id) }
                    } label: {
                        Image(systemName: expanded.contains(row.id) ? "chevron.up" : "chevron.down").font(.footnote)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(AppLocalized("Compare", comment: "Env var import conflict"))
                }
            }
            if row.status == .conflict, expanded.contains(row.id) {
                HStack(spacing: 6) {
                    Text(display(existing[row.key] ?? "", id: row.id))
                    Image(systemName: "arrow.right")
                    Text(display(row.value, id: row.id))
                }
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.leading, 34)
            }
        }
        .padding(.vertical, 2)
        .opacity(selectable(row) || row.status == .identical ? 1 : 0.6)
    }

    private func display(_ value: String, id: Int) -> String {
        revealed.contains(id) ? value : EnvVarRedactor.mask(value)
    }

    @ViewBuilder private func badge(_ status: EnvVarImport.Status) -> some View {
        let (text, color): (String, Color) = {
            switch status {
            case .new: return (AppLocalized("New", comment: "Env var import status"), .green)
            case .conflict: return (AppLocalized("Exists", comment: "Env var import status"), .orange)
            case .identical: return (AppLocalized("Same", comment: "Env var import status"), .secondary)
            case .invalidKey: return (AppLocalized("Invalid name", comment: "Env var import status"), .red)
            case .invalidValue: return (AppLocalized("Invalid value", comment: "Env var import status"), .red)
            case .sanitized: return (AppLocalized("Minis does not support multi-line values", comment: "Env var import status"), .red)
            case .empty: return (AppLocalized("Empty value", comment: "Env var import status"), .secondary)
            case .duplicateInFile: return (AppLocalized("Repeated below", comment: "Env var import status"), .secondary)
            }
        }()
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
            .lineLimit(1)
    }
}
