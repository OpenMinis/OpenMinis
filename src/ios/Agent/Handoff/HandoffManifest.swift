import Foundation

/// [FEAT-261105-15] The `handoff` block of a handoff package's manifest. Every field is optional on read: a
/// block this build cannot parse is treated as absent (ordinary restore).
/// Keys are snake_case like the rest of the manifest.
struct HandoffManifestBlock: Codable, Equatable {
    static let version = 1

    var v: Int = HandoffManifestBlock.version
    var transferId: String
    /// "copy" | "move". Offline files are always "copy".
    var mode: String = "copy"
    var createdAt: Date
    var createdAtMs: Int64
    var source: Source
    var target: Target?
    var scope: Scope
    var items: [HandoffItem]
    var excluded: [Excluded]
    var includesCredentials: Bool
    var credentials: [CredentialRef]
    /// "wrapped" | "ecies" | "passphrase" | "none".
    var key: String

    struct Source: Codable, Equatable {
        var deviceFp: String?
        var deviceName: String
        var platform: String
        var appVersion: String
        var syncUniverse: String?
        enum CodingKeys: String, CodingKey {
            case deviceFp = "device_fp", deviceName = "device_name", platform
            case appVersion = "app_version", syncUniverse = "sync_universe"
        }
        init(deviceFp: String?, deviceName: String, platform: String, appVersion: String, syncUniverse: String?) {
            self.deviceFp = deviceFp; self.deviceName = deviceName; self.platform = platform
            self.appVersion = appVersion; self.syncUniverse = syncUniverse
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            deviceFp = try c.decodeIfPresent(String.self, forKey: .deviceFp)
            deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
            platform = try c.decodeIfPresent(String.self, forKey: .platform) ?? "unknown"
            appVersion = try c.decodeIfPresent(String.self, forKey: .appVersion) ?? ""
            syncUniverse = try c.decodeIfPresent(String.self, forKey: .syncUniverse)
        }
    }

    struct Target: Codable, Equatable {
        var deviceFp: String
        enum CodingKeys: String, CodingKey { case deviceFp = "device_fp" }
    }

    struct Scope: Codable, Equatable {
        var items: [String]
    }

    struct Excluded: Codable, Equatable {
        var item: String
        var path: String
        var reason: String
        var pattern: String?
    }

    struct CredentialRef: Codable, Equatable {
        /// `provider:<instanceId>`, `env:<NAME>`, `mcp:<serverId>`.
        var key: String
        var label: String
    }

    enum CodingKeys: String, CodingKey {
        case v, mode, source, target, scope, items, excluded, credentials, key
        case transferId = "transfer_id"
        case createdAt = "created_at"
        case createdAtMs = "created_at_ms"
        case includesCredentials = "includes_credentials"
    }

    init(transferId: String, mode: String, createdAt: Date, source: Source, target: Target?,
         scope: Scope, items: [HandoffItem], excluded: [Excluded], includesCredentials: Bool,
         credentials: [CredentialRef], key: String) {
        self.transferId = transferId; self.mode = mode; self.createdAt = createdAt
        self.createdAtMs = HandoffContentHash.milliseconds(createdAt)
        self.source = source; self.target = target; self.scope = scope; self.items = items
        self.excluded = excluded; self.includesCredentials = includesCredentials
        self.credentials = credentials; self.key = key
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? 1
        transferId = try c.decode(String.self, forKey: .transferId)
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "copy"
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        createdAtMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtMs)
            ?? HandoffContentHash.milliseconds(createdAt)
        source = try c.decodeIfPresent(Source.self, forKey: .source)
            ?? Source(deviceFp: nil, deviceName: "", platform: "unknown", appVersion: "", syncUniverse: nil)
        target = try? c.decodeIfPresent(Target.self, forKey: .target)
        scope = (try? c.decodeIfPresent(Scope.self, forKey: .scope)) ?? Scope(items: [])
        // One unreadable item must not hide the others.
        items = ((try? c.decodeIfPresent([LenientItem].self, forKey: .items)) ?? []).compactMap(\.item)
        excluded = (try? c.decodeIfPresent([Excluded].self, forKey: .excluded)) ?? []
        includesCredentials = try c.decodeIfPresent(Bool.self, forKey: .includesCredentials) ?? false
        credentials = (try? c.decodeIfPresent([CredentialRef].self, forKey: .credentials)) ?? []
        key = try c.decodeIfPresent(String.self, forKey: .key) ?? "none"
    }

    private struct LenientItem: Decodable {
        let item: HandoffItem?
        init(from decoder: Decoder) throws { item = try? HandoffItem(from: decoder) }
    }
}

/// One transferable item (package.md 3). Also an OFFER `items[]` entry.
struct HandoffItem: Codable, Equatable {
    /// Open string: a kind this build does not know is listed as "cannot receive".
    enum Kind: String, CaseIterable {
        case session, skill, provider
        case modelGroup = "model_group"
        case memoryGlobal = "memory_global"
        case memoryDaily = "memory_daily"
        case soul
        case envVar = "env_var"
        case mcpServer = "mcp_server"
    }

    /// `<Type>:<id>` - the V2/V3 sync record name.
    var id: String
    var kind: String
    var title: String
    var updatedAt: Date
    var updatedAtMs: Int64
    var contentHash: String
    var bytes: Int64
    var dependsOn: [String] = []
    var flags: [String] = []
    var lineage: [String: String]?
    /// Sessions: `[id, created_at_ms, sort_hint]` per message, storage order.
    var messages: [MessageIndex]?
    var credentialTags: [String: String]?
    /// [edge cases M3] Up to 8 earlier content hashes of this item on the
    /// sender (newest first), so a receiver with no base for this sender can
    /// still tell a fast-forward from a conflict (A -> B -> C -> A).

    var knownKind: Kind? { Kind(rawValue: kind) }

    /// The bare record id after `<Type>:`.
    var recordId: String {
        guard let r = id.firstIndex(of: ":") else { return id }
        return String(id[id.index(after: r)...])
    }

    struct MessageIndex: Codable, Equatable {
        var id: String
        var createdAtMs: Int64
        var sortHint: Int

        init(id: String, createdAtMs: Int64, sortHint: Int) {
            self.id = id; self.createdAtMs = createdAtMs; self.sortHint = sortHint
        }
        init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            id = try c.decode(String.self)
            createdAtMs = try c.decode(Int64.self)
            sortHint = (try? c.decode(Int.self)) ?? 0
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.unkeyedContainer()
            try c.encode(id); try c.encode(createdAtMs); try c.encode(sortHint)
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, title, bytes, flags, lineage, messages
        case updatedAt = "updated_at"
        case updatedAtMs = "updated_at_ms"
        case contentHash = "content_hash"
        case dependsOn = "depends_on"
        case credentialTags = "credential_tags"
    }

    init(id: String, kind: Kind, title: String, updatedAt: Date, contentHash: String, bytes: Int64,
         dependsOn: [String] = [], flags: [String] = [], lineage: [String: String]? = nil,
         messages: [MessageIndex]? = nil, credentialTags: [String: String]? = nil) {
        self.id = id; self.kind = kind.rawValue; self.title = title; self.updatedAt = updatedAt
        self.updatedAtMs = HandoffContentHash.milliseconds(updatedAt)
        self.contentHash = contentHash; self.bytes = bytes; self.dependsOn = dependsOn
        self.flags = flags; self.lineage = lineage; self.messages = messages
        self.credentialTags = credentialTags
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(String.self, forKey: .kind)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date(timeIntervalSince1970: 0)
        updatedAtMs = try c.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? HandoffContentHash.milliseconds(updatedAt)
        contentHash = try c.decodeIfPresent(String.self, forKey: .contentHash) ?? ""
        bytes = try c.decodeIfPresent(Int64.self, forKey: .bytes) ?? 0
        dependsOn = (try? c.decodeIfPresent([String].self, forKey: .dependsOn)) ?? []
        flags = (try? c.decodeIfPresent([String].self, forKey: .flags)) ?? []
        lineage = try? c.decodeIfPresent([String: String].self, forKey: .lineage)
        messages = try? c.decodeIfPresent([MessageIndex].self, forKey: .messages)
        credentialTags = try? c.decodeIfPresent([String: String].self, forKey: .credentialTags)
    }
}

extension HandoffItem {
    /// Record type prefix per kind (package.md 3.1).
    static func itemId(_ kind: Kind, _ recordId: String) -> String {
        switch kind {
        case .session: return "SessionV2:\(recordId)"
        case .skill: return "SkillV2:\(recordId)"
        case .provider: return "ProviderInstanceV3:\(recordId)"
        case .modelGroup: return "ProviderModelGroupV3:\(recordId)"
        case .memoryGlobal: return "MemoryGlobalV2:GLOBAL"
        case .memoryDaily: return "MemoryDailyV2:\(recordId)"
        case .soul: return "SoulV2:SOUL"
        case .envVar: return "EnvVarV2:\(recordId.uppercased())"
        case .mcpServer: return "MCPServerItem:\(recordId)"
        }
    }
}
