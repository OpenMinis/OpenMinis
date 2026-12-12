//
//  NetworkMountStore.swift
//  Minis - network mounts (Settings › Mounted Folders)
//
//  Network mounts: a WebDAV / SMB / SFTP / S3 / FTP server served read-only at
//  /var/minis/mounts/<name>. The guest
//  reaches it through iSH's netfs; the app itself (file tools, Browse Files,
//  Settings) reads it directly through the same Go mount object.
//
//  This file holds everything below the UI:
//    - NetworkMountEntry: one configured mount (MinisConfig/network-mounts.json)
//    - NetworkMountStore: the list, its credentials (Keychain), add/edit/remove
//    - NetworkMountRoute: guest path → network mount, a pure string match
//    - NetworkMountIO: list / stat / read / status / test, off the main thread
//    - NetworkMountActivator: mount at boot, remount on edit, unmount on delete
//

import Foundation
import Network
import Security

private let logger = AppLogger(category: "NetworkMount")

extension Notification.Name {
    /// Posted (main thread) after the list of network mounts changed.
    static let networkMountsChanged = Notification.Name("NetworkMountsChanged")
}

// BEGIN NetworkMountPure
// Pure: Foundation only, compiled standalone by NetworkMountTests.swift.

// MARK: - Entry

/// One configured network mount. Credentials are never part of it: they live
/// in the Keychain under `keychainAccount` (design §2-⑤, §4).
struct NetworkMountEntry: Codable, Identifiable, Equatable, Sendable {
    /// UUID string; also the Go mount id and the Keychain account suffix.
    var id: String
    /// Mount name: `/var/minis/mounts/<name>`. Unique across local and
    /// network mounts.
    var name: String
    /// rclone backend: webdav, smb, sftp, s3, ftp.
    var remoteType: String
    /// Non-secret backend parameters (url / host / user / endpoint / region…).
    var remoteParams: [String: String]
    /// Folder on the server that the mount's root shows. SFTP keeps a leading
    /// `/` (absolute path), as backup does ([T-sftp-absolute-path]).
    var remotePath: String
    /// A self-signed certificate the user trusted by fingerprint (Q8); nil =
    /// only certificates the system trusts.
    var trustedCertSHA256: String?
    /// Block cache cap for this mount.
    var cacheLimitMB: Int = 512
    /// Phase 1 and 2 are read-only.
    var readOnly: Bool = true
    /// Bumped whenever the connection changes.
    var revision: Int = 0
    var createdAt: Date

    static let defaultCacheLimitMB = 512

    var guestPath: String { "/var/minis/mounts/\(name)" }
    var keychainAccount: String { "mount:\(id)" }

    init(id: String = UUID().uuidString, name: String, remoteType: String, remoteParams: [String: String],
         remotePath: String, trustedCertSHA256: String? = nil, cacheLimitMB: Int = defaultCacheLimitMB,
         createdAt: Date = Date()) {
        self.id = id; self.name = name; self.remoteType = remoteType; self.remoteParams = remoteParams
        self.remotePath = remotePath; self.trustedCertSHA256 = trustedCertSHA256
        self.cacheLimitMB = cacheLimitMB; self.createdAt = createdAt
    }

    // Hand-written: a field added later must not make every stored mount
    // fail to decode (synthesized Decodable throws on a missing key, the
    // trap RcloneRemoteStore.Remote documents).
    enum CodingKeys: String, CodingKey {
        case id, name, remoteType, remoteParams, remotePath, trustedCertSHA256, cacheLimitMB, readOnly, revision, createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        remoteType = try c.decode(String.self, forKey: .remoteType)
        remoteParams = try c.decodeIfPresent([String: String].self, forKey: .remoteParams) ?? [:]
        remotePath = try c.decodeIfPresent(String.self, forKey: .remotePath) ?? ""
        trustedCertSHA256 = try c.decodeIfPresent(String.self, forKey: .trustedCertSHA256)
        cacheLimitMB = try c.decodeIfPresent(Int.self, forKey: .cacheLimitMB) ?? Self.defaultCacheLimitMB
        readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? true
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }

    /// The server as shown in /proc/mounts and the Settings row:
    /// `type://host[:port]/path`. Never contains a user name or password.
    var displaySource: String {
        let raw = remoteParams["url"] ?? remoteParams["endpoint"] ?? remoteParams["host"] ?? ""
        var hostPart = raw
        if let comps = URLComponents(string: raw), let host = comps.host, !host.isEmpty {
            hostPart = host + (comps.port.map { ":\($0)" } ?? "") + comps.path
        } else if let at = raw.lastIndex(of: "@") {
            hostPart = String(raw[raw.index(after: at)...])
        }
        if remoteParams["url"] == nil, let port = remoteParams["port"], !port.isEmpty, !hostPart.contains(":") {
            hostPart += ":\(port)"
        }
        var path = remotePath
        if !path.isEmpty, !path.hasPrefix("/"), !hostPart.hasSuffix("/") { path = "/" + path }
        return "\(remoteType)://\(hostPart)\(path)"
    }

    /// Short server label for the row and the error summaries.
    var serverLabel: String {
        let raw = remoteParams["url"] ?? remoteParams["endpoint"] ?? remoteParams["host"] ?? ""
        if let host = URLComponents(string: raw)?.host, !host.isEmpty { return host }
        return raw
    }
}

// MARK: - Routing

/// Guest path → network mount. Pure string work, no IO (design §2-④): every
/// app-side reader asks this before touching a path, so a network mount is
/// never handed to FileManager (its placeholder directory is empty).
enum NetworkMountRoute: Equatable {
    case remote(NetworkMountEntry, path: String)
    case notRemote

    static let mountsRoot = "/var/minis/mounts/"

    /// `path` inside the mount is "/" for its root, else "/a/b".
    static func route(forGuestPath guestPath: String, in entries: [NetworkMountEntry]) -> NetworkMountRoute {
        guard guestPath.hasPrefix(mountsRoot) else { return .notRemote }
        let normalized = (guestPath as NSString).standardizingPath
        guard normalized.hasPrefix(mountsRoot) else { return .notRemote }
        let rest = normalized.dropFirst(mountsRoot.count)
        guard let first = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true).first else {
            return .notRemote
        }
        guard let entry = entries.first(where: { $0.name == String(first) }) else { return .notRemote }
        let inner = rest.dropFirst(first.count)
        return .remote(entry, path: inner.isEmpty ? "/" : String(inner))
    }

    /// The same for a HOST path inside the rootfs: the mount's placeholder
    /// directory `…/data/var/minis/mounts/<name>`.
    static func isRemote(hostPath: String, dataRoot: String, in entries: [NetworkMountEntry]) -> Bool {
        let base = (dataRoot as NSString).appendingPathComponent("var/minis/mounts") + "/"
        guard hostPath.hasPrefix(base) else { return false }
        return route(forGuestPath: mountsRoot + hostPath.dropFirst(base.count), in: entries) != .notRemote
    }
}

// MARK: - Parameters

enum NetworkMountParams {
    static func isNameAvailable(_ name: String, network: [NetworkMountEntry], excludingId: String?,
                                localNames: [String]) -> Bool {
        !localNames.contains(name) && !network.contains { $0.name == name && $0.id != excludingId }
    }

    /// The backend parameter that holds the secret.
    static func secretKey(for type: String) -> String {
        type == "s3" ? "secret_access_key" : "pass"
    }

    /// Strips anything secret before it is stored in network-mounts.json.
    static func publicParams(_ params: [String: String]) -> [String: String] {
        var out = params.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty || $0.key == "user" }
        for k in ["pass", "secret_access_key", "token", "key_pem", "pass_phrase"] { out.removeValue(forKey: k) }
        return out
    }

    /// Parameters handed to Go (in memory only), shaped the way backup's
    /// working configuration is (RcloneRemoteStore.applySyncToRclone):
    ///   - SMB connects without a share; the share is the first path level.
    ///   - SMB with no user is a GUEST login, said explicitly (rclone would
    ///     otherwise log in as the OS user, "mobile").
    ///   - Password backends always carry `pass`, empty for anonymous: rclone
    ///     reveals it on use and fails on a missing one. Go obscures it.
    ///   - S3's secret is used verbatim.
    static func backendParams(type: String, params: [String: String], secret: String?) -> [String: String] {
        var p = publicParams(params)
        if type == "smb" {
            p.removeValue(forKey: "share")
            if (p["user"] ?? "").trimmingCharacters(in: .whitespaces).isEmpty { p["user"] = "" }
        }
        let key = secretKey(for: type)
        if let secret, !secret.isEmpty {
            p[key] = secret
        } else if type != "s3" {
            p[key] = ""
        }
        return p
    }
}

struct NetworkMountFailure: Error, Equatable, Sendable {
        var errno: Int32
        var cause: String
        var message: String

        static let notConnected = NetworkMountFailure(errno: 107, cause: "none", message: "network mount not connected")
    }

/// Mount state, as /proc/fs/netfs/<name> shows it.
    struct NetworkMountStatus: Decodable, Equatable, Sendable {
        var name: String
        var type: String
        var server: String
        var state: String
        var since: Int64
        var lastCause: String
        var lastError: String
        var retryAt: Int64
        var consecutiveFailures: Int
        var cacheBytes: Int64
    }

// MARK: - Error summaries (design §9-3)

enum NetworkMountSummary {

    /// The line a file tool appends to its error for a network mount, so the
    /// model knows what happened and when it is worth trying again.
    static func errorSummary(entry: NetworkMountEntry, failure: NetworkMountFailure, status: NetworkMountStatus?, now: Date = Date()) -> String {
        var s = "Network mount \"\(entry.name)\" (\(entry.remoteType), \(entry.serverLabel))"
        let detail = (status?.lastError.isEmpty == false ? status!.lastError : failure.message)
        switch failure.errno {
        case 2:
            return "\(s): no such file or directory."
        case 30:
            return "\(s) is read-only: files on it cannot be written, edited or deleted. Copy the file to /var/minis/workspace/ and change the copy."
        case 107:
            return "\(s) is not connected (its configuration could not be loaded). Ask the user to check it in Settings › Mounted Folders."
        default:
            break
        }
        let state = status?.state ?? "unknown"
        switch (state, failure.cause) {
        case ("auth-failed", _), (_, "auth"):
            s += " rejected the login"
        case (_, "certificate"):
            s += " presented a certificate that is not trusted"
        case (_, "forbidden"):
            // [T-netmount-403-per-path] One path, not the disk: logged in fine.
            s += " refused access to this path"
        case ("offline", _):
            s += " is offline"
        default:
            s += failure.errno == 110 ? " did not answer in time" : " failed"
        }
        if !detail.isEmpty { s += ": \(detail)" }
        s += "."
        if state == "offline", let at = status?.retryAt, at > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(at))
            let secs = max(0, Int(date.timeIntervalSince(now).rounded()))
            let fmt = ISO8601DateFormatter()
            s += " Next retry in \(secs)s (at \(fmt.string(from: date)))."
        }
        switch (state, failure.cause) {
        case ("auth-failed", _), (_, "auth"):
            s += " Suggestion: tell the user to update the login in Settings › Mounted Folders; retrying will not help."
        case (_, "certificate"):
            s += " Suggestion: tell the user to check the server's certificate in Settings › Mounted Folders."
        case (_, "forbidden"):
            s += " Suggestion: the account may not read this folder on the server; the rest of the disk still works. Do not retry it."
        default:
            s += " Suggestion: tell the user the server is unreachable; do not retry right away."
        }
        return s
    }
}

// MARK: - System prompt (design §9-1)

enum NetworkMountPrompt {
    /// Lines appended under the /var/minis/mounts entry. Empty with no
    /// network disks. Names only change when disks are added or removed, so
    /// online/offline never changes the prompt (prompt cache, design §9-2).
    static func section(_ entries: [NetworkMountEntry]) -> String {
        guard !entries.isEmpty else { return "" }
        let list = entries.sorted { $0.name < $1.name }.map { "\($0.name) [\($0.remoteType)]" }.joined(separator: ", ")
        return "  Network mounts (remote, read-only) under /var/minis/mounts/: \(list)\n"
            + "    These are network disks: access can be slow, fail, or be offline.\n"
            + "    If one fails, run `cat /proc/fs/netfs/<name>` once (state, last_error, retry_at) instead of retrying; "
            + "`dmesg | grep netfs` shows when it went offline and came back.\n"
            + "    Do not run recursive scans (find, grep -r, du, ls -R) on them: name the exact directory, "
            + "and copy files to /var/minis/workspace/ before batch processing. Writes fail with EROFS; "
            + "programs cannot be run from them (copy first).\n"
    }
}

// MARK: - Shell hint (design §9-3)

enum NetworkMountShellHint {
    /// musl's strerror for the errnos netfs produces (design §7-1).
    static let errnoTexts = ["Host is unreachable", "Operation timed out", "Remote I/O error", "Connection refused",
                             "Socket not connected", "Permission denied", "Stale file handle", "I/O error"]

    /// Network disks whose path appears on an output line that also carries
    /// a netfs error text, with that text. Matches whole names only
    /// ("nas" is not "nas2").
    static func failures(in output: String, entries: [NetworkMountEntry]) -> [(entry: NetworkMountEntry, text: String)] {
        guard !entries.isEmpty, output.contains(NetworkMountRoute.mountsRoot) else { return [] }
        var out: [(NetworkMountEntry, String)] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let text = errnoTexts.first(where: { line.contains($0) }) else { continue }
            for e in entries where !out.contains(where: { $0.0.id == e.id }) {
                let needle = NetworkMountRoute.mountsRoot + e.name
                var from = line.startIndex
                while let r = line.range(of: needle, range: from..<line.endIndex) {
                    let next = r.upperBound < line.endIndex ? line[r.upperBound] : " "
                    if !(next.isLetter || next.isNumber || next == "-" || next == "_") {
                        out.append((e, text))
                        break
                    }
                    from = r.upperBound
                }
            }
        }
        return out
    }

    /// The text appended to the shell result, from the mount's state.
    static func hint(entry: NetworkMountEntry, errnoText: String, status: NetworkMountStatus?, now: Date = Date()) -> String? {
        let state = status?.state ?? ""
        let failing = ["degraded", "offline", "auth-failed"].contains(state) || status?.lastCause == "certificate"
        if failing, let status {
            let errno: Int32 = state == "auth-failed" ? 13 : 0
            return NetworkMountSummary.errorSummary(entry: entry,
                                                    failure: NetworkMountFailure(errno: errno, cause: status.lastCause, message: status.lastError),
                                                    status: status, now: now)
        }
        if errnoText == "Operation timed out" {
            return "Network mount \"\(entry.name)\" (\(entry.remoteType), \(entry.serverLabel)): an operation timed out, "
                + "or this command used up its network budget (2000 requests or 60 s per command). "
                + "Do not scan the disk recursively; name the exact directory, or copy what you need to /var/minis/workspace/ first."
        }
        if errnoText == "Socket not connected" {
            return NetworkMountSummary.errorSummary(entry: entry, failure: .notConnected, status: nil, now: now)
        }
        return nil
    }
}

// END NetworkMountPure

// MARK: - Store

/// The configured network mounts. `entries` is read on the main thread (UI);
/// `snapshot` from any thread (file tools route guest paths through it).
final class NetworkMountStore: ObservableObject {
    static let shared = NetworkMountStore()

    /// Q6: up to 10 network mounts, counted apart from the local folders.
    static let maxCount = 10
    static let keychainService = "com.openminis.app.rclone"
    /// Backends a network mount can use (Go's netfs + rclone-mobile backends).
    static let supportedTypes = ["webdav", "smb", "sftp", "s3", "ftp"]

    @Published private(set) var entries: [NetworkMountEntry] = []

    private let lock = NSLock()
    private var _snapshot: [NetworkMountEntry] = []

    /// Thread-safe copy for path routing.
    var snapshot: [NetworkMountEntry] {
        lock.lock(); defer { lock.unlock() }
        return _snapshot
    }

    static var storeURL: URL {
        AIChatViewModel.minisConfigRoot.appendingPathComponent("network-mounts.json")
    }

    private init() {
        load()
        if waitingForProtectedData {
            ProtectedDataGate.whenAvailable("network mounts") { [weak self] in self?.reloadAfterUnlock() }
        }
    }

    /// [FIX-261019-19] True while network-mounts.json exists but could not be
    /// read (after a reboot, before the first unlock). The empty list is then
    /// "not read", not "no disks": nothing is saved, and the list is read
    /// again when protected data opens. Before, adding a disk in that state
    /// wrote a list with only the new disk over the real one.
    @Published private(set) var waitingForProtectedData = false

    private func load() {
        let url = Self.storeURL
        let read = ProtectedFile.read(url).map { try Self.decode($0) }
        switch ProtectedLoadDecision.decide(read, protectedDataAvailable: ProtectedDataGate.isAvailable) {
        case .use(let list):
            lock.lock(); _snapshot = list; lock.unlock()
            entries = list
            waitingForProtectedData = false
        case .startEmpty:
            waitingForProtectedData = false
        case .setAsideCorrupt(let why):
            let aside = url.appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.moveItem(at: url, to: aside)
            logger.error("[NetworkMount] load: network-mounts.json is corrupt (\(why)); moved to \(aside.lastPathComponent)")
            waitingForProtectedData = false
        case .wait(let why):
            waitingForProtectedData = true
            logger.warning("[NetworkMount] load: network-mounts.json is not readable yet (\(why)) - waiting for protected data")
        }
    }

    /// Protected data opened: read the list and attach every disk.
    @MainActor
    private func reloadAfterUnlock(attempt: Int = 1) {
        guard waitingForProtectedData else { return }
        load()
        if waitingForProtectedData {
            guard attempt < 5 else {
                logger.error("[NetworkMount] network-mounts.json still unreadable after \(attempt) tries")
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self?.reloadAfterUnlock(attempt: attempt + 1)
            }
            return
        }
        logger.info("[NetworkMount] read \(entries.count) disk(s) after the unlock - activating")
        NotificationCenter.default.post(name: .networkMountsChanged, object: nil)
        // activate() attaches at once when the kernel is up, and only
        // configures otherwise (the kernel boot calls activateAll again).
        NetworkMountActivator.activateAll()
    }

    /// Decodes the store file. Exposed for tests.
    static func decode(_ data: Data) throws -> [NetworkMountEntry] {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try dec.decode([NetworkMountEntry].self, from: data)
    }

    static func encode(_ list: [NetworkMountEntry]) throws -> Data {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(list)
    }

    @MainActor
    private func setEntries(_ list: [NetworkMountEntry]) {
        guard !waitingForProtectedData else {
            logger.error("[NetworkMount] save suppressed: the list was not readable at launch (waiting for protected data)")
            return
        }
        lock.lock(); _snapshot = list; lock.unlock()
        entries = list
        NotificationCenter.default.post(name: .networkMountsChanged, object: nil)
        do {
            try FileManager.default.createDirectory(at: Self.storeURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Self.encode(list).write(to: Self.storeURL, options: .atomic)
        } catch {
            logger.error("[NetworkMount] save failed: \(error.localizedDescription)")
        }
        // Same reason MountedFoldersManager.save does it: the @ index caches
        // its scan roots.
        FileMentionIndex.shared.invalidateCache(reason: "network mounts changed")
    }

    func entry(id: String) -> NetworkMountEntry? { snapshot.first { $0.id == id } }

    // MARK: Names

    enum StoreError: LocalizedError, Equatable {
        case invalidName
        case nameTaken
        case limitReached(Int)
        case unsupportedType(String)
        case notFound
        /// [FIX-261019-19] The list could not be read yet.
        case waitingForUnlock

        var errorDescription: String? {
            switch self {
            case .waitingForUnlock:
                return AppLocalized("Mounted folders are not available until the device has been unlocked. Try again in a moment.")
            case .invalidName: return AppLocalized("Mount name is invalid.")
            case .nameTaken: return AppLocalized("A mount with this name already exists.")
            case .limitReached(let max):
                return String(format: AppLocalized("You can add up to %d network disks. Remove one before adding another."), max)
            case .unsupportedType(let t): return String(format: AppLocalized("Unsupported server type: %@"), t)
            case .notFound: return AppLocalized("This network disk no longer exists.")
            }
        }
    }

    /// Unique across BOTH lists: a local and a network mount would claim the
    /// same /var/minis/mounts/<name> (design §4).
    @MainActor
    func isNameAvailable(_ name: String, excludingId: String? = nil) -> Bool {
        NetworkMountParams.isNameAvailable(name, network: snapshot, excludingId: excludingId,
                             localNames: MountedFoldersManager.shared.entries.map(\.name))
    }

    // MARK: CRUD

    /// Adds a mount and activates it. `secret` goes to the Keychain only.
    @MainActor
    @discardableResult
    func add(name rawName: String, remoteType: String, params: [String: String], secret: String?,
             remotePath: String, trustedCertSHA256: String?) throws -> NetworkMountEntry {
        guard !waitingForProtectedData, !MountedFoldersManager.shared.waitingForProtectedData else {
            throw StoreError.waitingForUnlock
        }
        let name = rawName.trimmingCharacters(in: .whitespaces)
        guard MountedFolderEntry.isValidMountName(name) else { throw StoreError.invalidName }
        guard Self.supportedTypes.contains(remoteType) else { throw StoreError.unsupportedType(remoteType) }
        guard isNameAvailable(name) else { throw StoreError.nameTaken }
        let list = snapshot
        guard list.count < Self.maxCount else { throw StoreError.limitReached(Self.maxCount) }
        let entry = NetworkMountEntry(name: name, remoteType: remoteType, remoteParams: NetworkMountParams.publicParams(params),
                                      remotePath: remotePath, trustedCertSHA256: trustedCertSHA256)
        Self.storeSecret(secret ?? "", account: entry.keychainAccount)
        setEntries(list + [entry])
        logger.info("[NetworkMount] added \(entry.name) (\(entry.remoteType)) id=\(entry.id.prefix(8))")
        NetworkMountActivator.activate(entry)
        return entry
    }

    /// Changes the connection of an existing mount. `secret == nil` keeps the
    /// stored one. The name is fixed once created (renaming would need an
    /// unmount, which fails while anything has a file open on it).
    @MainActor
    func update(id: String, params: [String: String], secret: String?, remotePath: String,
                trustedCertSHA256: String?, cacheLimitMB: Int? = nil) throws {
        var list = snapshot
        guard let i = list.firstIndex(where: { $0.id == id }) else { throw StoreError.notFound }
        list[i].remoteParams = NetworkMountParams.publicParams(params)
        list[i].remotePath = remotePath
        list[i].trustedCertSHA256 = trustedCertSHA256
        if let cacheLimitMB { list[i].cacheLimitMB = max(16, cacheLimitMB) }
        list[i].revision += 1
        if let secret { Self.storeSecret(secret, account: list[i].keychainAccount) }
        setEntries(list)
        logger.info("[NetworkMount] updated \(list[i].name) rev=\(list[i].revision)")
        NetworkMountActivator.reconfigure(list[i])
    }

    /// Removes a mount, its credential and its block cache.
    @MainActor
    func remove(id: String) {
        var list = snapshot
        guard let i = list.firstIndex(where: { $0.id == id }) else { return }
        let entry = list.remove(at: i)
        setEntries(list)
        NetworkMountActivator.deactivate(entry)
        Self.deleteSecret(account: entry.keychainAccount)
        logger.info("[NetworkMount] removed \(entry.name) id=\(entry.id.prefix(8))")
    }

    // MARK: Parameters

    /// The JSON MinisNetfsConfigure / MinisNetfsTestJSON take. Contains the
    /// credential: never log it, never write it to disk.
    static func configJSON(id: String, name: String, type: String, params: [String: String], secret: String?,
                           remotePath: String, trustedCertSHA256: String?, cacheLimitMB: Int) -> String {
        let caches = AppDirectories.caches
        var cfg: [String: Any] = [
            "id": id, "name": name, "type": type,
            "params": NetworkMountParams.backendParams(type: type, params: params, secret: secret),
            "root": remotePath,
            "cacheDir": caches.appendingPathComponent("netfs/\(id)").path,
            "cacheLimitBytes": Int64(cacheLimitMB) * 1024 * 1024,
        ]
        if let fp = trustedCertSHA256, !fp.isEmpty { cfg["trustedCertSHA256"] = fp }
        guard let data = try? JSONSerialization.data(withJSONObject: cfg) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// The Go configuration for `e`, or nil while its password cannot be read
    /// yet (device locked since boot): configuring without it would send an
    /// empty password, the server would refuse it and the mount would latch
    /// "login failed" although the stored login is fine.
    func configJSON(for e: NetworkMountEntry) -> String? {
        let (secret, status) = Self.readSecret(account: e.keychainAccount)
        if status == errSecInteractionNotAllowed { return nil }
        return Self.configJSON(id: e.id, name: e.name, type: e.remoteType, params: e.remoteParams,
                               secret: secret, remotePath: e.remotePath,
                               trustedCertSHA256: e.trustedCertSHA256, cacheLimitMB: e.cacheLimitMB)
    }

    static func cacheURL(id: String) -> URL {
        AppDirectories.caches
            .appendingPathComponent("netfs/\(id)", isDirectory: true)
    }

    /// Local copies of opened files (previews, read_image, chat media).
    static func copiesURL(id: String) -> URL {
        AppDirectories.caches
            .appendingPathComponent("netfs-copies/\(id)", isDirectory: true)
    }

    // MARK: Keychain (service shared with backup servers, account mount:<id>)

    static func storeSecret(_ secret: String, account: String) {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        guard !secret.isEmpty else { return }
        query[kSecValueData as String] = Data(secret.utf8)
        query[kSecAttrAccessible as String] = secretAccessibility
        let status = SecItemAdd(query as CFDictionary, nil)
        if status != errSecSuccess {
            logger.error("[NetworkMount] keychain write failed for \(account.prefix(14)): \(status)")
        }
    }

    /// [T-netmount-keychain-after-first-unlock] Never synced or backed up, and
    /// readable after the first unlock since boot - not only while unlocked:
    /// agents keep running in the background and read disks with the phone
    /// locked (provider keys use the same class). Was WhenUnlocked.
    static let secretAccessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    static func loadSecret(account: String) -> String? {
        readSecret(account: account).secret
    }

    /// The secret and the Keychain status (`errSecInteractionNotAllowed`:
    /// locked since boot, try again after unlock). A secret stored under the
    /// old WhenUnlocked class is moved to `secretAccessibility` the first time
    /// it is read, which can only happen while unlocked.
    static func readSecret(account: String) -> (secret: String?, status: OSStatus) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        var query = base
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let item = out as? [String: Any],
              let data = item[kSecValueData as String] as? Data else { return (nil, status) }
        if let current = item[kSecAttrAccessible as String] as? String,
           current != secretAccessibility as String {
            let rc = SecItemUpdate(base as CFDictionary,
                                   [kSecAttrAccessible as String: secretAccessibility] as CFDictionary)
            logger.info("[NetworkMount] keychain class upgraded for \(account.prefix(14)): \(rc)")
        }
        return (String(data: data, encoding: .utf8), status)
    }

    static func deleteSecret(account: String) {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ] as CFDictionary)
    }
}

extension NetworkMountRoute {
    static func route(forGuestPath guestPath: String) -> NetworkMountRoute {
        route(forGuestPath: guestPath, in: NetworkMountStore.shared.snapshot)
    }

    /// True for a guest path on a network mount (scanners skip these).
    static func isRemote(guestPath: String) -> Bool {
        if case .remote = route(forGuestPath: guestPath) { return true }
        return false
    }
}

// MARK: - Direct IO

/// The app's own access to network mounts: the same Go mount object (caches,
/// breaker, deadlines) the guest's netfs uses. Every call may block for up to
/// a network deadline — never call on the main thread.
enum NetworkMountIO {
    typealias Failure = NetworkMountFailure
    typealias Status = NetworkMountStatus

    struct Item: Equatable, Sendable {
        var name: String
        var isDir: Bool
        var size: Int64
        var mtime: Date
    }

    struct CertInfo: Decodable, Equatable, Sendable {
        var sha256: String
        var subject: String
        var issuer: String
    }

    struct TestResult: Decodable, Equatable, Sendable {
        var ok: Bool
        var errno: Int32?
        var cause: String?
        var message: String?
        var entries: Int?
        var cert: CertInfo?
        var certChanged: Bool?
    }

    private struct Envelope: Decodable {
        var errno: Int32
        var cause: String?
        var message: String?
        var entries: [RawItem]?
        var entry: RawItem?
    }

    private struct RawItem: Decodable {
        var name: String
        var isDir: Bool
        var size: Int64
        var mtime: Int64

        var item: Item { Item(name: name, isDir: isDir, size: size, mtime: Date(timeIntervalSince1970: TimeInterval(mtime))) }
    }

    private static func takeString(_ p: UnsafeMutablePointer<CChar>?) -> Data {
        guard let p else { return Data() }
        defer { MinisNetfsFreeString(p) }
        return Data(bytes: p, count: strlen(p))
    }

    private static func call(_ fn: (UnsafeMutablePointer<CChar>, UnsafeMutablePointer<CChar>) -> UnsafeMutablePointer<CChar>?,
                             _ id: String, _ path: String) -> Envelope? {
        let data = id.withCString { cid in
            path.withCString { cpath in
                takeString(fn(UnsafeMutablePointer(mutating: cid), UnsafeMutablePointer(mutating: cpath)))
            }
        }
        return try? JSONDecoder().decode(Envelope.self, from: data)
    }

    private static func failure(_ env: Envelope?) -> Failure {
        guard let env else { return Failure(errno: 5, cause: "other", message: "bad reply from the network mount") }
        return Failure(errno: env.errno, cause: env.cause ?? "none", message: env.message ?? "")
    }

    static func list(_ entry: NetworkMountEntry, path: String) -> Result<[Item], Failure> {
        let env = call(MinisNetfsListJSON, entry.id, path)
        guard let env, env.errno == 0 else { return .failure(failure(env)) }
        return .success((env.entries ?? []).map(\.item))
    }

    static func stat(_ entry: NetworkMountEntry, path: String) -> Result<Item, Failure> {
        let env = call(MinisNetfsStatJSON, entry.id, path)
        guard let env, env.errno == 0, let raw = env.entry else { return .failure(failure(env)) }
        return .success(raw.item)
    }

    /// [T-netmount-read-window] `length` bytes from `offset` (fewer at EOF).
    static func readAt(_ entry: NetworkMountEntry, path: String, offset: Int64, length: Int) -> Result<Data, Failure> {
        var out = Data()
        let chunk = 1 << 20
        var buf = [UInt8](repeating: 0, count: chunk)
        while out.count < length {
            let want = min(chunk, length - out.count)
            var n: Int = 0
            let at = UInt64(max(0, offset)) + UInt64(out.count)
            let rc: Int32 = entry.id.withCString { cid in
                path.withCString { cpath in
                    buf.withUnsafeMutableBytes { raw in
                        MinisNetfsReadID(UnsafeMutablePointer(mutating: cid), UnsafeMutablePointer(mutating: cpath),
                                         at, raw.baseAddress, want, &n)
                    }
                }
            }
            if rc != 0 {
                return .failure(Failure(errno: rc, cause: status(entry)?.lastCause ?? "other",
                                        message: status(entry)?.lastError ?? ""))
            }
            if n == 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        return .success(out)
    }

    /// Reads a whole file, up to `limit` bytes (`truncated` when it is bigger).
    static func read(_ entry: NetworkMountEntry, path: String, limit: Int) -> Result<(data: Data, truncated: Bool), Failure> {
        var out = Data()
        let chunk = 1 << 20
        var buf = [UInt8](repeating: 0, count: chunk)
        while out.count < limit {
            let want = min(chunk, limit - out.count)
            var n: Int = 0
            let rc: Int32 = entry.id.withCString { cid in
                path.withCString { cpath in
                    buf.withUnsafeMutableBytes { raw in
                        MinisNetfsReadID(UnsafeMutablePointer(mutating: cid), UnsafeMutablePointer(mutating: cpath),
                                         UInt64(out.count), raw.baseAddress, want, &n)
                    }
                }
            }
            if rc != 0 {
                return .failure(Failure(errno: rc, cause: status(entry)?.lastCause ?? "other",
                                        message: status(entry)?.lastError ?? ""))
            }
            if n == 0 { return .success((out, false)) }
            out.append(contentsOf: buf[0..<n])
        }
        // At the limit: one more byte says whether there is more.
        var probe: UInt8 = 0
        var n: Int = 0
        let rc: Int32 = entry.id.withCString { cid in
            path.withCString { cpath in
                MinisNetfsReadID(UnsafeMutablePointer(mutating: cid), UnsafeMutablePointer(mutating: cpath),
                                 UInt64(out.count), &probe, 1, &n)
            }
        }
        return .success((out, rc == 0 && n > 0))
    }

    // MARK: Local copies (previews, read_image, chat media)

    /// Where a network file's local copy lives: in a folder named by the
    /// FNV-1a of its path (stable across launches, unlike hashValue), under
    /// its own name, in Caches so iOS may purge it.
    static func copyURL(_ entry: NetworkMountEntry, path: String) -> URL {
        var h: UInt64 = 0xcbf29ce484222325
        for b in path.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        let name = (path as NSString).lastPathComponent
        return AppDirectories.caches
            .appendingPathComponent("netfs-copies/\(entry.id)/\(String(h, radix: 16))", isDirectory: true)
            .appendingPathComponent(name)  // original name: previews and share sheets show it
    }

    enum CopyError: Error, Equatable {
        case failure(Failure)
        case isDirectory
        case tooLarge(limit: Int)
        case write(String)
    }

    /// Fetches a network file into its local copy (always refetched: the
    /// mount's block cache makes an unchanged file cheap). Blocking.
    static func fetchCopy(_ entry: NetworkMountEntry, path: String, limit: Int) -> Result<URL, CopyError> {
        switch stat(entry, path: path) {
        case .failure(let f): return .failure(.failure(f))
        case .success(let item) where item.isDir: return .failure(.isDirectory)
        case .success: break
        }
        switch read(entry, path: path, limit: limit) {
        case .failure(let f):
            return .failure(.failure(f))
        case .success(let got):
            if got.truncated { return .failure(.tooLarge(limit: limit)) }
            let url = copyURL(entry, path: path)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try got.data.write(to: url, options: .atomic)
                return .success(url)
            } catch {
                return .failure(.write(error.localizedDescription))
            }
        }
    }

    /// Never blocks; nil when the mount has no Go object (not activated).
    static func status(_ entry: NetworkMountEntry) -> Status? {
        let data = entry.id.withCString { takeString(MinisNetfsStatusJSON(UnsafeMutablePointer(mutating: $0))) }
        return try? JSONDecoder().decode(Status.self, from: data)
    }

    /// Settings' Test Connection. Blocks up to a metadata deadline.
    static func test(configJSON: String) -> TestResult {
        let data = configJSON.withCString { takeString(MinisNetfsTestJSON(UnsafeMutablePointer(mutating: $0))) }
        return (try? JSONDecoder().decode(TestResult.self, from: data))
            ?? TestResult(ok: false, errno: 5, cause: "other", message: "bad reply", entries: nil, cert: nil, certChanged: nil)
    }

}

// MARK: - Activation

/// Mounts the configured network disks into iSH. Mounting does not touch the
/// network (design §3): the first access connects.
enum NetworkMountActivator {
    private static let lock = NSLock()
    /// id → mount point currently attached in iSH.
    private static var attached: [String: String] = [:]
    /// id → entry revision the Go mount object was last built from.
    /// [T-netmount-configure-once] `activateAll` runs at every view model's
    /// kernel boot (opening another chat), and `MinisNetfsConfigure` always
    /// builds a NEW Go mount: an offline disk lost its backoff (the next read
    /// waited out full deadlines again) and every disk lost its directory,
    /// negative and block-cache index. Only a new or changed entry is rebuilt.
    private static var configuredRevision: [String: Int] = [:]

    /// After kernel boot (both boot paths call this) and safe to repeat.
    static func activateAll() {
        installKickTriggers()
        for e in NetworkMountStore.shared.snapshot { activate(e) }
    }

    // MARK: Probing early (design §5)

    private static var kickInstalled = false
    private static var pathMonitor: NWPathMonitor?
    private static var lastPathSatisfied = true

    /// An offline mount waits out its backoff before probing again. When the
    /// app comes back to the foreground or the network returns, that wait is
    /// pointless: let every mount probe at its next access. Kicking does not
    /// touch the network itself (only lifts the backoff in Go).
    private static func installKickTriggers() {
        lock.lock()
        guard !kickInstalled else { lock.unlock(); return }
        kickInstalled = true
        lock.unlock()
        NotificationCenter.default.addObserver(forName: AppLifecycle.willEnterForeground,
                                               object: nil, queue: nil) { _ in kickAll(reason: "foreground") }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let ok = path.status == .satisfied
            lock.lock()
            let cameBack = ok && !lastPathSatisfied
            lastPathSatisfied = ok
            lock.unlock()
            if cameBack { kickAll(reason: "network back") }
        }
        monitor.start(queue: DispatchQueue(label: "netmount.path", qos: .utility))
        pathMonitor = monitor
    }

    static func kickAll(reason: String) {
        let list = NetworkMountStore.shared.snapshot
        guard !list.isEmpty else { return }
        for e in list {
            e.id.withCString { MinisNetfsKick(UnsafeMutablePointer(mutating: $0)) }
        }
        logger.info("[NetworkMount] kick \(list.count) mount(s): \(reason)")
    }

    static func activate(_ e: NetworkMountEntry) {
        if !isConfigured(e) { configure(e) }
        guard ISHKernel.shared.isBooted else { return }   // activateAll runs again after boot
        lock.lock()
        let already = attached[e.id] == e.guestPath
        lock.unlock()
        if already { return }
        ensurePlaceholder(name: e.name)
        let err = ISHKernel.shared.netfsMount(at: e.guestPath, source: e.displaySource, mountID: e.id)
        logger.info("[NetworkMount] mount \(e.name) at \(e.guestPath) -> \(err)")
        if err == 0 || err == -16 /* EBUSY: already mounted there */ {
            lock.lock(); attached[e.id] = e.guestPath; lock.unlock()
        }
    }

    /// Connection changed: the attached iSH mount resolves its Go object by
    /// id on every call, so replacing that object is enough.
    static func reconfigure(_ e: NetworkMountEntry) {
        configure(e)
        if !isAttached(e.id) { activate(e) }
    }

    static func deactivate(_ e: NetworkMountEntry) {
        // Drop the Go object first: anything still attached answers ENOTCONN.
        e.id.withCString { MinisNetfsRemove(UnsafeMutablePointer(mutating: $0)) }
        lock.lock()
        let point = attached.removeValue(forKey: e.id)
        configuredRevision.removeValue(forKey: e.id)
        lock.unlock()
        if let point, ISHKernel.shared.isBooted {
            let err = ISHKernel.shared.netfsUnmount(at: point)
            logger.info("[NetworkMount] umount \(point) -> \(err)")
            // EBUSY: a process still has a file open there. The mount stays
            // until it closes (it answers ENOTCONN); next launch it is gone.
            if err == 0 { removePlaceholder(name: e.name) }
        } else {
            removePlaceholder(name: e.name)
        }
        try? FileManager.default.removeItem(at: NetworkMountStore.cacheURL(id: e.id))
        try? FileManager.default.removeItem(at: NetworkMountStore.copiesURL(id: e.id))
    }

    static func isAttached(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return attached[id] != nil
    }

    private static var unlockObserver: NSObjectProtocol?

    /// One observer, removed when it fires: configure what was deferred.
    private static func retryAfterUnlock() {
        lock.lock(); defer { lock.unlock() }
        guard unlockObserver == nil else { return }
        unlockObserver = NotificationCenter.default.addObserver(
            forName: AppLifecycle.protectedDataDidBecomeAvailable, object: nil, queue: .main
        ) { _ in
            lock.lock()
            if let o = unlockObserver { NotificationCenter.default.removeObserver(o) }
            unlockObserver = nil
            lock.unlock()
            for e in NetworkMountStore.shared.snapshot where !isConfigured(e) { configure(e) }
        }
    }

    private static func isConfigured(_ e: NetworkMountEntry) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return configuredRevision[e.id] == e.revision
    }

    /// Builds the Go mount object for `e` (replacing any previous one). A
    /// failed configure is not recorded, so the next activation tries again.
    private static func configure(_ e: NetworkMountEntry) {
        guard let json = NetworkMountStore.shared.configJSON(for: e) else {
            logger.info("[NetworkMount] configure \(e.name) deferred: keychain locked until first unlock")
            retryAfterUnlock()
            return
        }
        let rc = json.withCString { MinisNetfsConfigure(UnsafeMutablePointer(mutating: $0)) }
        lock.lock()
        if rc == 0 { configuredRevision[e.id] = e.revision } else { configuredRevision.removeValue(forKey: e.id) }
        lock.unlock()
        if rc != 0 { logger.error("[NetworkMount] configure \(e.name) failed: errno \(rc)") }
    }

    /// The mount point is an empty fakefs directory (mode 0555).
    private static func ensurePlaceholder(name: String) {
        let rootfs = RootfsManager.shared
        let linux = "/var/minis/mounts/\(name)"
        let host = rootfs.dataPath.appendingPathComponent("var/minis/mounts/\(name)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: host, withIntermediateDirectories: true)
        } catch {
            logger.error("[NetworkMount] placeholder \(linux): \(error.localizedDescription)")
        }
        rootfs.ensureParentDirsInMetaDB(for: linux)
        rootfs.ensureFakefsMetadata(for: linux, isDirectory: true, mode: 0o040555)
    }

    private static func removePlaceholder(name: String) {
        let host = RootfsManager.shared.dataPath.appendingPathComponent("var/minis/mounts/\(name)", isDirectory: true)
        // rmdir, never a recursive delete: it is only ever an empty directory.
        _ = rmdir(host.path)
    }
}
