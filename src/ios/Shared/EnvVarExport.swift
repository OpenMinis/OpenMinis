import Foundation

// [OpenMinis/OpenMinis#548] Environment variable export, per
// src/shared/envvars/import-spec.md §8 (and §2 for the base64 prefix).
//
// Pure text building: no UI, no store, no file I/O. The caller reads the
// values from EnvVarStore (Keychain) and hands the text straight to the
// system save panel or the clipboard - it is never written into the app
// container, where the agent's shell could read it. There is no CLI export
// and never will be (minis-config output goes into the model context).
//
// MinisTests/Standalone/EnvVarExportTests.swift compiles this file on its own
// against src/shared/envvars/export-cases.json.

enum EnvVarExport {
    /// §8. `.base64` is the default.
    enum ExportMode: String, CaseIterable, Identifiable {
        case template, base64, plain
        static let `default`: ExportMode = .base64
        var id: String { rawValue }

        /// Template is the only mode that carries no secrets (no confirmation).
        var carriesValues: Bool { self != .template }

        /// The `values=` field of the header line.
        var headerValue: String {
            switch self {
            case .template: return "none"
            case .base64: return "base64"
            case .plain: return "plain"
            }
        }
    }

    struct Entry: Equatable {
        var key: String
        var value: String
        var note: String

        init(key: String, value: String, note: String = "") {
            self.key = key
            self.value = value
            self.note = note
        }
    }

    static let base64Prefix = "base64:"

    /// The whole file: the header first, then for each entry an optional
    /// `# <note>` line and its `KEY=...` line; lines joined with "\n" and a
    /// single trailing newline.
    static func render(_ entries: [Entry], mode: ExportMode) -> String {
        var lines = ["# minis-env-export v1 values=\(mode.headerValue)"]
        for entry in entries {
            let note = singleLineNote(entry.note)
            if !note.isEmpty { lines.append("# \(note)") }
            lines.append("\(entry.key)=\(encodedValue(entry.value, mode: mode))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// One value as written for `mode`. §8: an empty value is always written
    /// bare (`KEY=`), in every mode - never `KEY=base64:`.
    static func encodedValue(_ value: String, mode: ExportMode) -> String {
        if value.isEmpty { return "" }
        switch mode {
        case .template:
            return ""
        case .base64:
            return base64Prefix + Data(value.utf8).base64EncodedString()
        case .plain:
            return isBareSafe(value) ? value : base64Prefix + Data(value.utf8).base64EncodedString()
        }
    }

    /// §8 bare-safe: non-empty, one line, no edge whitespace, only
    /// `A–Z a–z 0–9 _ . / : @ + = , -`, and not starting with `base64:`.
    /// (The character set already rules out whitespace and line breaks.)
    static func isBareSafe(_ value: String) -> Bool {
        guard !value.isEmpty, !value.hasPrefix(base64Prefix) else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "A"..."Z", "a"..."z", "0"..."9": return true
            case "_", ".", "/", ":", "@", "+", "=", ",", "-": return true
            default: return false
            }
        }
    }

    /// A note on one line: every run of line breaks becomes one space, and the
    /// ends are trimmed. A comment line cannot carry a line break.
    static func singleLineNote(_ note: String) -> String {
        let parts = note.components(separatedBy: CharacterSet.newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return parts.joined(separator: " ")
    }

    /// §8: disabled variables are exported like any other - enabled/disabled
    /// is a per-device preference, not part of the file - so callers pass
    /// every entry and nothing here looks at the enabled state.
    ///
    /// The entries in list order, one per key (the Keychain holds one value
    /// per key, so a second entry with the same key would only repeat it).
    static func dedupedByKey(_ entries: [Entry]) -> [Entry] {
        var seen = Set<String>()
        return entries.filter { seen.insert($0.key).inserted }
    }

    /// Suggested file name for the save panel.
    static func fileName(mode: ExportMode, date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmm"
        let suffix = mode == .template ? "-template" : ""
        return "minis-env-\(f.string(from: date))\(suffix).env"
    }
}
