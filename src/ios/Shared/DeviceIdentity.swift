import Foundation
import Security

private let logger = AppLogger(category: "DeviceIdentity")

/// Stable device identity persisted in Keychain (survives app reinstall).
/// Used for per-device CKRecordZone naming in iCloud sync.
enum DeviceIdentity {
    private static let keychainService = "com.openminis.app.device"
    private static let keychainAccount = "deviceId"
    /// [T-icloud-device-retire-old-id] Last id this install used (UserDefaults
    /// outlives the ThisDeviceOnly keychain item across reinstalls).
    private static let previousIdKey = "deviceIdentity.previousId"
    /// An id that was replaced and still needs its cloud record retired.
    /// Consumed once by SyncV2Bootstrap.
    private static let retiredIdKey = "deviceIdentity.retiredId"
    static func takeRetiredDeviceId() -> String? {
        let v = UserDefaults.standard.string(forKey: retiredIdKey)
        if v != nil { UserDefaults.standard.removeObject(forKey: retiredIdKey) }
        return v
    }

    /// Stable UUID for this device, persisted in Keychain.
    ///
    /// [T-ios-deviceid-blank-ckrecordid-crash] The Keychain value is VALIDATED, not
    /// merely unwrapped. `readKeychain()` returns any UTF-8-decodable payload, so a
    /// zero-length or whitespace-only item decodes to `Optional("")` — non-nil, so
    /// the old `if let` accepted it and skipped UUID generation entirely.
    ///
    /// That empty id then flowed straight into
    /// `CKRecord.ID(recordName: DeviceIdentity.deviceId, …)` in
    /// `CloudSyncEngine.queueDeviceRecord()`, which is the ONE CKRecord.ID
    /// construction site with neither a pre-check nor an ObjC try/catch. CloudKit
    /// raises NSInvalidArgumentException on an empty recordName, and an ObjC
    /// exception crossing Swift frames is uncatchable — it reaches objc_terminate
    /// and aborts. Field signature: SIGABRT on the main thread right after
    /// foregrounding (the 180s foreground sync timer and the CloudKit
    /// accountChange handler both call queueDeviceRecord from a @MainActor Task),
    /// and it stopped when the user turned iCloud sync off.
    ///
    /// Trimming before the emptiness test matters: a stray newline written by an
    /// older build (or a partially-restored Keychain item) yields a name that is
    /// non-empty but still illegal, so " \n" must regenerate too rather than be
    /// stored as an id.
    /// [T-ios-reboot-keychain-identity-rotation] MEMOIZED, not a `static let`.
    ///
    /// The old `static let` conflated "the Keychain has no id" with "the Keychain
    /// could not be read right now", and those have opposite correct responses.
    /// After a reboot iOS can relaunch this app in the background BEFORE first
    /// unlock (BGTask / CloudKit push / location session). The item is stored
    /// `AfterFirstUnlockThisDeviceOnly`, so in that window `SecItemCopyMatching`
    /// returns `errSecInteractionNotAllowed` (-25308) rather than
    /// `errSecItemNotFound`. The old code read that as "nothing stored", minted a
    /// fresh UUID, and — because `writeKeychain` deletes before adding —
    /// OVERWROTE the real identity. A `static let` then froze the wrong value for
    /// the whole process lifetime.
    ///
    /// The consequence is not cosmetic: `zoneName` is `"device-\(deviceId)"`, so a
    /// rotated id points the engine at a brand-new, empty CKRecordZone. The
    /// device's real zone is orphaned, `queueDeviceRecord` registers a duplicate
    /// device, and every `$0.id != DeviceIdentity.deviceId` filter in
    /// CloudSyncEngine starts treating this device's own records as a peer's.
    ///
    /// So: only mint-and-persist when the Keychain positively reports the item is
    /// absent. When it is merely unreadable, return an ephemeral id WITHOUT
    /// writing it, and do not memoize — the next call after unlock re-reads and
    /// gets the real one. Callers that must not act on a provisional identity can
    /// check `isProvisional`.
    static var deviceId: String {
        lock.lock()
        if let cached = _cachedDeviceId {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let outcome = readKeychainDetailed()
        switch outcome {
        case .found(let raw):
            UserDefaults.standard.set(raw.trimmingCharacters(in: .whitespacesAndNewlines), forKey: previousIdKey)
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                lock.lock(); _cachedDeviceId = trimmed; lock.unlock()
                return trimmed
            }
            // [T-ios-deviceid-blank-ckrecordid-crash] Stored but blank/corrupt: a
            // zero-length or whitespace-only payload decodes to a non-nil String,
            // so it used to pass an `if let` and reach
            // `CKRecord.ID(recordName:)`, which raises an uncatchable ObjC
            // NSInvalidArgumentException on an empty name. Regenerate; trimming
            // before the test is what makes a stray "\n" from an older build
            // regenerate too instead of being stored as an id.
            fallthrough
        case .absent:
            let newId = UUID().uuidString
            writeKeychain(newId)
            lock.lock(); _cachedDeviceId = newId; lock.unlock()
            // [T-icloud-device-retire-old-id] The keychain item is ThisDeviceOnly
            // and dies with an uninstall, so a reinstall lands here and mints a
            // fresh id — leaving the OLD SyncDeviceV2 record on every peer as a
            // permanent ghost (nothing ever deleted it). Remember ids in
            // UserDefaults, which survives what the keychain item does not, so
            // SyncV2Bootstrap can tombstone + op=delete the previous one.
            let prev = UserDefaults.standard.string(forKey: previousIdKey)
            if let prev, prev != newId, !prev.hasPrefix("provisional-") {
                UserDefaults.standard.set(prev, forKey: retiredIdKey)
                logger.info("[DeviceIdentity] minted new deviceId; previous \(prev.prefix(8)) queued for retirement")
            } else {
                logger.info("[DeviceIdentity] minted new deviceId (keychain reported the item absent)")
            }
            UserDefaults.standard.set(newId, forKey: previousIdKey)
            return newId
        case .unreadable(let status):
            // Locked device. Do NOT write, do NOT memoize — writing would destroy
            // the real id, and memoizing would pin this process to the wrong one
            // even after the user unlocks.
            let ephemeral = provisionalId
            logger.error(
                "[DeviceIdentity] keychain unreadable (OSStatus=\(status)) — device is likely "
                + "locked after reboot. Using a PROVISIONAL id for this call; the real id will "
                + "be read once protected data is available. Nothing was written."
            )
            return ephemeral
        }
    }

    /// True when `deviceId` would answer with a provisional value because the
    /// Keychain cannot be read right now. Sync/zone work must not treat a
    /// provisional identity as this device's real one.
    ///
    /// Deliberately RESOLVES the id rather than just inspecting the cache: before
    /// the first read the cache is empty, so a bare `_cachedDeviceId == nil` test
    /// would report "provisional" on a perfectly healthy launch and block sync
    /// forever. Resolving first is also free — the value is memoized on success,
    /// so the caller's own `deviceId` read right after this is a cache hit.
    static var isProvisional: Bool {
        _ = deviceId
        lock.lock(); defer { lock.unlock() }
        return _cachedDeviceId == nil
    }

    /// Stable for the lifetime of the process so repeated calls during a locked
    /// window at least agree with each other, but never persisted and never
    /// memoized into `_cachedDeviceId`.
    private static let provisionalId = "provisional-\(UUID().uuidString)"

    private static let lock = NSLock()
    private static var _cachedDeviceId: String?

    /// Human-readable device name with short ID suffix for disambiguation.
    ///
    /// Prefers a name the user typed in Settings ([T-backup-device-name-setting]),
    /// then the name iOS reports (which is only personalized when the privacy
    /// entitlement is present), then the hardware model (e.g. "iPhone 16 Pro").
    /// Always appends a 4-char ID suffix (e.g. "· A3F2") so two devices that
    /// resolve to the same words are still distinguishable in the sync list.
    static var deviceName: String {
        let shortId = String(deviceId.suffix(4)).uppercased()
        return "\(displayName) · \(shortId)"
    }

    // MARK: - User-set device name

    /// [T-backup-device-name-setting] A name the user typed for this device,
    /// or nil when they have not set one.
    ///
    /// Exists because `UIDevice.current.name` is not the name the user sees on
    /// their own device: since iOS 16 it returns the MODEL ("iPhone") unless
    /// the app holds the user-assigned-device-name entitlement. So the
    /// automatic identity cannot tell two iPhones apart, which is precisely
    /// what backup filenames and the sync device list need it to do. Letting
    /// the user type a name is the fix that needs no entitlement.
    ///
    /// Stored in UserDefaults rather than the Keychain alongside `deviceId`
    /// on purpose: the id must survive reinstall because zone names are keyed
    /// on it, whereas a display name is a preference — resurrecting a name the
    /// user set on a since-deleted install would be surprising, not helpful.
    ///
    /// Setting it to nil, empty, or whitespace clears the override and returns
    /// to the automatic name. Values are trimmed and length-capped on the way
    /// in so a stray paste cannot store something unusable.
    static var customName: String? {
        get {
            let raw = UserDefaults.standard.string(forKey: customNameKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (raw?.isEmpty == false) ? raw : nil
        }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else {
                UserDefaults.standard.removeObject(forKey: customNameKey)
                return
            }
            UserDefaults.standard.set(String(trimmed.prefix(customNameMaxLength)),
                                      forKey: customNameKey)
        }
    }

    static let customNameKey = "device.customName"
    /// Generous enough for "Alex's Work iPhone 17 Pro", short enough that it
    /// cannot dominate a backup filename or a row in the sync device list.
    static let customNameMaxLength = 48

    /// The automatic name, i.e. what `displayName` falls back to when the user
    /// has set nothing. Kept separate so the settings field can show it as its
    /// placeholder — the user sees the default they are about to override.
    static var automaticName: String {
        let userName = DeviceInfo.name
        let genericNames: Set<String> = ["iPhone", "iPad", "iPod touch", "Mac", "Apple Watch"]
        return genericNames.contains(userName) ? modelName : userName
    }

    /// The name to show for this device anywhere in the UI: the user's own if
    /// they set one, otherwise the automatic name. No id suffix — see
    /// `deviceName` for the disambiguated form used by sync.
    static var displayName: String {
        customName ?? automaticName
    }

    /// Hardware model name (e.g. "iPhone 16 Pro", "iPad Pro 13\" (M4)", "MacBook Pro").
    static var modelName: String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(validatingUTF8: $0) ?? "Unknown"
            }
        }
        return modelNameMap(for: machine)
    }

    private static func modelNameMap(for identifier: String) -> String {
        let map: [String: String] = [
            // iPhone 17 (2025) & iPhone 17e (2026)
            "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max",
            "iPhone18,3": "iPhone 17", "iPhone18,4": "iPhone Air",
            "iPhone18,5": "iPhone 17e",
            // iPhone 16 (2024)
            "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max",
            "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus",
            "iPhone17,5": "iPhone 16e",
            // iPhone 15 (2023)
            "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
            "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus",
            // iPhone 14 (2022)
            "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max",
            "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus",
            // iPhone 13 (2021)
            "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max",
            "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13",
            // iPhone SE
            "iPhone12,8": "iPhone SE (2nd generation)",
            "iPhone14,6": "iPhone SE (3rd generation)",
            // iPad Pro M4 (2024)
            "iPad16,3": "iPad Pro 11\" (M4)", "iPad16,4": "iPad Pro 11\" (M4)",
            "iPad16,5": "iPad Pro 13\" (M4)", "iPad16,6": "iPad Pro 13\" (M4)",
            // iPad Pro M2 (2022)
            "iPad14,3": "iPad Pro 11\" (M2)", "iPad14,4": "iPad Pro 11\" (M2)",
            "iPad14,5": "iPad Pro 12.9\" (M2)", "iPad14,6": "iPad Pro 12.9\" (M2)",
            // iPad Pro M1 (2021)
            "iPad13,4": "iPad Pro 11\" (M1)", "iPad13,5": "iPad Pro 11\" (M1)",
            "iPad13,6": "iPad Pro 11\" (M1)", "iPad13,7": "iPad Pro 11\" (M1)",
            "iPad13,8": "iPad Pro 12.9\" (M1)", "iPad13,9": "iPad Pro 12.9\" (M1)",
            "iPad13,10": "iPad Pro 12.9\" (M1)", "iPad13,11": "iPad Pro 12.9\" (M1)",
            // iPad Air M3 (2025)
            "iPad15,3": "iPad Air 11\" (M3)", "iPad15,4": "iPad Air 11\" (M3)",
            "iPad15,5": "iPad Air 13\" (M3)", "iPad15,6": "iPad Air 13\" (M3)",
            // iPad Air M2 (2024)
            "iPad14,8": "iPad Air 11\" (M2)", "iPad14,9": "iPad Air 11\" (M2)",
            "iPad14,10": "iPad Air 13\" (M2)", "iPad14,11": "iPad Air 13\" (M2)",
            // iPad Air M1 (2022)
            "iPad13,16": "iPad Air (M1)", "iPad13,17": "iPad Air (M1)",
            // iPad mini
            "iPad14,1": "iPad mini (6th generation)",
            "iPad14,2": "iPad mini (6th generation)",
            "iPad16,1": "iPad mini (A17 Pro)", "iPad16,2": "iPad mini (A17 Pro)",
            // iPad (10th generation, 2022)
            "iPad13,18": "iPad (10th generation)",
            "iPad13,19": "iPad (10th generation)",
            // iPad (11th generation, 2025)
            "iPad15,7": "iPad (11th generation)",
            "iPad15,8": "iPad (11th generation)",
            // Mac (Catalyst) — uname returns "arm64" or "x86_64"
            "arm64": "Mac", "x86_64": "Mac",
        ]
        if let name = map[identifier] { return name }
        if identifier.hasPrefix("iPhone") { return "iPhone" }
        if identifier.hasPrefix("iPad") { return "iPad" }
        // Catalyst/Mac fallback: try to get Mac model from sysctl
        #if targetEnvironment(macCatalyst)
        return macModelName() ?? "Mac"
        #else
        return DeviceInfo.model
        #endif
    }

    #if targetEnvironment(macCatalyst)
    private static func macModelName() -> String? {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return nil }
        var model = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &model, &size, nil, 0)
        let hwModel = String(cString: model) // e.g. "Mac14,6"
        let macMap: [String: String] = [
            "Mac14,6": "MacBook Pro 16\" (M2 Pro)",
            "Mac14,10": "MacBook Pro 16\" (M2 Max)",
            "Mac14,5": "MacBook Pro 14\" (M2 Pro)",
            "Mac14,9": "MacBook Pro 14\" (M2 Max)",
            "Mac15,3": "MacBook Pro 14\" (M3)",
            "Mac15,6": "MacBook Pro 14\" (M3 Pro)",
            "Mac15,7": "MacBook Pro 14\" (M3 Pro)",
            "Mac15,8": "MacBook Pro 14\" (M3 Max)",
            "Mac15,9": "MacBook Pro 16\" (M3 Pro)",
            "Mac15,10": "MacBook Pro 16\" (M3 Pro)",
            "Mac15,11": "MacBook Pro 16\" (M3 Max)",
            "Mac16,1": "MacBook Pro 14\" (M4)",
            "Mac16,5": "MacBook Pro 14\" (M4 Pro)",
            "Mac16,6": "MacBook Pro 14\" (M4 Pro)",
            "Mac16,7": "MacBook Pro 16\" (M4 Pro)",
            "Mac16,8": "MacBook Pro 14\" (M4 Max)",
            "Mac16,10": "MacBook Pro 16\" (M4 Max)",
            "Mac15,12": "MacBook Air 13\" (M3)",
            "Mac15,13": "MacBook Air 15\" (M3)",
            "Mac16,12": "MacBook Air 13\" (M4)",
            "Mac16,13": "MacBook Air 15\" (M4)",
            "Mac14,2": "MacBook Air 13\" (M2)",
            "Mac14,15": "MacBook Air 15\" (M2)",
            "Mac15,4": "iMac 24\" (M3)",
            "Mac15,5": "iMac 24\" (M3)",
            "Mac16,2": "iMac 24\" (M4)",
            "Mac16,3": "Mac mini (M4)",
            "Mac16,4": "Mac mini (M4 Pro)",
            "Mac14,12": "Mac mini (M2)",
            "Mac14,13": "Mac mini (M2 Pro)",
            "Mac14,14": "Mac Pro (M2 Ultra)",
            "Mac14,8": "Mac Studio (M2 Max)",
        ]
        return macMap[hwModel] ?? (hwModel.hasPrefix("Mac") ? "Mac" : nil)
    }
    #endif

    /// CKRecordZone name for this device.
    static var zoneName: String {
        "device-\(deviceId)"
    }

    /// OS version string (e.g. "18.3.2").
    static var osVersion: String {
        DeviceInfo.systemVersion
    }

    // MARK: - Keychain Helpers

    /// Why a Keychain read did not produce a value. The distinction is the whole
    /// point of this type: `.absent` means "mint one", `.unreadable` means
    /// "come back later and touch nothing".
    private enum KeychainOutcome {
        case found(String)
        /// The item genuinely is not there (`errSecItemNotFound`), or is there but
        /// undecodable — either way, regenerating is correct.
        case absent
        /// Present-or-not is unknown because the Keychain refused to answer.
        case unreadable(OSStatus)
    }

    private static func readKeychainDetailed() -> KeychainOutcome {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data,
                  let s = String(data: data, encoding: .utf8) else {
                // Item exists but its payload is not UTF-8: unrecoverable as an
                // id, so treat it the way a blank value is treated.
                return .absent
            }
            return .found(s)
        case errSecItemNotFound:
            return .absent
        default:
            // errSecInteractionNotAllowed (-25308) is the reboot-before-unlock
            // case this exists for; errSecNotAvailable and any other unexpected
            // status get the same conservative treatment, because none of them
            // is evidence that the item is gone.
            return .unreadable(status)
        }
    }

    @discardableResult
    private static func writeKeychain(_ value: String) -> Bool {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        // Delete any existing entry first
        SecItemDelete(query as CFDictionary)
        let status = SecItemAdd(query as CFDictionary, nil)
        if status != errSecSuccess {
            // Callers only reach here on the `.absent` branch, so the id they are
            // holding is not persisted and the NEXT launch will mint a different
            // one. Worth a loud line: it is the only trace of an identity that
            // silently failed to stick.
            logger.error("[DeviceIdentity] failed to persist deviceId (OSStatus=\(status)); id will not survive relaunch")
            return false
        }
        return true
    }
}

// MARK: - [FIX-261019-19] Protected data gate
//
// After a reboot iOS can start Minis in the background BEFORE the user first
// unlocks the device (a location session, a Live Activity, a BGTask, a
// CloudKit push). Until that first unlock, files with the default protection
// class cannot be read (`fileExists` still says true), Keychain items stored
// AfterFirstUnlock answer errSecInteractionNotAllowed (-25308), and
// UserDefaults answers as if nothing were stored. The process then goes on
// running after the unlock, so a store that read "nothing" in that window
// and treated it as "empty" shows defaults for the rest of the process -
// and saves them over the real data at its next write.
//
// So a read has four outcomes, not two, and only `.missing` may fall back to
// defaults. `.unreadable` means WAIT: the store keeps no state, refuses to
// write, and loads again when `ProtectedDataGate` opens.
//
// It lives in this file because the Shared group is not a synchronized folder
// (a new file would need a project.pbxproj edit) and DeviceIdentity is where
// the tri-state Keychain read started.

// BEGIN protected-data-core
/// What one read of protected data found.
enum ProtectedRead<Value> {
    /// Read (and decoded).
    case value(Value)
    /// Genuinely not there: defaults are correct.
    case missing
    /// There, or possibly there, but not readable now (protection class
    /// locked, Keychain refusing, I/O error). Never a reason to use defaults.
    case unreadable(String)
    /// Readable but not decodable. Not a reason to overwrite it either.
    case corrupt(String)

    var value: Value? { if case .value(let v) = self { return v }; return nil }
    var isUnreadable: Bool { if case .unreadable = self { return true }; return false }
    /// A short word for logs.
    var label: String {
        switch self {
        case .value: return "ok"
        case .missing: return "missing"
        case .unreadable(let why): return "unreadable(\(why))"
        case .corrupt(let why): return "corrupt(\(why))"
        }
    }
    func map<T>(_ f: (Value) throws -> T) -> ProtectedRead<T> {
        switch self {
        case .value(let v):
            do { return .value(try f(v)) } catch { return .corrupt(String(describing: error)) }
        case .missing: return .missing
        case .unreadable(let why): return .unreadable(why)
        case .corrupt(let why): return .corrupt(why)
        }
    }
}

enum ProtectedFile {
    /// Reads `url`, telling a missing file from one that cannot be read now.
    /// `exists` and `read` are injectable so the decision can be tested.
    static func read(_ url: URL,
                     exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
                     read: (URL) throws -> Data = { try Data(contentsOf: $0) }) -> ProtectedRead<Data> {
        guard exists(url) else { return .missing }
        do {
            return .value(try read(url))
        } catch {
            // Deleted between the two calls: really missing.
            let ns = error as NSError
            if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError { return .missing }
            if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) { return .missing }
            return .unreadable("\(ns.domain) \(ns.code)")
        }
    }

    /// `read`, then JSON-decode.
    static func decode<T: Decodable>(_ type: T.Type, from url: URL,
                                     decoder: JSONDecoder = JSONDecoder(),
                                     exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
                                     read: (URL) throws -> Data = { try Data(contentsOf: $0) }) -> ProtectedRead<T> {
        Self.read(url, exists: exists, read: read).map { try decoder.decode(T.self, from: $0) }
    }

    /// `read` as UTF-8 text.
    static func text(_ url: URL,
                     exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
                     read: (URL) throws -> Data = { try Data(contentsOf: $0) }) -> ProtectedRead<String> {
        switch Self.read(url, exists: exists, read: read) {
        case .value(let d):
            guard let s = String(data: d, encoding: .utf8) else { return .corrupt("not UTF-8") }
            return .value(s)
        case .missing: return .missing
        case .unreadable(let why): return .unreadable(why)
        case .corrupt(let why): return .corrupt(why)
        }
    }
}

enum ProtectedKeychain {
    static let success: Int32 = 0
    static let itemNotFound: Int32 = -25300          // errSecItemNotFound
    static let interactionNotAllowed: Int32 = -25308 // errSecInteractionNotAllowed

    /// A SecItemCopyMatching status and its result. Only errSecItemNotFound
    /// is "absent"; every other failure, -25308 first of all, is "cannot
    /// tell now".
    static func classify(status: Int32, data: Data?) -> ProtectedRead<Data> {
        switch status {
        case success:
            guard let data else { return .corrupt("no data") }
            return .value(data)
        case itemNotFound:
            return .missing
        default:
            return .unreadable("OSStatus \(status)")
        }
    }
}

/// What a store does with one read of its file. Shared by every store that
/// loads through the gate, so they cannot drift apart.
enum ProtectedLoadDecision<Value> {
    /// Use what was read.
    case use(Value)
    /// No file: start empty / with defaults, and saving is fine.
    case startEmpty
    /// Unlocked but undecodable: move the bytes aside, then start empty
    /// (blocking writes forever would leave the store unusable).
    case setAsideCorrupt(String)
    /// Not readable now: keep nothing, save nothing, wait for the gate.
    case wait(String)

    var isWaiting: Bool { if case .wait = self { return true }; return false }

    static func decide(_ read: ProtectedRead<Value>, protectedDataAvailable: Bool) -> ProtectedLoadDecision<Value> {
        switch read {
        case .value(let v): return .use(v)
        case .missing: return .startEmpty
        case .corrupt(let why):
            // Locked data can look corrupt (a partial read); only trust
            // "corrupt" once the device is unlocked.
            return protectedDataAvailable ? .setAsideCorrupt(why) : .wait(why)
        case .unreadable(let why): return .wait(why)
        }
    }
}

/// The waiting state machine behind `ProtectedDataGate`: work queued while
/// protected data is locked runs once, in order, when it opens. Not thread
/// safe on its own; the gate serializes it.
final class ProtectedDataWaiter {
    private(set) var isAvailable: Bool
    private var pending: [(label: String, run: () -> Void)] = []

    init(isAvailable: Bool) { self.isAvailable = isAvailable }

    var waitingLabels: [String] { pending.map(\.label) }

    /// Runs `body` now when available (returns true), otherwise once it opens.
    @discardableResult
    func whenAvailable(_ label: String, _ body: @escaping () -> Void) -> Bool {
        if isAvailable { body(); return true }
        pending.append((label, body))
        return false
    }

    /// Opens; runs and clears what was waiting. Returns their labels.
    /// Opening twice runs nothing the second time.
    @discardableResult
    func markAvailable() -> [String] {
        guard !isAvailable else { return [] }
        isAvailable = true
        let run = pending
        pending.removeAll()
        for item in run { item.run() }
        return run.map(\.label)
    }

    func markUnavailable() { isAvailable = false }
}
// END protected-data-core

/// The app-wide answer to "can protected data be read yet?", and the place a
/// store that found its data unreadable waits.
///
/// Opens on `protectedDataDidBecomeAvailable`, and on `didBecomeActive`
/// (a foreground app runs on an unlocked device; it also covers an unlock
/// that happened before the observer existed), each confirmed by reading
/// the class C sentinel. Never closes again: class C data stays readable
/// until the next reboot, whatever the lock screen does.
enum ProtectedDataGate {
    private static let logger = AppLogger(category: "ProtectedData")
    private static let lock = NSLock()
    nonisolated(unsafe) private static var waiter: ProtectedDataWaiter?
    nonisolated(unsafe) private static var observers: [NSObjectProtocol] = []
    nonisolated(unsafe) private static var startedAt = Date()

    /// Posted on the main thread when the gate opens.
    static let didOpen = Notification.Name("MinisProtectedDataGateDidOpen")

    /// True once protected data can be read. Thread safe; the first call
    /// probes.
    static var isAvailable: Bool {
        lock.lock(); defer { lock.unlock() }
        return current().isAvailable
    }

    /// Runs `body` on the main thread - soon (never inline, so a caller in
    /// the middle of a load is not re-entered) if protected data is readable,
    /// otherwise once it becomes readable. `label` names it in the log.
    static func whenAvailable(_ label: String, _ body: @escaping @MainActor () -> Void) {
        lock.lock()
        let w = current()
        let now = w.isAvailable
        if !now {
            w.whenAvailable(label) { DispatchQueue.main.async { MainActor.assumeIsolated { body() } } }
        }
        lock.unlock()
        if now {
            DispatchQueue.main.async { MainActor.assumeIsolated { body() } }
        } else {
            logger.warning("[ProtectedData] \(label): data is protected until the device is unlocked - waiting")
        }
    }

    /// Async form of `whenAvailable`.
    static func waitUntilAvailable(_ label: String) async {
        if isAvailable { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            whenAvailable(label) { c.resume() }
        }
    }

    /// Installs the observers. Called from App.init; safe to call again.
    static func start() {
        lock.lock()
        _ = current()
        let first = observers.isEmpty
        lock.unlock()
        guard first else { return }
        let center = NotificationCenter.default
        let add: (Notification.Name, String) -> Void = { name, why in
            let o = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { open(reason: why) }
            }
            lock.lock(); observers.append(o); lock.unlock()
        }
        add(AppLifecycle.protectedDataDidBecomeAvailable, "protectedDataDidBecomeAvailable")
        add(AppLifecycle.didBecomeActive, "didBecomeActive")
        let closing = center.addObserver(forName: AppLifecycle.protectedDataWillBecomeUnavailable,
                                         object: nil, queue: .main) { _ in
            // Class C data stays readable while the device locks again; only
            // record it, so the launch diagnostics show the sequence.
            LaunchDiagnostics.note("protectedDataWillBecomeUnavailable")
        }
        lock.lock(); observers.append(closing); lock.unlock()
    }

    @MainActor
    private static func open(reason: String) {
        lock.lock()
        let w = current()
        let wasOpen = w.isAvailable
        let waiting = w.waitingLabels
        lock.unlock()
        guard !wasOpen else { return }
        // Confirm with the sentinel: the data this gate is about is class C.
        guard sentinelReadable() else {
            logger.warning("[ProtectedData] \(reason) but the sentinel is still unreadable - staying closed")
            return
        }
        lock.lock()
        let ran = w.markAvailable()
        lock.unlock()
        let after = String(format: "%.1f", Date().timeIntervalSince(startedAt))
        logger.info("[ProtectedData] open (\(reason), \(after)s after launch); resuming \(ran.count) waiting: \(waiting.joined(separator: ", "))")
        LaunchDiagnostics.note("open reason=\(reason) after=\(after)s resumed=[\(waiting.joined(separator: ","))]")
        NotificationCenter.default.post(name: didOpen, object: nil)
    }

    /// Caller holds `lock`.
    private static func current() -> ProtectedDataWaiter {
        if let w = waiter { return w }
        let available = probe()
        let w = ProtectedDataWaiter(isAvailable: available)
        waiter = w
        startedAt = Date()
        if !available {
            logger.warning("[ProtectedData] launched before the first unlock: protected files, Keychain and UserDefaults are not readable yet")
        }
        return w
    }

    /// A small sentinel file with the protection class of the app's data
    /// (complete until first user authentication).
    ///
    /// NOT `UIApplication.isProtectedDataAvailable`: that follows class A
    /// (complete) protection and turns false every time the device locks,
    /// also long after the first unlock - a background launch on a locked
    /// phone (a scheduled task firing) would then wait for the next unlock
    /// for data it can read perfectly well.
    private static func probe() -> Bool {
        sentinelReadable()
    }

    static func sentinelReadable() -> Bool {
        guard let lib = Optional(AppDirectories.library) else { return true }
        let url = lib.appendingPathComponent(".protected-data-probe")
        if FileManager.default.fileExists(atPath: url.path) {
            return (try? Data(contentsOf: url)) != nil
        }
        do {
            try Data([1]).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            return false
        }
    }
}

/// [FIX-261019-19] One line per launch stage, kept for the last 20 launches
/// in Library/Logs/launch-diagnostics.log, written whatever the logging
/// switch says (that switch is itself a UserDefaults value, unreadable in
/// exactly the launches this is for). The file has no data protection so it
/// can be written before the first unlock; it holds no user data.
enum LaunchDiagnostics {
    private static let lock = NSLock()
    private static let pid = ProcessInfo.processInfo.processIdentifier
    private static let maxLaunches = 20

    static var fileURL: URL? {
        AppDirectories.library
            .appendingPathComponent("Logs/launch-diagnostics.log")
    }

    /// A line for this launch: time, pid, the stage and what it saw.
    static func note(_ stage: String) {
        guard let url = fileURL else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(stamp) pid=\(pid) \(stage)"
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "")
            .split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        lines.append(line)
        lines = trimmed(lines, keepingLaunches: maxLaunches)
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        try? data.write(to: url, options: [.atomic, .noFileProtection])
    }

    /// Keeps the lines of the last `n` pids (a launch is a run of lines with
    /// one pid).
    static func trimmed(_ lines: [String], keepingLaunches n: Int) -> [String] {
        var pids: [String] = []
        for l in lines {
            guard let p = l.split(separator: " ").dropFirst().first.map(String.init) else { continue }
            if pids.last != p { pids.append(p) }
        }
        guard pids.count > n else { return lines }
        let keep = Set(pids.suffix(n))
        return lines.filter { l in l.split(separator: " ").dropFirst().first.map { keep.contains(String($0)) } ?? false }
    }
}
