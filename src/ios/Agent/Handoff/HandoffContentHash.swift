import CryptoKit
import Foundation

/// [FEAT-261105-15] The content hashes of a handoff package.
/// Equal hashes mean "same" on the receive page, so every platform must
/// produce the same bytes; vectors `hashes.*` pin them.
///
/// The functions take plain values (not RawMessage / Skill / ProviderInstance)
/// so the vector test can feed them the shared JSON directly; the `+App`
/// helpers at the bottom map the app's types onto them.
enum HandoffContentHash {

    /// One message part as hashed. Mirrors the vector JSON shape
    /// `{"type": ..., "value": ...}`.
    enum Part: Equatable {
        case text(String)
        case toolUse(id: String, name: String, input: String)
        case toolResult(id: String, output: String, status: String)
        case mediaRef(relativePath: String, sha256: String?)
        case other(String)
    }

    struct Message: Equatable {
        var id: String
        var role: String
        var createdAtMs: Int64
        var parts: [Part]
    }

    /// Milliseconds since 1970, the `*_ms` wire fields.
    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// The OpenAI `call_id|fc_id` rule every platform already applies.
    static func normalizedToolId(_ id: String) -> String {
        id.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? id
    }

    static func canonical(_ p: Part) -> HandoffJSON {
        switch p {
        case .text(let t):
            return .object(["type": .string("text"), "text": .string(t)])
        case .toolUse(let id, let name, let input):
            return .object(["type": .string("toolUse"), "toolUseId": .string(normalizedToolId(id)),
                            "name": .string(name), "input": .string(input)])
        case .toolResult(let id, let output, let status):
            return .object(["type": .string("toolResult"), "toolUseId": .string(normalizedToolId(id)),
                            "output": .string(output), "status": .string(status)])
        case .mediaRef(let path, let sha):
            var o: [String: HandoffJSON] = ["type": .string("mediaRef"), "relativePath": .string(path)]
            if let sha, !sha.isEmpty { o["sha256"] = .string(sha) }
            return .object(o)
        case .other(let t):
            return .object(["type": .string(t)])
        }
    }

    static func canonical(_ m: Message) -> HandoffJSON {
        .object(["id": .string(m.id), "role": .string(m.role), "createdAtMs": .int(m.createdAtMs),
                 "parts": .array(m.parts.map(canonical))])
    }

    static func messageHash(_ m: Message) -> String {
        HandoffHash.sha256Hex(canonical(m).canonicalData)
    }

    /// Session hash: metadata plus every message's hash, in storage order.
    static func sessionHash(title: String?, folderId: String?, pinned: Bool, messages: [Message]) -> String {
        let meta: HandoffJSON = .object(["title": .str(title), "folderId": .str(folderId), "pinned": .bool(pinned)])
        let rows: [HandoffJSON] = messages.map { .array([.string($0.id), .string(messageHash($0))]) }
        return HandoffHash.sha256Hex(HandoffJSON.object(["v": .int(1), "meta": meta, "messages": .array(rows)]).canonicalData)
    }

    /// Skill directory tree: `[path, sha256]` rows sorted by UTF-8 bytes of path.
    static func treeHash(_ files: [(path: String, sha256: String)]) -> String {
        let rows = files.sorted { Array($0.path.utf8).lexicographicallyPrecedes(Array($1.path.utf8)) }
            .map { HandoffJSON.array([.string($0.path), .string($0.sha256)]) }
        return HandoffHash.sha256Hex(HandoffJSON.object(["v": .int(1), "files": .array(rows)]).canonicalData)
    }

    /// Provider / model group: credentials are not part of it (see `credentialTag`).
    static func providerHash(vendor: String?, baseURL: String?, displayName: String?, models: [String]) -> String {
        let o: HandoffJSON = .object(["v": .int(1), "vendor": .str(vendor), "baseURL": .str(baseURL),
                                      "displayName": .str(displayName),
                                      "models": .array(models.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }.map { .string($0) })])
        return HandoffHash.sha256Hex(o.canonicalData)
    }

    static func textHash(_ text: String) -> String { HandoffHash.sha256Hex(Data(text.utf8)) }

    /// Keyed by the transfer id, so a tag cannot be compared across transfers
    /// or turned into a reusable hash of the secret (package.md 4.3).
    static func credentialTag(transferId: String, value: String) -> String {
        let key = SymmetricKey(data: HandoffHash.sha256(HandoffHash.cat(HandoffHash.lp("mh-cred"), HandoffHash.lp(transferId))))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: key)
        return HandoffHash.hex(Data(mac).prefix(16))
    }

    /// package.md 9: the iCloud container plus zone owner, hashed, so the
    /// account identity never appears in a package.
    static func syncUniverse(container: String, zoneOwner: String) -> String {
        HandoffHash.sha256Hex(HandoffHash.cat(HandoffHash.lp("mh-sync"), HandoffHash.lp(container), HandoffHash.lp(zoneOwner)))
    }
}
