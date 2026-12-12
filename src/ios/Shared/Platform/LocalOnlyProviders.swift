// ios-counterpart: none (sync and keychain policy shared by both apps)
import Foundation

/// Provider items that stay on this device: no sync path uploads them and
/// their API keys never enter the synchronizable (iCloud) keychain.
///
/// MinisMac's DEBUG `--dev-provider` marks the test provider and the group it
/// makes, so a test key cannot reach the owner's iCloud: once it went up to
/// CloudKit's Development environment with its 39 model rows and a second
/// "Default Models" group, and its keychain items were synchronizable.
///
/// The ids live in UserDefaults rather than a provider-config column: adding
/// a column to ProviderConfigDB is a migration, and the marker is only this
/// device's business anyway.
enum LocalOnlyProviders {
    static let defaultsKey = "sync.localOnlyProviderItemIds"
    /// Where the ids are kept (tests use their own suite).
    nonisolated(unsafe) static var defaults: UserDefaults = .standard

    /// Instance and group ids. An entry is local-only through its instance.
    static var ids: Set<String> {
        Set(defaults.stringArray(forKey: defaultsKey) ?? [])
    }

    /// Marks a provider instance or a model group id local-only.
    static func mark(_ id: String) {
        var all = ids
        guard all.insert(id).inserted else { return }
        defaults.set(all.sorted(), forKey: defaultsKey)
    }

    static var rules: Rules { Rules(ids: ids) }

    /// What the upload paths keep, over a fixed set of ids.
    struct Rules {
        let ids: Set<String>

        var isEmpty: Bool { ids.isEmpty }

        func keepsInstance(_ instanceID: String) -> Bool { !ids.contains(instanceID) }

        /// An entry by its instance id.
        func keepsEntry(instanceID: String) -> Bool { keepsInstance(instanceID) }

        /// An entry by its composite id ("<instance id>/<model id>"), as
        /// groups list their members.
        func keepsEntry(compositeID: String) -> Bool {
            guard let slash = compositeID.firstIndex(of: "/") else { return true }
            return keepsInstance(String(compositeID[..<slash]))
        }

        func keepsGroup(_ groupID: String) -> Bool { !ids.contains(groupID) }

        /// A setting that points at a group: nil when the group stays here.
        func groupReference(_ groupID: String?) -> String? {
            groupID.flatMap { keepsGroup($0) ? $0 : nil }
        }

        /// The keychain item for this instance's key may sync through iCloud.
        func keySynchronizable(instanceID: String) -> Bool { keepsInstance(instanceID) }
    }
}
