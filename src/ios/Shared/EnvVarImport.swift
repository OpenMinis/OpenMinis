import Foundation

// BEGIN EnvVarImport
/// [OpenMinis/OpenMinis#548] Parser for importing environment variables from a
/// `.env` file or a JSON object. The rules are the shared contract in
/// src/shared/envvars/import-spec.md (§2 base64, §3 .env, §4 JSON, §5 limits,
/// §6 statuses); src/shared/envvars/dotenv-cases.json holds the vectors every
/// platform tests against (MinisTests/Standalone/EnvVarImportTests.swift).
///
/// Pure Foundation and self-contained (no store, no UI), so the standalone
/// test can compile this file on its own. The store-dependent statuses
/// (`conflict`, `identical`) come from the `existing` lookup passed in.
enum EnvVarImport {
    enum Format { case env, json }

    enum Status: String {
        case new, conflict, identical
        case invalidKey = "invalid_key"
        case invalidValue = "invalid_value"
        case sanitized, empty
        case duplicateInFile = "duplicate_in_file"

        /// Rows that can never be ticked in the preview.
        var isBlocked: Bool { self == .invalidKey || self == .invalidValue }
        /// Ticked by default (conflicts follow the conflict policy).
        var checkedByDefault: Bool { self == .new }
    }

    enum Warning: String { case noExpansion = "no_expansion", coerced }

    enum FileError: String, Error {
        case tooLarge = "too_large"
        case tooManyEntries = "too_many_entries"
        case notText = "not_text"
        case invalidJSON = "invalid_json"
        case topLevelNotObject = "top_level_not_object"
    }

    struct ParsedEntry: Identifiable, Equatable {
        let id: Int              // position in the file
        let key: String          // uppercased when valid; as written otherwise
        let value: String        // decoded
        var status: Status
        var warnings: [Warning]
        var note: String? = nil  // the file carries no notes in v1
    }

    static let maxBytes = 1 << 20
    static let maxEntries = 500
    static let maxKeyLength = 255

    /// `^[A-Za-z][A-Za-z0-9_]*$`, the same rule as `EnvVarStore.keyRegex`.
    static func isValidKey(_ key: String) -> Bool {
        guard let first = key.unicodeScalars.first, key.count <= maxKeyLength,
              first.isASCII, CharacterSet.letters.contains(first) else { return false }
        return key.unicodeScalars.allSatisfy { $0.isASCII && ($0 == "_" || CharacterSet.alphanumerics.contains($0)) }
    }

    /// What the store keeps of a value (mirrors `EnvVarStore.sanitizeValue`; change both together): printable
    /// ASCII and tab. Shortcut-stored variables keep everything.
    static func storedForm(_ value: String, key: String) -> String {
        if key.hasPrefix("MINIS_SHORTCUT_OPT_") { return value }
        return String(String.UnicodeScalarView(value.unicodeScalars.filter {
            ($0.value >= 0x20 && $0.value <= 0x7E) || $0.value == 0x09
        }))
    }

    /// Detects the format from the file name, else from the first character.
    static func guessFormat(text: String, fileName: String? = nil) -> Format {
        if let ext = fileName.map({ ($0 as NSString).pathExtension.lowercased() }), ext == "json" { return .json }
        return text.first(where: { !$0.isWhitespace }) == "{" ? .json : .env
    }

    static func parse(_ data: Data, format: Format? = nil, fileName: String? = nil,
                      existing: [String: String] = [:]) throws -> [ParsedEntry] {
        guard data.count <= maxBytes else { throw FileError.tooLarge }
        guard let text = String(data: data, encoding: .utf8) else { throw FileError.notText }
        return try parse(text, format: format ?? guessFormat(text: text, fileName: fileName), existing: existing)
    }

    static func parse(_ text: String, format: Format, existing: [String: String] = [:]) throws -> [ParsedEntry] {
        guard text.utf8.count <= maxBytes else { throw FileError.tooLarge }
        var raw: [(key: String, value: String?, keyOK: Bool, coerced: Bool)] =
            format == .json ? try jsonPairs(text) : envPairs(text)
        guard raw.count <= maxEntries else { throw FileError.tooManyEntries }

        var out: [ParsedEntry] = []
        for (i, r) in raw.enumerated() {
            var warnings: [Warning] = []
            if r.coerced { warnings.append(.coerced) }
            guard r.keyOK else {
                out.append(ParsedEntry(id: i, key: r.key, value: r.value ?? "", status: .invalidKey, warnings: warnings))
                continue
            }
            let key = r.key.uppercased()
            guard let rawValue = r.value, let value = decode(rawValue) else {
                out.append(ParsedEntry(id: i, key: key, value: "", status: .invalidValue, warnings: warnings))
                continue
            }
            if value.contains("${") { warnings.append(.noExpansion) }
            let status: Status
            if value.isEmpty { status = .empty }
            else if storedForm(value, key: key) != value { status = .sanitized }
            else if let current = existing[key] { status = current == value ? .identical : .conflict }
            else { status = .new }
            out.append(ParsedEntry(id: i, key: key, value: value, status: status, warnings: warnings))
        }
        raw.removeAll()
        // §6: the last occurrence of a key wins; earlier valid ones are duplicates.
        var seen = Set<String>()
        for i in out.indices.reversed() where !out[i].status.isBlocked {
            if !seen.insert(out[i].key).inserted { out[i].status = .duplicateInFile }
        }
        return out
    }

    // MARK: §2 base64

    /// The decoded value: `base64:` values are decoded (nil on failure), others as-is.
    static func decode(_ value: String) -> String? {
        guard value.hasPrefix("base64:") else { return value }
        var b64 = String(value.dropFirst("base64:".count))
        guard b64.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "/" || $0 == "=") })
        else { return nil }
        b64 = b64.replacingOccurrences(of: "=", with: "")
        guard b64.count % 4 != 1 else { return nil }
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64), let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }

    // MARK: §3 .env

    private static func envPairs(_ text: String) -> [(key: String, value: String?, keyOK: Bool, coerced: Bool)] {
        let src = Array(text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"))
        var out: [(key: String, value: String?, keyOK: Bool, coerced: Bool)] = []
        var i = 0
        func readLine() -> String {
            var s = ""
            while i < src.count, src[i] != "\n" { s.append(src[i]); i += 1 }
            if i < src.count { i += 1 }
            return s
        }
        while i < src.count {
            // Leading whitespace, then a blank line or a comment.
            while i < src.count, src[i] == " " || src[i] == "\t" { i += 1 }
            if i >= src.count { break }
            if src[i] == "\n" { i += 1; continue }
            if src[i] == "#" { _ = readLine(); continue }
            // Key part, up to the first "=" on this line.
            var head = ""
            while i < src.count, src[i] != "=", src[i] != "\n" { head.append(src[i]); i += 1 }
            if i >= src.count || src[i] == "\n" {
                if i < src.count { i += 1 }
                let k = head.trimmingCharacters(in: .whitespaces)
                out.append((k, nil, false, false))
                continue
            }
            i += 1  // the "="
            var key = head.trimmingCharacters(in: .whitespaces)
            if key.hasPrefix("export ") { key = String(key.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            while i < src.count, src[i] == " " || src[i] == "\t" { i += 1 }
            let value: String
            if i < src.count, src[i] == "\"" {
                // Double quoted: escapes, may span lines.
                i += 1
                var s = ""
                while i < src.count, src[i] != "\"" {
                    if src[i] == "\\", i + 1 < src.count {
                        let n = src[i + 1]
                        switch n {
                        case "n": s.append("\n")
                        case "r": s.append("\r")
                        case "t": s.append("\t")
                        case "\"": s.append("\"")
                        case "\\": s.append("\\")
                        default: s.append("\\"); s.append(n)
                        }
                        i += 2
                    } else { s.append(src[i]); i += 1 }
                }
                if i < src.count { i += 1 }
                _ = readLine()  // rest of the line (a comment) is dropped
                value = s
            } else if i < src.count, src[i] == "'" {
                // Single quoted: literal, single line.
                i += 1
                var s = ""
                while i < src.count, src[i] != "'", src[i] != "\n" { s.append(src[i]); i += 1 }
                _ = readLine()
                value = s
            } else {
                var line = readLine()
                if let r = line.range(of: " #") { line = String(line[..<r.lowerBound]) }
                value = line.trimmingCharacters(in: .whitespaces)
            }
            out.append((key, value, isValidKey(key), false))
        }
        return out
    }

    // MARK: §4 JSON

    /// Top-level object members in file order (JSONSerialization loses the
    /// order, so this walks the object itself and lets Foundation read each
    /// member's value).
    private static func jsonPairs(_ text: String) throws -> [(key: String, value: String?, keyOK: Bool, coerced: Bool)] {
        guard let top = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) else {
            throw FileError.invalidJSON
        }
        guard let object = top as? [String: Any] else { throw FileError.topLevelNotObject }
        var out: [(key: String, value: String?, keyOK: Bool, coerced: Bool)] = []
        for key in topLevelKeys(text) where object.keys.contains(key) {
            let v = object[key]
            var value: String?
            var coerced = false
            switch v {
            case let s as String: value = s
            case let n as NSNumber:
                coerced = true
                value = CFGetTypeID(n) == CFBooleanGetTypeID() ? (n.boolValue ? "true" : "false") : n.stringValue
            default: value = nil   // null, object, array
            }
            out.append((key, value, isValidKey(key), coerced))
        }
        return out
    }

    /// The keys of the top-level object, in order, first occurrence each.
    private static func topLevelKeys(_ text: String) -> [String] {
        let s = Array(text.unicodeScalars)
        var keys: [String] = []
        var depth = 0
        var i = 0
        var expectKey = false
        func readString() -> String {
            var out = String.UnicodeScalarView()
            i += 1
            while i < s.count, s[i] != "\"" {
                if s[i] == "\\", i + 1 < s.count {
                    let n = s[i + 1]
                    switch n {
                    case "n": out.append("\n"); case "t": out.append("\t"); case "r": out.append("\r")
                    case "b": out.append("\u{8}"); case "f": out.append("\u{c}")
                    case "u" where i + 5 < s.count:
                        let hex = String(String.UnicodeScalarView(s[(i + 2)...(i + 5)]))
                        if let v = UInt32(hex, radix: 16), let u = Unicode.Scalar(v) { out.append(u) }
                        i += 4
                    default: out.append(n)
                    }
                    i += 2
                } else { out.append(s[i]); i += 1 }
            }
            i += 1
            return String(out)
        }
        while i < s.count {
            let c = s[i]
            switch c {
            case "{", "[":
                depth += 1
                expectKey = (c == "{" && depth == 1)
                i += 1
            case "}", "]": depth -= 1; i += 1
            case ",": if depth == 1 { expectKey = true }; i += 1
            case "\"":
                let str = readString()
                if depth == 1, expectKey {
                    if !keys.contains(str) { keys.append(str) }
                    expectKey = false
                }
            default: i += 1
            }
        }
        return keys
    }
}
// END EnvVarImport
