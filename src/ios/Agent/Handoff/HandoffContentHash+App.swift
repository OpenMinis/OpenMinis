import Foundation

/// [FEAT-261105-15] The app's message types mapped onto the hashed shape
/// (kept apart from HandoffContentHash.swift so the vector test compiles that
/// file alone).
extension HandoffContentHash {
    static func message(_ raw: RawMessage) -> Message {
        Message(id: raw.id, role: raw.role.rawValue, createdAtMs: milliseconds(raw.createdAt),
                parts: raw.parts.map(part))
    }

    static func part(_ p: ContentPart) -> Part {
        switch p {
        case .text(let s): return .text(s)
        case .toolUse(let u): return .toolUse(id: u.toolUseId, name: u.name, input: u.input)
        case .toolResult(let r):
            return .toolResult(id: r.toolUseId, output: r.output, status: r.status ?? (r.success ? "success" : "failed"))
        case .mediaRef(let m): return .mediaRef(relativePath: m.relativePath, sha256: nil)
        }
    }
}
