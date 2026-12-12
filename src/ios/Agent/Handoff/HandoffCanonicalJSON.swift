import CryptoKit
import Foundation

/// [FEAT-261105-15] Canonical JSON for handoff hashes and signatures: RFC 8785 restricted to ASCII keys
/// and integer numbers. Keys sorted by UTF-8 bytes, no whitespace, UTF-8
/// output, only `"`, `\` and control characters escaped (`\b \t \n \f \r`,
/// others `\u00xx` lowercase).
///
/// Written by hand on purpose: JSONEncoder's key order and escaping are not
/// specified, and the hashes must match Android, Windows and the Python
/// reference byte for byte (vectors `hashes.*.canonical`).
indirect enum HandoffJSON: Equatable {
    case string(String)
    case int(Int64)
    case bool(Bool)
    case null
    case array([HandoffJSON])
    case object([String: HandoffJSON])

    static func str(_ s: String?) -> HandoffJSON { s.map { .string($0) } ?? .null }

    var canonicalData: Data { Data(canonicalString.utf8) }

    var canonicalString: String {
        var out = ""
        write(into: &out)
        return out
    }

    private func write(into out: inout String) {
        switch self {
        case .string(let s): Self.writeString(s, into: &out)
        case .int(let i): out += String(i)
        case .bool(let b): out += b ? "true" : "false"
        case .null: out += "null"
        case .array(let a):
            out += "["
            for (i, v) in a.enumerated() {
                if i > 0 { out += "," }
                v.write(into: &out)
            }
            out += "]"
        case .object(let o):
            out += "{"
            let keys = o.keys.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
            for (i, k) in keys.enumerated() {
                if i > 0 { out += "," }
                Self.writeString(k, into: &out)
                out += ":"
                o[k]!.write(into: &out)
            }
            out += "}"
        }
    }

    private static func writeString(_ s: String, into out: inout String) {
        out += "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\t": out += "\\t"
            case "\n": out += "\\n"
            case "\u{0C}": out += "\\f"
            case "\r": out += "\\r"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }

    /// Parse plain JSON (from JSONSerialization) into a value; floats are
    /// refused, as canonical JSON has none.
    init?(any: Any) {
        switch any {
        case is NSNull: self = .null
        case let s as String: self = .string(s)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue); return }
            guard CFNumberIsFloatType(n) == false else { return nil }
            self = .int(n.int64Value)
        case let a as [Any]:
            var out: [HandoffJSON] = []
            for v in a { guard let j = HandoffJSON(any: v) else { return nil }; out.append(j) }
            self = .array(out)
        case let o as [String: Any]:
            var out: [String: HandoffJSON] = [:]
            for (k, v) in o { guard let j = HandoffJSON(any: v) else { return nil }; out[k] = j }
            self = .object(out)
        default: return nil
        }
    }
}

enum HandoffHash {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    /// `lp(x) = u32be(len(x)) || x`, every field of a derivation.
    static func lp(_ d: Data) -> Data {
        var n = UInt32(d.count).bigEndian
        var out = Data(bytes: &n, count: 4)
        out.append(d)
        return out
    }

    static func lp(_ s: String) -> Data { lp(Data(s.utf8)) }

    static func cat(_ parts: Data...) -> Data { parts.reduce(into: Data()) { $0.append($1) } }
}
