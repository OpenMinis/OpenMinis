//
//  MountedFoldersManager.swift
//  MinisApp
//
//  Manages user-picked external folders (e.g. Obsidian vaults in iCloud Drive)
//  mounted into /var/minis/mounts/<name> via security-scoped bookmarks.
//
//  Lifecycle:
//  - User picks a folder via UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
//  - We create a persistent bookmark and remember (id, name, bookmark, sourceDisplay)
//  - On app launch, activateAll() resolves bookmarks and holds security scopes
//    for the entire app lifetime
//  - ensureMinisSymlinks() creates /var/minis/mounts/<name> symlinks in fakefs
//
//  Note: iSH shell cannot follow these symlinks (no scope in kernel thread).
//  Only FileBrowserView and the Swift app process can read/write through them.
//

import Foundation
import FileProvider

private let mountLog = AppLogger(category: "MountedFolders")

// BEGIN MountedFolderEntry
/// A single user-mounted external folder.
struct MountedFolderEntry: Codable, Identifiable, Equatable {
    /// Stable identifier (used as the key in persistence).
    let id: UUID
    /// User-chosen name; becomes the folder name under /var/minis/mounts/<name>.
    /// Must match `isValidMountName`.
    var name: String
    /// Original folder name at pick time (for display only).
    let sourceDisplayName: String
    /// Security-scoped bookmark data. Re-resolved on each app launch.
    var bookmark: Data
    /// When the user added this mount (for display / sorting).
    let createdAt: Date

    /// Whether the source folder is actually writable by this app at the OS
    /// level. Determined by `probeWritable` at add time and refreshed on
    /// foreground. If false, the mount is effectively read-only regardless of
    /// `userAllowWrite`. For mounts persisted before this field existed,
    /// decoding defaults to `true` so existing entries keep working.
    var isWritable: Bool = true

    /// User intent: does the user *want* Minis (shell + AI + Browse Files) to
    /// be allowed to modify this folder? This is a soft lock layered on top
    /// of `isWritable` — it lets users mount a writable folder and still keep
    /// AI from deleting or editing its contents.
    /// Defaults to `true` for backward compatibility with mounts saved before
    /// this field existed.
    var userAllowWrite: Bool = true

    /// Effective writable flag — both must be true to allow writes.
    var effectiveWritable: Bool {
        isWritable && userAllowWrite
    }

    /// [UI-261027-01] The user turned the mount off (macOS Settings): kept,
    /// but never activated, so it is not in the guest. iOS never sets it.
    /// Written only when true, so an iOS-format file stays byte-compatible.
    var isDisabled: Bool = false

    private enum CodingKeys: String, CodingKey {
        case id, name, sourceDisplayName, bookmark, createdAt, isWritable, userAllowWrite, isDisabled
    }

    init(
        id: UUID,
        name: String,
        sourceDisplayName: String,
        bookmark: Data,
        createdAt: Date,
        isWritable: Bool,
        userAllowWrite: Bool
    ) {
        self.id = id
        self.name = name
        self.sourceDisplayName = sourceDisplayName
        self.bookmark = bookmark
        self.createdAt = createdAt
        self.isWritable = isWritable
        self.userAllowWrite = userAllowWrite
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.sourceDisplayName = try c.decode(String.self, forKey: .sourceDisplayName)
        self.bookmark = try c.decode(Data.self, forKey: .bookmark)
        self.createdAt = try c.decode(Date.self, forKey: .createdAt)
        // New fields — default to true for entries saved before they existed.
        self.isWritable = try c.decodeIfPresent(Bool.self, forKey: .isWritable) ?? true
        self.userAllowWrite = try c.decodeIfPresent(Bool.self, forKey: .userAllowWrite) ?? true
        self.isDisabled = try c.decodeIfPresent(Bool.self, forKey: .isDisabled) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(sourceDisplayName, forKey: .sourceDisplayName)
        try c.encode(bookmark, forKey: .bookmark)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(isWritable, forKey: .isWritable)
        try c.encode(userAllowWrite, forKey: .userAllowWrite)
        if isDisabled { try c.encode(true, forKey: .isDisabled) }
    }

    /// Returns true if `name` is a valid mount directory name (no /, not empty, not . or ..).
    static func isValidMountName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return false }
        if trimmed == "." || trimmed == ".." { return false }
        if trimmed.contains("/") || trimmed.contains("\0") { return false }
        return true
    }
}
// END MountedFolderEntry

/// Result of activating a single mount on app launch.
enum MountActivationState: Equatable {
    case active(resolvedURL: URL)
    case stale
    case permissionDenied
    case failed(String)
    /// Bookmark resolved and security scope acquired, but the host path's
    /// contents are not materialized locally — the third-party FileProvider
    /// (e.g. NutStore, Aliyun Drive) evicted the placeholder while the app was
    /// in the background. We tried NSFileCoordinator to trigger
    /// materialization but it didn't complete in time. User needs to open
    /// the "Files" app and browse the folder once to wake the provider.
    case contentsUnavailable
    /// [FIX-261024-07] The bookmark can never resolve again on this device -
    /// typically after moving to a new phone or restoring a backup, where
    /// every resolve fails with NSCocoaErrorDomain 257 within milliseconds.
    /// Unlike `.failed` (a timeout or a provider hiccup) this is not retried
    /// automatically; the user re-selects the folder (`reauthorize`).
    case needsReauthorization(String)

    var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    var needsReauthorization: Bool {
        if case .needsReauthorization = self { return true }
        return false
    }
}

/// Singleton that owns mount metadata + active security scopes.
///
/// All mutating operations are main-actor-isolated; read access (`list`,
/// `resolvedURL(for:)`) is safe from any actor because the backing storage
/// is copy-on-read.
@MainActor
final class MountedFoldersManager {
    static let shared = MountedFoldersManager()

    /// In-memory snapshot of persisted entries.
    private(set) var entries: [MountedFolderEntry] = []

    /// Resolved URL for each active mount (key = entry.id). Nil if activation failed.
    private var activeURLs: [UUID: URL] = [:]

    /// Mounts whose writability probe is running (see `refreshWritability`).
    private var writabilityProbesInFlight: Set<UUID> = []

    /// Symlink-resolved, standardized host path for each active mount
    /// (key = entry.id), computed **once** off the main thread when the mount
    /// activates.
    ///
    /// Callers that need to test "is this URL under a mount?" used to call
    /// `resolvedURL(for:).resolvingSymlinksInPath()` on every check. For a
    /// mount backed by a network share or a FileProvider extension that is a
    /// `getattrlist(2)` → synchronous XPC to the provider, and on a slow or
    /// unreachable volume it parks the calling thread — fatal on the main
    /// thread, where it tripped the 10s scene-update watchdog. Resolving once
    /// at activation and reusing the string keeps those checks pure
    /// string comparisons.
    private var canonicalMountPaths: [UUID: String] = [:]

    /// State per mount, published so UI can reflect reauth needs.
    private(set) var activationStates: [UUID: MountActivationState] = [:]

    /// [T-mount-late-commit] Mounts whose bookmark resolve has not returned
    /// yet - including one that timed out but is still running. A pass skips
    /// them, so a retry never stacks a second resolve on a stuck one; the
    /// late result, when it comes, commits or fails the mount.
    private var resolveLedger = MountResolveLedger()

    /// [T-mount-retry] When each mount was last resolved and how many retries
    /// it has had this process; see `retryFailedMounts`.
    private var retryPolicy = MountRetryPolicy()
    /// The retry pass in flight, if any (never more than one).
    private var retryPass: Task<Void, Never>?
    /// [T-mount-activation-log] Mounts activated by a resolve that returned
    /// after its timeout, for the per-pass summary line.
    private var lateCommitted: Set<UUID> = []

    private init() {
        migrateStoreFileIfNeeded()
        load()
        if waitingForProtectedData {
            ProtectedDataGate.whenAvailable("mounted folders") { [weak self] in self?.reloadAfterUnlock() }
        }
    }

    // MARK: - Persistence

    /// Mounts metadata lives in the App Group's private MinisConfig subdir
    /// so it does NOT leak into iOS Files' "On My iPhone → Minis" view.
    /// Historically stored in `minisAppGroupRoot/mounted-folders.json`, but
    /// that path sits inside the FileProvider's exposed root.
    private static var storeURL: URL {
        return AIChatViewModel.minisConfigRoot.appendingPathComponent("mounted-folders.json")
    }

    /// Old pre-migration path — kept as a fallback source so existing mounts
    /// aren't lost after upgrading.
    private static var legacyStoreURL: URL {
        AIChatViewModel.minisAppGroupRoot.appendingPathComponent("mounted-folders.json")
    }

    /// Move `mounted-folders.json` out of providerRoot into MinisConfig the
    /// first time this runs after the fix. Safe to call on every launch.
    private func migrateStoreFileIfNeeded() {
        let fm = FileManager.default
        let legacy = Self.legacyStoreURL
        let current = Self.storeURL
        guard fm.fileExists(atPath: legacy.path) else { return }
        if fm.fileExists(atPath: current.path) {
            // Current wins — just drop the stale legacy copy.
            try? fm.removeItem(at: legacy)
            mountLog.info("migrateStoreFile: removed stale legacy copy at \(legacy.path)")
            return
        }
        do {
            try fm.moveItem(at: legacy, to: current)
            mountLog.info("migrateStoreFile: moved \(legacy.lastPathComponent) to MinisConfig/")
        } catch {
            // Fallback: copy + delete, in case move-across-bind fails.
            do {
                try fm.copyItem(at: legacy, to: current)
                try fm.removeItem(at: legacy)
                mountLog.info("migrateStoreFile: copied \(legacy.lastPathComponent) to MinisConfig/ (move failed, copy+delete succeeded)")
            } catch {
                mountLog.warning("migrateStoreFile failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - [FIX-261019-19] Waiting for protected data

    /// True while mounted-folders.json exists but could not be read - after a
    /// reboot, before the first unlock. `entries` is then empty only because
    /// nothing was read: the list may not be saved, added to or reconciled
    /// against, and it is read again when protected data opens.
    ///
    /// Before this, a failed read left `entries` empty for the life of the
    /// process: Settings, the shell's /var/minis/mounts and backups showed no
    /// mounts until the app was killed, and adding one in that state wrote a
    /// list holding only the new mount over the real one.
    private(set) var waitingForProtectedData = false

    /// Posted on the main thread when the mount list changes without the
    /// user editing it (read again after the device was unlocked).
    static let entriesReloaded = Notification.Name("MinisMountedFoldersReloaded")

    /// [FIX-261024-07] Posted on the main thread when the set of mounts that
    /// need re-authorization changes (a resolve found a dead bookmark, or the
    /// user re-selected the folder).
    static let reauthorizationChanged = Notification.Name("MinisMountedFoldersReauthorizationChanged")

    /// [FIX-261024-07] Mounts whose bookmark is dead and that wait for the
    /// user to re-select their folder.
    var entriesNeedingReauthorization: [MountedFolderEntry] {
        entries.filter { activationStates[$0.id]?.needsReauthorization == true }
    }

    /// [FIX-261024-07] Records a failed resolve: a dead bookmark becomes
    /// `.needsReauthorization`, anything else stays a retryable `.failed`.
    private func recordResolveFailure(_ id: UUID, error: Error) {
        let wasReauth = activationStates[id]?.needsReauthorization == true
        switch MountBookmarkFailure.classify(error) {
        case .needsReauthorization:
            activationStates[id] = .needsReauthorization(error.localizedDescription)
        case .retryable:
            activationStates[id] = .failed(error.localizedDescription)
        }
        if wasReauth != (activationStates[id]?.needsReauthorization == true) {
            NotificationCenter.default.post(name: Self.reauthorizationChanged, object: nil)
        }
    }

    private func load() {
        let url = Self.storeURL
        let read = ProtectedFile.decode([MountedFolderEntry].self, from: url)
        switch ProtectedLoadDecision.decide(read, protectedDataAvailable: ProtectedDataGate.isAvailable) {
        case .use(let list):
            entries = list
            waitingForProtectedData = false
        case .startEmpty:
            entries = []
            waitingForProtectedData = false
        case .setAsideCorrupt(let why):
            // Readable and unlocked but not a mount list: keep the bytes
            // beside it rather than blocking every add forever.
            let aside = url.appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.moveItem(at: url, to: aside)
            mountLog.error("load: mounted-folders.json is corrupt (\(why)); moved to \(aside.lastPathComponent), starting empty")
            entries = []
            waitingForProtectedData = false
        case .wait(let why):
            entries = []
            waitingForProtectedData = true
            mountLog.warning("load: mounted-folders.json exists but is not readable yet (\(why)) - waiting for protected data; no mount is added, saved or removed until then")
        }
    }

    /// Protected data opened: read the list again and bring every mount up
    /// - security scopes, the guest's bind mounts, /var/minis/mounts links.
    private func reloadAfterUnlock(attempt: Int = 1) {
        guard waitingForProtectedData else { return }
        load()
        if waitingForProtectedData {
            // Still unreadable just after the unlock: try a few more times.
            guard attempt < 5 else {
                mountLog.error("reloadAfterUnlock: mounted-folders.json still unreadable after \(attempt) tries; mounts stay unavailable until relaunch")
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self?.reloadAfterUnlock(attempt: attempt + 1)
            }
            return
        }
        mountLog.info("reloadAfterUnlock: read \(entries.count) mount(s) after the unlock - activating")
        // The launch pass ran over nothing; run it again over the real list.
        didCompleteActivationPass = false
        Task { @MainActor in
            await self.ensureActivated()
            AIChatViewModel.refreshMountedFolderSymlinks()
            NotificationCenter.default.post(name: Self.entriesReloaded, object: nil)
        }
    }

    private func save() {
        guard !waitingForProtectedData else {
            mountLog.error("save suppressed: the mount list was not readable at launch (waiting for protected data) - writing now would replace it")
            return
        }
        do {
            let data = try JSONEncoder().encode(entries)
            try data.write(to: Self.storeURL, options: .atomic)
        } catch {
            mountLog.error("save failed: \(error.localizedDescription)")
        }
        // [T-ios-mention-index-stale-mounts] The mount set is one of the @-mention
        // index's scan roots, and that index caches for 10 minutes keyed on
        // sessionId. Without this, a folder mounted while an existing chat is open
        // stays invisible to `@` in that chat until the TTL lapses, even though a
        // newly-created chat finds it instantly.
        //
        // Hooked on `save()` because it is the single choke point both `add` and
        // `remove(id:)` already funnel through — a future mutation path gets the
        // invalidation for free instead of having to remember it.
        FileMentionIndex.shared.invalidateCache(reason: "mounted folders changed")
    }

    // MARK: - CRUD

    /// Hard cap on the number of concurrent external mounts. The iSH bind-mount
    /// table has a compile-time slot limit (currently 32, shared with 7
    /// built-in session mounts), but we cap well below that to keep directory
    /// enumeration and mount reconciliation fast, and to keep the UI sensible.
    static let maxMountCount = 10

    /// Returns true if `name` is unique among current entries (excluding `excludingId`).
    func isNameAvailable(_ name: String, excludingId: UUID? = nil) -> Bool {
        // [T-netmount-p2] Network mounts share /var/minis/mounts/<name>.
        !entries.contains { $0.name == name && $0.id != excludingId }
            && !NetworkMountStore.shared.snapshot.contains { $0.name == name }
    }

    enum AddError: Error, LocalizedError {
        case invalidName
        case nameTaken
        case scopeDenied
        case bookmarkFailed(String)
        case limitReached(Int)
        /// [FIX-261019-19] The list could not be read yet (device not
        /// unlocked since it restarted).
        case waitingForUnlock

        var errorDescription: String? {
            switch self {
            case .waitingForUnlock:
                return AppLocalized("Mounted folders are not available until the device has been unlocked. Try again in a moment.")
            case .invalidName: return AppLocalized("Mount name is invalid.")
            case .nameTaken: return AppLocalized("A mount with this name already exists.")
            case .scopeDenied: return AppLocalized("Could not access the selected folder.")
            case .bookmarkFailed(let msg): return msg
            case .limitReached(let max):
                return String(
                    format: AppLocalized("Mount limit reached (%d). Remove an existing mount before adding a new one."),
                    max
                )
            }
        }
    }

    /// Add a new mount from a freshly-picked document picker URL.
    /// The caller is responsible for presenting the picker; this takes the result URL.
    /// The URL must currently have an active security scope (as it does right after picker callback).
    ///
    /// `userAllowWrite` is the user's intent: pass `true` to allow AI and shell
    /// to modify the folder, or `false` to mount it as an internally-locked
    /// read-only folder (even if the source itself is writable).
    @discardableResult
    func add(pickedURL: URL, customName: String, userAllowWrite: Bool) throws -> MountedFolderEntry {
        // [FIX-261019-19] Adding to a list that was never read would save
        // only the new mount over the real ones.
        guard !waitingForProtectedData, !NetworkMountStore.shared.waitingForProtectedData else {
            throw AddError.waitingForUnlock
        }
        let name = customName.trimmingCharacters(in: .whitespaces)
        guard MountedFolderEntry.isValidMountName(name) else { throw AddError.invalidName }
        guard isNameAvailable(name) else { throw AddError.nameTaken }
        guard entries.count < Self.maxMountCount else {
            throw AddError.limitReached(Self.maxMountCount)
        }

        // The picker gives us a URL with scope already active, but for safety
        // re-start it; balanced stop in defer.
        let startedHere = pickedURL.startAccessingSecurityScopedResource()
        defer { if startedHere { pickedURL.stopAccessingSecurityScopedResource() } }

        let bookmark: Data
        do {
            // Security-scoped on macOS, plain on iOS (FileAccessBroker).
            bookmark = try pickedURL.bookmarkData(
                options: FileAccessBroker.creationOptions,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            throw AddError.bookmarkFailed(error.localizedDescription)
        }

        // Probe writability by creating + deleting a tiny hidden file.
        // This happens while the security scope is still active.
        let writable = Self.probeWritable(at: pickedURL)

        let entry = MountedFolderEntry(
            id: UUID(),
            name: name,
            sourceDisplayName: Self.humanReadableSourceName(for: pickedURL),
            bookmark: bookmark,
            createdAt: Date(),
            isWritable: writable,
            userAllowWrite: userAllowWrite
        )
        entries.append(entry)
        save()

        // Activate immediately so it's usable without restart.
        activate(entry: entry)
        // Create/refresh the fakefs symlink so FileBrowserView sees it.
        AIChatViewModel.refreshMountedFolderSymlinks()
        // Register the new mount with the iSH kernel bind-mount table so the
        // shell can read/write it directly (no-op if kernel not booted).
        pushExternalMountSnapshot()
        mountLog.info("added mount '\(entry.name)' -> \(pickedURL.lastPathComponent)")
        return entry
    }

    /// Toggle the user's allow-write intent for a mount. This is the
    /// Minis-internal soft lock on top of the OS-level `isWritable`. Calling
    /// with `true` when the source is read-only at the OS level has no effect.
    func setUserAllowWrite(id: UUID, to allow: Bool) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        guard entries[idx].userAllowWrite != allow else { return }
        entries[idx].userAllowWrite = allow
        save()
        pushExternalMountSnapshot()
        mountLog.info("user allow-write for '\(entries[idx].name)' -> \(allow)")
    }

    /// [UI-261027-01] Turns a mount off without forgetting it (macOS
    /// Settings): it leaves the guest now and is skipped by every activation
    /// pass; turning it back on resolves it again.
    func setDisabled(id: UUID, _ disabled: Bool) {
        guard let idx = entries.firstIndex(where: { $0.id == id }), entries[idx].isDisabled != disabled else { return }
        entries[idx].isDisabled = disabled
        save()
        if disabled {
            deactivate(id: id, reason: "turned off by the user")
            activationStates[id] = nil
        } else {
            activate(entry: entries[idx])
            AIChatViewModel.refreshMountedFolderSymlinks()
            pushExternalMountSnapshot()
        }
        mountLog.info("mount '\(entries[idx].name)' \(disabled ? "turned off" : "turned on")")
    }

    /// Re-probe the writability of a mount (useful if the user changed
    /// permissions on the source folder in another app). Updates `isWritable`
    /// and re-pushes the snapshot so iSH rebinds with the new mode.
    ///
    /// [FIX-261019-18] The probe runs off the main thread. It is a coordinated
    /// write + delete on the provider's folder, and a slow or offline provider
    /// (SMB share, cloud drive) can hold it for many seconds. Run on the main
    /// actor from the foreground handler, it froze the app on return; when the
    /// user then left, the scene update could not finish within 10 s and the
    /// watchdog killed the app (0x8BADF00D "scene-update watchdog
    /// transgression", 7 MetricKit reports on 1.16 (3)/(4), all blocked in
    /// probeWritable or in the main-queue work queued behind it). At most one
    /// probe per mount is in flight, so a provider that never answers costs
    /// one parked thread, not one per foreground.
    func refreshWritability(id: UUID) {
        guard entries.contains(where: { $0.id == id }),
              let url = activeURLs[id],
              writabilityProbesInFlight.insert(id).inserted else { return }
        Task.detached(priority: .utility) {
            let started = Date()
            let writable = Self.probeWritable(at: url)
            let seconds = Date().timeIntervalSince(started)
            await self.applyWritability(id: id, url: url, writable: writable, seconds: seconds)
        }
    }

    private func applyWritability(id: UUID, url: URL, writable: Bool, seconds: TimeInterval) {
        writabilityProbesInFlight.remove(id)
        if seconds > 1 {
            mountLog.warning("writability probe [\(id.uuidString.prefix(8))] took \(String(format: "%.1f", seconds))s")
        }
        // The mount may have been removed or re-activated while the probe ran;
        // a result for a URL that is no longer the active one is stale.
        guard activeURLs[id] == url,
              let idx = entries.firstIndex(where: { $0.id == id }),
              entries[idx].isWritable != writable else { return }
        entries[idx].isWritable = writable
        save()
        pushExternalMountSnapshot()
        mountLog.info("refreshed writability for '\(entries[idx].name)' -> \(writable ? "R/W" : "read-only")")
    }

    /// Re-probe all active mounts. Called when the app returns to foreground
    /// so stale read-only state is corrected.
    func refreshAllWritability() {
        for entry in entries {
            refreshWritability(id: entry.id)
        }
    }

    /// Rename a mount. Stops old symlink, creates new one.
    func rename(id: UUID, to newName: String) throws {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard MountedFolderEntry.isValidMountName(name) else { throw AddError.invalidName }
        guard isNameAvailable(name, excludingId: id) else { throw AddError.nameTaken }
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        let oldName = entries[idx].name
        entries[idx].name = name
        save()
        // Remove old symlink; recreate all.
        removeMountSymlink(name: oldName)
        AIChatViewModel.refreshMountedFolderSymlinks()
        pushExternalMountSnapshot()
    }

    /// Remove a mount. Releases its scope and removes the symlink.
    func remove(id: UUID) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        let entry = entries[idx]

        if let url = activeURLs[id] {
            url.stopAccessingSecurityScopedResource()
        }
        activeURLs.removeValue(forKey: id)
        canonicalMountPaths.removeValue(forKey: id)
        activationStates.removeValue(forKey: id)
        // A late resolve for it still arriving is dropped by commitLate's gate.
        resolveLedger.end(id)
        retryPolicy.forget(id)
        lateCommitted.remove(id)

        removeMountSymlink(name: entry.name)

        entries.remove(at: idx)
        save()
        // Reconcile iSH bind-mount table so the removed entry is unbound.
        pushExternalMountSnapshot()
        // [FIX-261024-07] It may have been the one needing re-authorization.
        NotificationCenter.default.post(name: Self.reauthorizationChanged, object: nil)
        mountLog.info("removed mount '\(entry.name)'")
    }

    /// [FIX-261024-07] Point an existing mount at a freshly picked folder.
    ///
    /// For a mount whose bookmark no longer resolves (new phone, restored
    /// backup). Keeps the entry - id, name, allow-write choice - and replaces
    /// only its bookmark, then activates it the way `add` does, so
    /// /var/minis/mounts/<name> comes back under the same name. Writability
    /// is re-probed off the main thread afterwards (`refreshWritability`).
    func reauthorize(id: UUID, pickedURL: URL) throws {
        guard !waitingForProtectedData else { throw AddError.waitingForUnlock }
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }

        let startedHere = pickedURL.startAccessingSecurityScopedResource()
        defer { if startedHere { pickedURL.stopAccessingSecurityScopedResource() } }
        let bookmark: Data
        do {
            // Security-scoped on macOS, plain on iOS (FileAccessBroker).
            bookmark = try pickedURL.bookmarkData(
                options: FileAccessBroker.creationOptions,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            throw AddError.bookmarkFailed(error.localizedDescription)
        }

        // Drop whatever is left of the old activation. A late resolve of the
        // old bookmark that is still running is handled by commitLate: once
        // this mount is active it cannot commit, and its failure is ignored.
        if let old = activeURLs.removeValue(forKey: id) {
            old.stopAccessingSecurityScopedResource()
        }
        canonicalMountPaths.removeValue(forKey: id)
        activationStates.removeValue(forKey: id)
        retryPolicy.forget(id)
        lateCommitted.remove(id)

        entries[idx].bookmark = bookmark
        save()
        let state = activate(entry: entries[idx])
        refreshWritability(id: id)
        AIChatViewModel.refreshMountedFolderSymlinks()
        pushExternalMountSnapshot()
        NotificationCenter.default.post(name: Self.reauthorizationChanged, object: nil)
        mountLog.info("reauthorized mount '\(entries[idx].name)' [\(id.uuidString.prefix(8))] -> \(pickedURL.lastPathComponent): \(state.isActive ? "active" : "\(state)")")
    }

    // MARK: - Activation

    /// Resolve bookmarks and hold security scopes for all entries. Call once at app launch.
    ///
    /// **Must not block the main thread.** `URL(resolvingBookmarkData:)` for a
    /// bookmark pointing into another app's FileProvider domain (e.g. iCloud
    /// Drive, Obsidian) forwards through `FPDaemonConnection` which makes a
    /// **synchronous XPC call** to the owning FileProvider extension. If that
    /// extension is slow or unresponsive (seen in practice on iOS 26.4.1 with
    /// iCloud Drive vaults), the main thread hangs and iOS kills the app with
    /// 0x8BADF00D after ~20s. We therefore do the resolution on a background
    /// queue and hop back to the main actor to commit scope acquisition and
    /// state. A soft timeout ensures the main actor is never starved even if
    /// the background task itself hangs forever waiting on XPC.
    func activateAll() {
        let snapshot = entries
        mountLog.info("activateAll: \(snapshot.count) entries to resolve")
        guard !snapshot.isEmpty else {
            pushExternalMountSnapshot()
            return
        }
        // [T-headless-mount-activation] Delegate to the awaitable pass so the
        // foreground and headless paths cannot drift apart, and so a headless
        // intent arriving moments later joins THIS pass instead of starting a
        // second resolve of the same bookmarks. Still fire-and-forget for the
        // caller: `.onAppear` must not block the first frame on FileProvider.
        Task { await self.ensureActivated() }
    }

    // MARK: - [T-headless-mount-activation] Awaitable activation

    /// True once an activation pass has finished (successfully or not) in this
    /// process. Guards the fast path in `ensureActivated`.
    private var didCompleteActivationPass = false

    /// In-flight activation, so concurrent callers await one pass instead of
    /// racing several resolves of the same bookmarks.
    private var activationPass: Task<Void, Never>?

    /// Resolve every configured mount and publish the snapshot, RETURNING ONLY
    /// WHEN THAT IS DONE. Safe to call repeatedly and from several callers at
    /// once — the work happens at most once per process.
    ///
    /// Why this exists (issue #335): `activateAll()` is fire-and-forget and is
    /// invoked from the root view's `.onAppear`. A headless AppIntent launch
    /// (`openAppWhenRun = false`, e.g. a Shortcuts automation after the app was
    /// force-quit) never builds that view, so activation never ran at all:
    /// no security scope was acquired, `activeURLs` stayed empty, and
    /// `pushExternalMountSnapshot` therefore dropped every entry through its
    /// `compactMap`. The agent then started against an empty external-mount
    /// snapshot and `/var/minis/mounts/<name>` was missing — while the
    /// bookmarks themselves were on disk the whole time, which is why opening
    /// the app once "fixed" it.
    ///
    /// Bounded by construction: `resolveAndCommit` gives each bookmark at most
    /// `resolveTimeout` (5s) and records `.failed` rather than hanging, and the
    /// resolves run concurrently, so a pass takes at most about 5s however many
    /// mounts there are. (Before [T-mount-resolve-race] a resolve that never
    /// returned kept the pass from finishing at all.) Callers that want a hard
    /// ceiling should use `ensureActivated(timeout:)`.
    func ensureActivated() async {
        if didCompleteActivationPass { return }
        if let existing = activationPass {
            await existing.value
            return
        }
        let snapshot = entries.filter { !$0.isDisabled }
        mountLog.info("ensureActivated: starting pass over \(snapshot.count) entries")
        // The class is @MainActor, so this Task inherits main-actor isolation;
        // `resolveAndCommit` does its own hop to a background queue for the
        // blocking XPC resolve and only comes back here to commit.
        let pass = Task {
            // Resolve CONCURRENTLY, not one after another: the resolves are
            // independent, each does its blocking XPC off the main actor, and
            // one slow FileProvider must not delay the others.
            //
            // [T-mount-resolve-race] An earlier note here said every bookmark
            // takes ~5.0s on an iPhone 11 because of a cold FileProvider. That
            // figure was an artifact of resolveAndCommit's old race, which
            // always waited out its 5s timer (see MountResolveRace); the same
            // device logged "resolved in 5012ms" for local and iCloud folders
            // alike, on every launch.
            await withTaskGroup(of: Void.self) { group in
                for entry in snapshot {
                    // Skip anything a previous partial pass already activated.
                    if self.activeURLs[entry.id] != nil { continue }
                    // [T-mount-late-commit] …and anything whose resolve is still
                    // running; its own (late) result will settle it.
                    if self.resolveLedger.isInFlight(entry.id) { continue }
                    _ = self.resolveLedger.begin(entry.id)
                    self.retryPolicy.noteAttempt(entry.id, now: Date())
                    group.addTask { await Self.resolveAndCommit(entry: entry) }
                }
                await group.waitForAll()
            }
            self.pushExternalMountSnapshot()
            self.didCompleteActivationPass = true
            self.activationPass = nil
            mountLog.info("ensureActivated: pass complete — \(self.activationSummary())")
        }
        activationPass = pass
        await pass.value
    }

    /// [T-mount-retry] Re-resolve mounts that are not active, when the app
    /// comes back to the foreground or the Mount External Folders page opens.
    ///
    /// The launch pass resolves every bookmark once; before this, a mount that
    /// failed there (timed out, resolve error, scope denied, contents
    /// unavailable) stayed missing for the life of the process, because
    /// `didCompleteActivationPass` is set either way and nothing asked again
    /// (GH #452). That flag keeps its meaning - "the launch pass has run" -
    /// because `ensureActivated(timeout:)` waits on it: making it "everything
    /// succeeded" would hold every headless Shortcut run for its full 12 s
    /// whenever one mount is broken.
    ///
    /// Bounded: only after the launch pass, never alongside another pass,
    /// only mounts with no resolve still running (a stuck one is settled by
    /// its late result), and per mount at most `MountRetryPolicy.maxRetries`
    /// times, `minInterval` apart. Event-driven only - no timer, no polling.
    func retryFailedMounts(reason: String) {
        guard didCompleteActivationPass, activationPass == nil, retryPass == nil else { return }
        let now = Date()
        // [FIX-261024-07] A dead bookmark fails the same way every time; it
        // waits for the user to re-select the folder instead.
        let targets = entries.filter {
            !$0.isDisabled
                && activeURLs[$0.id] == nil
                && activationStates[$0.id]?.needsReauthorization != true
                && !resolveLedger.isInFlight($0.id)
                && retryPolicy.allowsRetry($0.id, now: now)
        }
        guard !targets.isEmpty else { return }
        for entry in targets {
            retryPolicy.noteAttempt(entry.id, now: now)
            _ = resolveLedger.begin(entry.id)
        }
        let names = targets.map { "\($0.name)[\(String($0.id.uuidString.prefix(8)))]" }.joined(separator: ", ")
        mountLog.info("retryFailedMounts(\(reason)): re-resolving \(targets.count) inactive mount(s): \(names)")
        retryPass = Task {
            await withTaskGroup(of: Void.self) { group in
                for entry in targets {
                    group.addTask { await Self.resolveAndCommit(entry: entry) }
                }
                await group.waitForAll()
            }
            self.pushExternalMountSnapshot()
            AIChatViewModel.refreshMountedFolderSymlinks()
            self.retryPass = nil
            mountLog.info("retryFailedMounts(\(reason)): done — \(self.activationSummary())")
        }
    }

    /// `ensureActivated()` with a hard ceiling on how long the caller waits.
    ///
    /// The per-bookmark timeout inside `resolveAndCommit` bounds each mount,
    /// but a user with many mounts could still add those up into a delay long
    /// enough to matter for a Shortcut. On expiry this RETURNS rather than
    /// cancelling: the activation pass keeps running in the background and
    /// pushes its snapshot when it lands, so a slow mount still becomes usable
    /// mid-run instead of being abandoned. The agent simply starts without it.
    func ensureActivated(timeout: TimeInterval) async {
        if didCompleteActivationPass { return }
        let started = Date()
        // Start the pass without awaiting it, then wait on the completion flag.
        //
        // The obvious shape — racing `await pass.value` against `Task.sleep`
        // in a task group — does NOT work here and was measured failing: this
        // type is `@MainActor`, so awaiting the activation task keeps handing
        // main-actor turns back to it and the sleep never gets to win. A
        // 0.3s deadline over 1.0s of work returned after 1.03s, i.e. the
        // timeout was silently inert and the caller waited for the full pass
        // anyway. Polling a flag never awaits the work, so the deadline is
        // real (measured 0.32s for the same case).
        Task { await self.ensureActivated() }
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while !didCompleteActivationPass && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)   // 50ms
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        if didCompleteActivationPass {
            mountLog.info("ensureActivated(timeout:) completed in \(ms)ms")
        } else {
            mountLog.warning("ensureActivated(timeout:) gave up after \(ms)ms — agent starts without external mounts; the pass continues in the background")
        }
    }

    /// Resolve a single bookmark on a background queue (off the main thread)
    /// with a soft timeout, then hop to the main actor to commit the result.
    ///
    /// The soft timeout protects us from a hung FileProvider XPC reply: if the
    /// resolver doesn't return within the deadline, we record `.failed` and
    /// move on. The orphaned resolver task will eventually either complete
    /// (harmless — its result is dropped) or remain stuck on mach_msg forever
    /// in a background thread, which does **not** trip the watchdog.
    ///
    /// Implementation note: an earlier version of this used a
    /// `DispatchSemaphore` + a separate timeout queue both reading an
    /// unsynchronized `var result`. That had a data race — on ARM64 the
    /// timeout queue could observe `nil` even after the producer queue had
    /// finished — so mounts would be silently marked `.failed` on cold launch
    /// even when the bookmark resolved instantly. v1.8 shipped that bug; the
    /// user-visible symptom was a mounted folder appearing in `ls` but
    /// `cd` returning ENOENT because the host scope was never acquired and
    /// `pushExternalMountSnapshot` dropped it via `compactMap`. The fix below
    /// uses a single `Task` for the resolve and races it against
    /// `Task.sleep` — the `Result` lives entirely inside one task, so there
    /// is no cross-thread shared mutable state.
    private static func resolveAndCommit(entry: MountedFolderEntry) async {
        let idPrefix = String(entry.id.uuidString.prefix(8))
        let started = Date()
        mountLog.info("resolveAndCommit '\(entry.name)' [\(idPrefix)] start — bookmark=\(entry.bookmark.count)B")
        // [T-mount-resolve-race] Resolve on a detached task, waiting at most
        // `resolveTimeout`, and return the moment either side is done. The
        // previous shape raced the resolve against a detached 5s sleep inside
        // a task group; a group waits for all of its children, and neither a
        // detached task nor `await task.value` responds to `cancelAll()`. So
        // every mount waited the full 5s even when its resolve took 50ms, and
        // a resolve that never returned (a hung FileProvider XPC) held the
        // whole activation pass forever - no snapshot was pushed for ANY
        // mount (GH #452). `URL(resolvingBookmarkData:)` is a synchronous XPC
        // call and cannot be cancelled; a resolve that loses the race keeps
        // running in the background and its outcome reaches `late`.
        let outcome = await MountResolveRace.run(timeout: Self.resolveTimeout, work: { () throws -> (URL, Bool) in
            var stale = false
            let u = try URL(
                resolvingBookmarkData: entry.bookmark,
                options: FileAccessBroker.resolutionOptions,
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
            return (u, stale)
        }, late: { late in
            // [T-mount-late-commit] The resolve finished after its timeout.
            Task { @MainActor in MountedFoldersManager.shared.commitLate(entry: entry, outcome: late) }
        })

        let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
        await MainActor.run {
            let manager = MountedFoldersManager.shared
            if case .timedOut = outcome {
                // Still in flight: the resolve keeps running and commitLate
                // settles it (and clears the ledger) when it returns.
            } else {
                manager.resolveLedger.end(entry.id)
            }
            // Entry may have been removed while we were resolving — bail out.
            guard manager.entries.contains(where: { $0.id == entry.id }) else {
                mountLog.info("resolveAndCommit '\(entry.name)' [\(idPrefix)] skipped — entry removed during resolve (elapsed=\(elapsedMs)ms)")
                return
            }
            guard manager.activeURLs[entry.id] == nil else {
                mountLog.info("resolveAndCommit '\(entry.name)' [\(idPrefix)] skipped — already active (elapsed=\(elapsedMs)ms)")
                return
            }

            switch outcome {
            case .timedOut:
                let msg = "resolve timed out after 5s (FileProvider unresponsive)"
                manager.activationStates[entry.id] = .failed(msg)
                mountLog.warning("activate '\(entry.name)' [\(idPrefix)] \(msg) (elapsed=\(elapsedMs)ms)")
            case .failed(let error, _):
                manager.recordResolveFailure(entry.id, error: error)
                mountLog.warning("activate '\(entry.name)' [\(idPrefix)] resolve failed: \(MountActivationSummary.errorDetail(error)) (elapsed=\(elapsedMs)ms)\(MountBookmarkFailure.classify(error) == .needsReauthorization ? " - bookmark is dead, needs re-authorization (not retried)" : "")")
            case .resolved(let (url, stale), let resolveMs):
                // [T-mount-activation-log] The resolve's own time; before
                // [T-mount-resolve-race] this line reported the 5s wait.
                mountLog.info("resolveAndCommit '\(entry.name)' [\(idPrefix)] resolved in \(resolveMs)ms (waited \(elapsedMs)ms) stale=\(stale) -> \(url.path)")
                manager.lateCommitted.remove(entry.id)
                manager.commitResolved(entry: entry, url: url, stale: stale)
            }
        }
    }

    /// [T-mount-late-commit] A resolve that lost to its timeout has returned.
    /// A success is committed like an on-time one (scope, state, snapshot,
    /// symlinks) unless the entry was removed or something else activated it
    /// meanwhile - the same gate on the main actor, so a late result and a
    /// retry can never both commit. Before this, the result was dropped and
    /// the mount stayed empty for the life of the process.
    fileprivate func commitLate(entry: MountedFolderEntry, outcome: MountResolveOutcome<(URL, Bool)>) {
        resolveLedger.end(entry.id)
        let idPrefix = String(entry.id.uuidString.prefix(8))
        switch outcome {
        case .resolved(let (url, stale), let ms):
            guard MountResolveLedger.mayCommit(entryExists: entries.contains(where: { $0.id == entry.id }), isActive: activeURLs[entry.id] != nil) else {
                mountLog.info("resolveAndCommit '\(entry.name)' [\(idPrefix)] late result after \(ms)ms not committed — entry removed or already active")
                return
            }
            mountLog.info("resolveAndCommit '\(entry.name)' [\(idPrefix)] late-committed after \(ms)ms stale=\(stale) -> \(url.path)")
            commitResolved(entry: entry, url: url, stale: stale)
            if activeURLs[entry.id] != nil { lateCommitted.insert(entry.id) }
            pushExternalMountSnapshot()
            AIChatViewModel.refreshMountedFolderSymlinks()
        case .failed(let error, let ms):
            mountLog.warning("resolveAndCommit '\(entry.name)' [\(idPrefix)] late resolve failed after \(ms)ms: \(MountActivationSummary.errorDetail(error))")
            if activeURLs[entry.id] == nil, entries.contains(where: { $0.id == entry.id }) {
                recordResolveFailure(entry.id, error: error)
            }
        case .timedOut:
            break
        }
    }

    /// [T-mount-activation-log] "a/b active — Name[id8]=state, …" for the end
    /// of a pass. Names and id prefixes only; no paths, no bookmark data.
    private func activationSummary() -> String {
        MountActivationSummary.line(entries.map { entry in
            let kind: MountActivationSummary.Kind
            if activeURLs[entry.id] != nil {
                kind = lateCommitted.contains(entry.id) ? .lateCommitted : .active
            } else if resolveLedger.isInFlight(entry.id) {
                kind = .timedOut   // timed out; the resolve is still running
            } else {
                switch activationStates[entry.id] {
                case .failed(let msg)?: kind = msg.contains("timed out") ? .timedOut : .failed
                case .permissionDenied?: kind = .scopeDenied
                case .contentsUnavailable?: kind = .contentsUnavailable
                case .stale?: kind = .stale
                case .needsReauthorization?: kind = .needsReauthorization
                case .active?: kind = .active
                case nil: kind = .notAttempted
                }
            }
            return (entry.name, String(entry.id.uuidString.prefix(8)), kind)
        })
    }

    /// Longest wait for one bookmark resolve before it is reported as timed
    /// out (the resolve itself keeps running; see `MountResolveRace`).
    static let resolveTimeout: TimeInterval = 5

    /// Main-actor tail of `resolveAndCommit`: start the security scope, record
    /// state, and optionally refresh a stale bookmark.
    private func commitResolved(entry: MountedFolderEntry, url: URL, stale: Bool) {
        let idPrefix = String(entry.id.uuidString.prefix(8))
        // Turned off while its resolve was running (on time or late).
        if entries.first(where: { $0.id == entry.id })?.isDisabled == true { return }
        guard url.startAccessingSecurityScopedResource() else {
            activationStates[entry.id] = .permissionDenied
            mountLog.warning("activate '\(entry.name)' [\(idPrefix)] scope denied for \(url.path) — bookmark resolved but startAccessingSecurityScopedResource() returned false")
            return
        }
        activeURLs[entry.id] = url

        if stale {
            if let refreshed = try? url.bookmarkData(
                options: FileAccessBroker.creationOptions,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ), let idx = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[idx].bookmark = refreshed
                save()
                mountLog.info("refreshed stale bookmark for '\(entry.name)' [\(idPrefix)]")
            } else {
                activationStates[entry.id] = .stale
                mountLog.warning("activate '\(entry.name)' [\(idPrefix)] bookmark stale and refresh failed")
                return
            }
        }

        activationStates[entry.id] = .active(resolvedURL: url)
        cacheCanonicalPath(for: entry.id, url: url)
        retryPolicy.noteSuccess(entry.id)
        mountLog.info("activated '\(entry.name)' [\(idPrefix)] -> \(url.path) (stale=\(stale))")

        // Eagerly check whether the host path's contents are actually
        // materialized. Third-party FileProvider extensions (NutStore,
        // Aliyun Drive, etc.) evict placeholders while the app is backgrounded,
        // so resolve+scope-acquire can both succeed while stat() returns
        // ENOENT — leaving us with a "valid" URL pointing at nothing. If
        // we push that to the iSH coordinator the bind mount succeeds at
        // the API level but shell reads come back empty.
        ensureContentsMaterialized(entry: entry, url: url, idPrefix: idPrefix)
    }

    /// Probe the resolved URL with stat(); if ENOENT, attempt to materialize
    /// the evicted FileProvider placeholder (see `materialize`). On completion
    /// either (a) keep .active and let the next pushExternalMountSnapshot
    /// include this mount, or (b) downgrade to .contentsUnavailable + drop
    /// from activeURLs so the iSH coordinator doesn't try to bind an empty
    /// path.
    ///
    /// The initial stat() is done INSIDE the detached task, not on the main
    /// actor. stat() on an evicted FileProvider path can, for some provider
    /// implementations, fall through to a synchronous XPC round-trip to the
    /// extension — running that on the main actor risks the same hang the
    /// rest of this file goes out of its way to avoid (see resolveAndCommit's
    /// background-resolve rationale). Happy-path local folders still resolve
    /// in microseconds, just off the main actor.
    private func ensureContentsMaterialized(entry: MountedFolderEntry, url: URL, idPrefix: String) {
        let id = entry.id
        let name = entry.name
        Task.detached(priority: .userInitiated) {
            var st = stat()
            if stat(url.path, &st) == 0 {
                // Happy path — placeholder is materialized, nothing to do.
                return
            }
            let initialErrno = errno
            mountLog.warning("activate '\(name)' [\(idPrefix)] host path stat() failed errno=\(initialErrno) (\(String(cString: strerror(initialErrno)))) — attempting materialization")

            let materialized = await Self.materialize(url: url, idPrefix: idPrefix, deadlineNanos: 10 * 1_000_000_000)
            await MainActor.run {
                let manager = MountedFoldersManager.shared
                guard manager.entries.contains(where: { $0.id == id }) else { return }
                if materialized {
                    mountLog.info("activate '\(name)' [\(idPrefix)] materialization OK — content now reachable, pushing snapshot")
                    // Re-push so the coordinator now sees a working host path.
                    manager.pushExternalMountSnapshot()
                } else {
                    mountLog.warning("activate '\(name)' [\(idPrefix)] materialization timed out — marking contentsUnavailable. User needs to open Files.app to wake the provider.")
                    manager.activationStates[id] = .contentsUnavailable
                    // Drop from activeURLs so the next push excludes this
                    // entry — better to surface "unavailable" than to bind
                    // an empty path and let the shell return nothing.
                    if let dropped = manager.activeURLs.removeValue(forKey: id) {
                        dropped.stopAccessingSecurityScopedResource()
                    }
                    manager.canonicalMountPaths.removeValue(forKey: id)
                    manager.pushExternalMountSnapshot()
                }
            }
        }
    }

    /// Attempt to materialize a FileProvider-backed path that resolved to a
    /// valid URL but whose contents were evicted while the app was
    /// backgrounded. Tries, in order, within a single `deadlineNanos` budget:
    ///   1. NSFileCoordinator coordinated read (the documented trigger)
    ///   2. NSFileProviderManager.signalEnumerator on the owning domain
    ///      (asks a sleepy third-party provider to re-enumerate / re-stage)
    ///   3. poll stat() every 250ms until the path appears or the deadline
    ///      hits — providers materialize asynchronously after signaling
    /// Returns true as soon as stat() succeeds; false if the whole budget
    /// elapses. Never blocks the caller longer than the deadline.
    private static func materialize(url: URL, idPrefix: String, deadlineNanos: UInt64) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + deadlineNanos

        func reachable() -> Bool {
            var st = stat()
            return stat(url.path, &st) == 0
        }

        // 1. NSFileCoordinator — synchronous, cheap, works for well-behaved
        //    providers (iCloud Drive etc.). Run off the main thread.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var coordErr: NSError?
                NSFileCoordinator().coordinate(readingItemAt: url,
                                               options: [.withoutChanges],
                                               error: &coordErr) { _ in }
                if let e = coordErr {
                    mountLog.warning("materialize [\(idPrefix)] NSFileCoordinator error: \(e.localizedDescription)")
                }
                cont.resume()
            }
        }
        if reachable() {
            mountLog.info("materialize [\(idPrefix)] reachable after NSFileCoordinator")
            return true
        }

        // 2. NSFileProviderManager.signalEnumerator — find the domain that
        //    owns this URL and nudge it to re-stage. Third-party providers
        //    (e.g. "Shu Files") often need this explicit poke after relaunch
        //    because they don't keep placeholders alive across app launches.
        if let domain = await Self.domainForURL(url) {
            if let mgr = NSFileProviderManager(for: domain) {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    mgr.signalEnumerator(for: .rootContainer) { error in
                        if let error {
                            mountLog.warning("materialize [\(idPrefix)] signalEnumerator error: \(error.localizedDescription)")
                        } else {
                            mountLog.info("materialize [\(idPrefix)] signalEnumerator sent to domain '\(domain.displayName)'")
                        }
                        cont.resume()
                    }
                }
            } else {
                mountLog.warning("materialize [\(idPrefix)] NSFileProviderManager(for:) returned nil for domain '\(domain.displayName)'")
            }
        } else {
            mountLog.warning("materialize [\(idPrefix)] no FileProvider domain matched url — cannot signal")
        }

        // 3. Poll stat() until the path appears or the deadline hits.
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if reachable() {
                mountLog.info("materialize [\(idPrefix)] reachable after signal + poll")
                return true
            }
            try? await Task.sleep(nanoseconds: 250 * 1_000_000)
        }
        mountLog.warning("materialize [\(idPrefix)] gave up after \(deadlineNanos / 1_000_000_000)s")
        return false
    }

    /// Find the NSFileProviderDomain whose backing storage contains `url`.
    /// FileProvider URLs live under each domain's
    /// `…/File Provider Storage/<domain-id>/…`, so we match the domain whose
    /// identifier appears as a path component. Returns nil for non-FileProvider
    /// URLs (e.g. plain on-device folders) or when enumeration fails.
    private static func domainForURL(_ url: URL) async -> NSFileProviderDomain? {
        let domains: [NSFileProviderDomain] = await withCheckedContinuation { cont in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error {
                    mountLog.warning("domainForURL getDomains error: \(error.localizedDescription)")
                }
                cont.resume(returning: domains)
            }
        }
        let comps = Set(url.pathComponents)
        for d in domains {
            // Match by domain identifier appearing in the path. The raw
            // identifier is the hex segment under "File Provider Storage".
            if comps.contains(d.identifier.rawValue) {
                return d
            }
        }
        // Fallback: some providers nest content under a base path that
        // contains the identifier as a substring of a longer component.
        for d in domains where url.path.contains(d.identifier.rawValue) {
            return d
        }
        return nil
    }

    /// Build the current external-mount snapshot, write it to the shared
    /// storage read by the iSH execution coordinator, and ask the coordinator
    /// to apply it immediately (no-op if the kernel isn't booted yet —
    /// performMount will pick up the snapshot on the next session mount).
    func pushExternalMountSnapshot() {
        var droppedNames: [String] = []
        let snapshot: [ISHExecutionCoordinator.ExternalMountSpec] = entries.compactMap { entry in
            guard let url = activeURLs[entry.id] else {
                let state = activationStates[entry.id].map { "\($0)" } ?? "nil"
                droppedNames.append("\(entry.name)[\(String(entry.id.uuidString.prefix(8)))]:state=\(state)")
                return nil
            }
            let linuxDir = "\(AIChatViewModel.minisMountsLinuxDir)/\(entry.name)"
            // Effective writable = source is actually writable AND user allows it.
            return ISHExecutionCoordinator.ExternalMountSpec(
                linuxDir: linuxDir,
                hostPath: url.path,
                readOnly: !entry.effectiveWritable
            )
        }
        if droppedNames.isEmpty {
            mountLog.info("pushExternalMountSnapshot: \(snapshot.count) active / \(entries.count) total")
        } else {
            mountLog.warning("pushExternalMountSnapshot: \(snapshot.count) active / \(entries.count) total — dropped (no activeURL): \(droppedNames.joined(separator: ", "))")
        }
        // [MOUNT-DIAG] Snapshot contents at push time, so we can correlate
        // with the coordinator-side apply log. Each line includes whether the
        // host path is currently reachable from this process — distinguishes
        // "scope held + readable" from "scope held but XPC unresponsive" from
        // "scope dropped".
        //
        // **Runs off the main thread.** This whole loop exists only to emit a
        // log line, but `stat()` on a mount backed by a network share or
        // another app's FileProvider is a synchronous XPC round-trip to the
        // owning provider — on a slow or unreachable volume it parks the
        // calling thread. This type is `@MainActor`, and several callers reach
        // here from a detached task's `MainActor.run` tail (activateAll's
        // completion, ensureContentsMaterialized), so the block landed on the
        // main thread and tripped the 10s scene-update watchdog → SIGKILL
        // (0x8BADF00D). Nothing below depends on these values, so deferring
        // them is free.
        let diagSnapshot = snapshot
        Task.detached(priority: .utility) {
            for (i, s) in diagSnapshot.enumerated() {
                var st = stat()
                let rc = stat(s.hostPath, &st)
                // Capture errno immediately — any intervening call can clobber it.
                let err = errno
                if rc == 0 {
                    mountLog.info("MOUNT-DIAG push [\(i)] \(s.linuxDir) -> \(s.hostPath) ro=\(s.readOnly) hostStat=OK mode=0o\(String(st.st_mode & 0o777, radix: 8))")
                } else {
                    let errStr = String(cString: strerror(err))
                    mountLog.warning("MOUNT-DIAG push [\(i)] \(s.linuxDir) -> \(s.hostPath) ro=\(s.readOnly) hostStat=FAILED errno=\(err) (\(errStr))")
                }
            }
        }
        // Synchronous write to the thread-safe shared storage — visible to
        // performMount immediately, no actor hop required.
        ISHExecutionCoordinator.setExternalMountSnapshot(snapshot)
        // Also ask the coordinator to reconcile now (async, no-op if not booted).
        Task { await ISHExecutionCoordinator.shared.applyExternalMountSnapshot() }
    }

    /// [FEAT-261026-15] Takes an active mount out of the guest without
    /// forgetting it - on the Mac its volume is being ejected or the folder
    /// went to the Trash. The entry stays, shown as unavailable, and
    /// `retryFailedMounts` brings it back once the folder is there again.
    func deactivate(id: UUID, reason: String) {
        guard let url = activeURLs.removeValue(forKey: id) else { return }
        url.stopAccessingSecurityScopedResource()
        canonicalMountPaths.removeValue(forKey: id)
        activationStates[id] = .contentsUnavailable
        mountLog.info("deactivated [\(id.uuidString.prefix(8))]: \(reason)")
        pushExternalMountSnapshot()
        AIChatViewModel.refreshMountedFolderSymlinks()
    }

    /// Re-activate a single entry (used on add and manual reauth).
    @discardableResult
    func activate(entry: MountedFolderEntry) -> MountActivationState {
        // Turned off by the user: stays out of the guest.
        if entry.isDisabled { return .contentsUnavailable }
        // If already active with a URL, skip.
        if let existing = activeURLs[entry.id] {
            let state = MountActivationState.active(resolvedURL: existing)
            activationStates[entry.id] = state
            return state
        }

        var stale = false
        let url: URL
        do {
            url = try URL(
                resolvingBookmarkData: entry.bookmark,
                options: FileAccessBroker.resolutionOptions,
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
        } catch {
            recordResolveFailure(entry.id, error: error)
            mountLog.warning("activate '\(entry.name)' resolve failed: \(MountActivationSummary.errorDetail(error))")
            return activationStates[entry.id] ?? .failed(error.localizedDescription)
        }

        guard url.startAccessingSecurityScopedResource() else {
            let state = MountActivationState.permissionDenied
            activationStates[entry.id] = state
            mountLog.warning("activate '\(entry.name)' scope denied")
            return state
        }

        activeURLs[entry.id] = url

        if stale {
            // Try to refresh the bookmark transparently.
            if let refreshed = try? url.bookmarkData(
                options: FileAccessBroker.creationOptions,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ), let idx = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[idx].bookmark = refreshed
                save()
                mountLog.info("refreshed stale bookmark for '\(entry.name)'")
            } else {
                activationStates[entry.id] = .stale
                return .stale
            }
        }

        let state = MountActivationState.active(resolvedURL: url)
        activationStates[entry.id] = state
        cacheCanonicalPath(for: entry.id, url: url)
        mountLog.info("activated '\(entry.name)' -> \(url.path)")
        return state
    }

    /// Resolve `url`'s canonical path off the main thread and memoize it.
    /// Seeds the cache with the unresolved path immediately so callers have
    /// something usable before the background resolve lands — for the common
    /// case where the mount root contains no symlinks the two are identical.
    private func cacheCanonicalPath(for id: UUID, url: URL) {
        canonicalMountPaths[id] = url.standardized.path
        Task.detached(priority: .utility) {
            let canonical = url.resolvingSymlinksInPath().standardized.path
            await MainActor.run {
                let manager = MountedFoldersManager.shared
                // Only store if the mount is still active — it may have been
                // removed or deactivated while we were resolving.
                guard manager.activeURLs[id] != nil else { return }
                manager.canonicalMountPaths[id] = canonical
            }
        }
    }

    /// Returns the resolved host URL for a mount, if currently active.
    /// [FIX-261019-19] True while this mount has not been resolved yet in this
    /// process (no activation state) or its resolve is still running - i.e.
    /// "unknown yet", not "failed". The /var/minis/mounts link reconcile must
    /// leave such a mount's link alone.
    func isActivationPending(_ id: UUID) -> Bool {
        activationStates[id] == nil || resolveLedger.isInFlight(id)
    }

    func resolvedURL(for id: UUID) -> URL? {
        activeURLs[id]
    }

    /// Canonical (symlink-resolved, standardized) host path for an active
    /// mount. Precomputed at activation — safe to call on the main thread,
    /// unlike `resolvedURL(for:)?.resolvingSymlinksInPath()`.
    func canonicalPath(for id: UUID) -> String? {
        canonicalMountPaths[id]
    }

    /// Returns the resolved host URL for a mount by name.
    func resolvedURL(forName name: String) -> URL? {
        guard let entry = entries.first(where: { $0.name == name }) else { return nil }
        return activeURLs[entry.id]
    }

    /// Returns the entry matching a fakefs symlink path (`/var/minis/mounts/<name>/...`).
    /// Useful for FileBrowserView to decide whether to use NSFileCoordinator.
    func entryForLinuxPath(_ linuxPath: String) -> MountedFolderEntry? {
        let prefix = AIChatViewModel.minisMountsLinuxDir + "/"
        guard linuxPath.hasPrefix(prefix) else { return nil }
        let rest = String(linuxPath.dropFirst(prefix.count))
        let name = rest.split(separator: "/", maxSplits: 1).first.map(String.init) ?? rest
        return entries.first { $0.name == name }
    }

    // MARK: - Symlink helpers

    /// Build a user-friendly source display for a picked folder URL.
    ///
    /// iCloud Drive app containers are nested as:
    ///     .../Mobile Documents/iCloud~<team>~<app>/Documents/[<subpath>]
    ///
    /// So the raw `lastPathComponent` is often literally "Documents" with no
    /// hint about which app the folder belongs to. This helper detects the
    /// pattern and produces a breadcrumb like "obsidian › Documents" instead.
    nonisolated static func humanReadableSourceName(for url: URL) -> String {
        let components = url.pathComponents
        // Find the iCloud container segment ("iCloud~md~obsidian" etc.) in
        // the path, then join everything from it onwards with a separator.
        if let idx = components.lastIndex(where: { $0.hasPrefix("iCloud~") }) {
            // Use just the app slug from the container name for readability:
            // "iCloud~md~obsidian" → "obsidian"
            let containerName = components[idx]
            let appSlug = containerName.split(separator: "~").last.map(String.init) ?? containerName
            let tail = components.dropFirst(idx + 1).joined(separator: " › ")
            if tail.isEmpty {
                return appSlug
            }
            return "\(appSlug) › \(tail)"
        }
        // Non-iCloud path — fall back to the last component.
        return url.lastPathComponent
    }

    /// Probe whether we can write to the given folder URL. The caller must
    /// currently hold a security scope for the URL (e.g. immediately after
    /// the document picker callback, or during `add()`).
    ///
    /// Strategy: try to create a tiny hidden probe file; if creation succeeds,
    /// delete it and report writable. Uses NSFileCoordinator so providers
    /// (iCloud Drive, Dropbox, Working Copy, etc.) see a coordinated write.
    nonisolated static func probeWritable(at url: URL) -> Bool {
        let probe = url.appendingPathComponent(".minis-probe-\(UUID().uuidString)")
        var coordError: NSError?
        var succeeded = false
        NSFileCoordinator().coordinate(
            writingItemAt: probe,
            options: .forReplacing,
            error: &coordError
        ) { target in
            do {
                try Data().write(to: target, options: .atomic)
                succeeded = true
                try? FileManager.default.removeItem(at: target)
            } catch {
                succeeded = false
            }
        }
        if coordError != nil { return false }
        return succeeded
    }

    /// Remove the fakefs symlink for a mount by name. Safe to call when it doesn't exist.
    private func removeMountSymlink(name: String) {
        let dataPath = RootfsManager.shared.dataPath
        let linkPath = dataPath
            .appendingPathComponent("var/minis/mounts", isDirectory: true)
            .appendingPathComponent(name)
        var lstatBuf = stat()
        if lstat(linkPath.path, &lstatBuf) == 0 {
            unlink(linkPath.path)
        }
    }
}

// BEGIN MountResolveRace
/// [T-mount-resolve-race] Outcome of one bookmark resolve. `ms` is how long
/// the resolve itself took.
enum MountResolveOutcome<T> {
    case resolved(T, ms: Int)
    case failed(Error, ms: Int)
    case timedOut

    /// One word for logs, never the value itself.
    var logKind: String {
        switch self {
        case .resolved(_, let ms): return "resolved in \(ms)ms"
        case .failed(let e, let ms):
            let ns = e as NSError
            return "failed in \(ms)ms (\(ns.domain) \(ns.code))"
        case .timedOut: return "timed out"
        }
    }
}

/// Runs a blocking resolve on a detached task and waits for it at most
/// `timeout`, returning as soon as EITHER the work finishes or the timeout
/// passes. Neither side waits for the other: the timer is cancelled when the
/// work wins, and work that loses keeps running (a synchronous XPC cannot be
/// cancelled) and hands its outcome to `late` instead.
///
/// GH #452: the earlier task-group race always waited for both sides, so
/// every resolve took at least the full timeout, and a hung resolve never
/// returned at all.
enum MountResolveRace {
    /// Exactly one of the two sides gets to answer.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }

    static func run<T>(
        timeout: TimeInterval,
        work: @escaping @Sendable () throws -> T,
        late: @escaping @Sendable (MountResolveOutcome<T>) -> Void
    ) async -> MountResolveOutcome<T> {
        let once = Once()
        return await withCheckedContinuation { (cont: CheckedContinuation<MountResolveOutcome<T>, Never>) in
            let timer = Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                if Task.isCancelled { return }
                if once.claim() { cont.resume(returning: .timedOut) }
            }
            Task.detached(priority: .userInitiated) {
                let started = DispatchTime.now().uptimeNanoseconds
                func elapsed() -> Int { Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000) }
                let outcome: MountResolveOutcome<T>
                do {
                    let value = try work()
                    outcome = .resolved(value, ms: elapsed())
                } catch {
                    outcome = .failed(error, ms: elapsed())
                }
                if once.claim() {
                    timer.cancel()
                    cont.resume(returning: outcome)
                } else {
                    late(outcome)
                }
            }
        }
    }
}
// END MountResolveRace

// BEGIN MountResolveLedger
/// [T-mount-late-commit] Which mounts have a bookmark resolve still running,
/// and the one rule for committing a resolved URL. Used only on the main
/// actor.
struct MountResolveLedger {
    private(set) var inFlight: Set<UUID> = []

    /// False if a resolve for `id` is already running.
    mutating func begin(_ id: UUID) -> Bool { inFlight.insert(id).inserted }
    mutating func end(_ id: UUID) { inFlight.remove(id) }
    func isInFlight(_ id: UUID) -> Bool { inFlight.contains(id) }

    /// A resolved URL may be committed only for an entry that still exists
    /// and is not already active - whichever result (on time, late, retry)
    /// gets there first wins, and the rest are no-ops.
    static func mayCommit(entryExists: Bool, isActive: Bool) -> Bool {
        entryExists && !isActive
    }
}
// END MountResolveLedger

// BEGIN MountRetryPolicy
/// [T-mount-retry] How often a mount that failed to activate may be resolved
/// again. Keeps a FileProvider that keeps failing from turning foreground
/// bounces into a retry storm.
struct MountRetryPolicy {
    /// Least time between two resolves of the same mount.
    static let minInterval: TimeInterval = 10
    /// Retries per mount per process, after the launch pass.
    static let maxRetries = 5

    private var lastAttempt: [UUID: Date] = [:]
    private var retries: [UUID: Int] = [:]

    /// A resolve of `id` started (the launch pass or a retry).
    mutating func noteAttempt(_ id: UUID, now: Date) {
        if lastAttempt[id] != nil { retries[id, default: 0] += 1 }
        lastAttempt[id] = now
    }

    func allowsRetry(_ id: UUID, now: Date) -> Bool {
        guard retries[id, default: 0] < Self.maxRetries else { return false }
        guard let last = lastAttempt[id] else { return true }
        return now.timeIntervalSince(last) >= Self.minInterval
    }

    /// The mount activated: if it fails again later, it gets a fresh budget.
    mutating func noteSuccess(_ id: UUID) { retries[id] = nil }

    /// The mount was removed.
    mutating func forget(_ id: UUID) {
        lastAttempt[id] = nil
        retries[id] = nil
    }
}
// END MountRetryPolicy

// BEGIN MountActivationSummary
/// [T-mount-activation-log] Log text for mount activation: the one-line
/// per-pass summary and an error's description with its domain and code.
enum MountActivationSummary {
    enum Kind: String {
        case active
        case lateCommitted = "late-committed"
        case timedOut = "timed out"
        case failed
        case scopeDenied = "scope denied"
        case contentsUnavailable = "contents unavailable"
        case stale
        case needsReauthorization = "needs re-authorization"
        case notAttempted = "not attempted"
    }

    /// "2/6 active — Notes[1EF56943]=active, Vault[D5C1BB24]=late-committed, …"
    static func line(_ items: [(name: String, id: String, kind: Kind)]) -> String {
        let active = items.filter { $0.kind == .active || $0.kind == .lateCommitted }.count
        let head = "\(active)/\(items.count) active"
        guard !items.isEmpty else { return head }
        return head + " — " + items.map { "\($0.name)[\($0.id)]=\($0.kind.rawValue)" }.joined(separator: ", ")
    }

    /// "The file doesn't exist. (NSCocoaErrorDomain 260)"
    static func errorDetail(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.localizedDescription) (\(ns.domain) \(ns.code))"
    }
}
// END MountActivationSummary

// BEGIN MountBookmarkFailure
/// [FIX-261024-07] Whether a failed bookmark resolve is worth retrying.
///
/// After moving to a new phone or restoring a backup, a security-scoped
/// bookmark made on the old device fails in a few milliseconds with
/// NSCocoaErrorDomain 257 ("no permission") on every resolve. Retrying that on
/// each launch and foreground can never succeed; the folder has to be picked
/// again. A timeout or any other error may be a provider that is slow or still
/// syncing, so it stays retryable.
enum MountBookmarkFailure: Equatable {
    case needsReauthorization
    case retryable

    /// NSFileReadNoPermissionError (257): access was never granted on this
    /// device. NSFileReadCorruptFileError (259): the bookmark data is not
    /// readable. Neither changes by trying again. NSFileReadNoSuchFileError
    /// (260) is deliberately left retryable: right after a restore, an iCloud
    /// folder may simply not have arrived yet.
    static let deadCocoaCodes: Set<Int> = [257, 259]

    static func classify(_ error: Error) -> MountBookmarkFailure {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, deadCocoaCodes.contains(ns.code) {
            return .needsReauthorization
        }
        return .retryable
    }
}
// END MountBookmarkFailure
