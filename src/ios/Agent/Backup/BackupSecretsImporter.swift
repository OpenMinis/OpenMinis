import Foundation

private let logger = AppLogger(category: "Backup")

/// Writes a package's credential section back into the Keychain
/// (docs/backup-restore-design.md §5.4).
///
/// [T-ios-backup-credential-restore] Before this existed, `secrets.json` was
/// collected, base64'd, encrypted, decrypted on restore — and then **discarded**,
/// because nothing read it. The restore UI meanwhile said providers "may need
/// to be re-authenticated if their tokens have expired", when in truth they
/// always did. That is precisely the "provider list intact, every request 401"
/// half-restored state design §3.3 merged Providers+Credentials to prevent, and
/// it made device migration — the feature's primary purpose — silently fail.
///
/// [T-b01-restore-merge] Provider credentials follow `BackupCredentialPolicy`
/// (owner decision 2026-10-15): API-key credentials take the backup's value,
/// OAuth logins take it only when this device has none or its own login was
/// rejected (needs re-login). Environment variable values and MCP OAuth keep
/// the older rule: a value already present locally is not overwritten.
enum BackupSecretsImporter {

    struct Result {
        var providersRestored = 0
        var providersSkippedExisting = 0
        var envVarsRestored = 0
        var envVarsSkippedExisting = 0
        var mcpOAuthRestored = 0
        var mcpOAuthSkippedExisting = 0
        /// [T-b01-restore-counts] Instances whose credential this restore
        /// wrote (a value different from the device's), for the restore counts.
        var providerIdsWritten: Set<String> = []

        var total: Int { providersRestored + envVarsRestored + mcpOAuthRestored }
    }

    /// [T-envvar-backup-values] Write environment variable VALUES from a
    /// package's secrets.json, never overwriting a value already present.
    ///
    /// Called from the Environment Variables category itself, BEFORE it
    /// creates the variables. The values used to be applied only by the
    /// Providers category's credential pass, so restoring Environment
    /// Variables without Providers (or a package that has only that category,
    /// e.g. from the Android export) created every variable with an EMPTY
    /// value. With both categories selected it worked only because Providers
    /// happens to run first. Running it twice is harmless: the second pass
    /// finds the values present and keeps them.
    @MainActor
    @discardableResult
    static func restoreEnvVarValues(from root: URL) -> (restored: Int, kept: Int) {
        let url = root.appendingPathComponent("secrets.json")
        guard let data = try? Data(contentsOf: url),
              let secrets = try? JSONDecoder().decode(BackupSecrets.self, from: data) else {
            return (0, 0)
        }
        return restoreEnvVarValues(secrets.envVars)
    }

    /// [FIX-261105-11] Replace the value of each variable named in `names`
    /// (upper-cased) that already exists on this device (`existingKeys`) with
    /// the package's value (keep_both.md §5). An empty or undecodable package
    /// value never overwrites, and a value equal to the local one is not a
    /// change. Writes through the same Keychain API as the non-overwriting
    /// pass. Returns the names whose value was replaced.
    @MainActor
    static func overwriteEnvVarValues(from root: URL,
                                      names: Set<String>,
                                      existingKeys: Set<String>) -> Set<String> {
        guard !names.isEmpty else { return [] }
        let url = root.appendingPathComponent("secrets.json")
        guard let data = try? Data(contentsOf: url),
              let secrets = try? JSONDecoder().decode(BackupSecrets.self, from: data) else {
            return []
        }
        var replaced: Set<String> = []
        for e in secrets.envVars {
            let name = e.name.uppercased()
            guard names.contains(name), existingKeys.contains(name) else { continue }
            guard let value = decode(e.value), !value.isEmpty else { continue }
            guard EnvVarStore.loadValueSync(forKey: name) != value else { continue }
            EnvVarStore.saveValueSync(value, forKey: name)
            replaced.insert(name)
        }
        if !replaced.isEmpty {
            logger.info("[Restore] env vars: overwrote \(replaced.count) existing value(s) as requested")
        }
        return replaced
    }

    @MainActor
    private static func restoreEnvVarValues(_ envVars: [BackupSecrets.EnvVarSecret]) -> (restored: Int, kept: Int) {
        var restored = 0, kept = 0
        for e in envVars {
            guard let value = decode(e.value) else { continue }
            if EnvVarStore.loadValueSync(forKey: e.name) == nil {
                EnvVarStore.saveValueSync(value, forKey: e.name)
                restored += 1
            } else {
                kept += 1
            }
        }
        return (restored, kept)
    }

    /// Read `secrets.json` from an unpacked package root and apply it.
    ///
    /// Returns nil when the package carries no credential section at all —
    /// which is the normal case for a "share copy" export (§3.3).
    @MainActor
    static func restore(from root: URL) -> Result? {
        let url = root.appendingPathComponent("secrets.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let secrets = try? JSONDecoder().decode(BackupSecrets.self, from: data) else {
            logger.error("[Restore] secrets.json present but unreadable — credentials NOT restored")
            return nil
        }

        var result = Result()

        for p in secrets.providers {
            let id = p.instanceId
            // Read EVERYTHING local before writing anything: restoring the
            // manual token first would make oauthNeedsReauth report false
            // (a manual token stands in for the login) and hide a dead login.
            let local = BackupCredentialPolicy.Local(
                apiKey: ProviderKeychainHelper.loadAPIKey(instanceId: id),
                manualOAuthToken: ProviderKeychainHelper.loadOAuthString(instanceId: id, account: "manual-oauth-token"),
                oauthToken: ProviderKeychainHelper.loadRawOAuthToken(instanceId: id),
                oauthEmail: ProviderKeychainHelper.loadOAuthString(instanceId: id, account: "oauth-email"),
                oauthGcpProject: ProviderKeychainHelper.loadOAuthString(instanceId: id, account: "oauth-gcp-project"),
                oauthNeedsReauth: ProviderKeychainHelper.oauthNeedsReauth(instanceId: id))
            let incoming = BackupCredentialPolicy.Incoming(
                apiKey: p.apiKey.flatMap(decode),
                manualOAuthToken: p.manualOAuthToken.flatMap(decode),
                oauthToken: p.oauthToken.flatMap { Data(base64Encoded: $0) },
                oauthEmail: p.oauthEmail.flatMap(decode),
                oauthGcpProject: p.oauthGcpProject.flatMap(decode))
            let plan = BackupCredentialPolicy.plan(local: local, backup: incoming)

            if let v = plan.apiKey { ProviderKeychainHelper.saveAPIKey(v, instanceId: id) }
            if let v = plan.manualOAuthToken {
                ProviderKeychainHelper.saveOAuthString(v, instanceId: id, account: "manual-oauth-token")
            }
            // The structured OAuth blob is stored under a per-provider-type
            // Codable. It is written back as raw JSON under the same Keychain
            // account, so the importer doesn't have to switch on every provider
            // type (and stays correct when a new one is added). Saving it
            // clears the needs-re-login mark.
            if let v = plan.oauthToken { ProviderKeychainHelper.saveRawOAuthToken(v, instanceId: id) }
            if let v = plan.oauthEmail {
                ProviderKeychainHelper.saveOAuthString(v, instanceId: id, account: "oauth-email")
            }
            if let v = plan.oauthGcpProject {
                ProviderKeychainHelper.saveOAuthString(v, instanceId: id, account: "oauth-gcp-project")
            }
            if plan.wroteAny {
                result.providersRestored += 1
                result.providerIdsWritten.insert(id)
            }
            if plan.keptLocal { result.providersSkippedExisting += 1 }
            if plan.keptLocalOAuth {
                logger.info("[Restore] credentials: kept this device's OAuth login for \(id.prefix(8)) (not marked as needing re-login)")
            }
        }

        let env = restoreEnvVarValues(secrets.envVars)
        result.envVarsRestored = env.restored
        result.envVarsSkippedExisting = env.kept

        for m in secrets.mcpOAuth {
            if MCPOAuthController.tokens(server: m.serverId) == nil,
               let raw = Data(base64Encoded: m.token),
               let tokens = try? JSONDecoder().decode(
                   MCPOAuthController.StoredTokens.self, from: raw) {
                MCPOAuthController.restoreTokens(tokens, server: m.serverId)
                result.mcpOAuthRestored += 1
            } else {
                result.mcpOAuthSkippedExisting += 1
            }
            if let b64 = m.clientSecret, let secret = decode(b64),
               MCPOAuthController.clientSecret(server: m.serverId) == nil {
                MCPOAuthController.setClientSecret(secret, server: m.serverId)
            }
        }

        logger.info("[Restore] credentials: providers=\(result.providersRestored) (kept \(result.providersSkippedExisting)) envVars=\(result.envVarsRestored) mcpOAuth=\(result.mcpOAuthRestored)")
        return result
    }

    private static func decode(_ b64: String) -> String? {
        guard let data = Data(base64Encoded: b64) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// BEGIN BackupCredentialPolicy
/// [T-b01-restore-merge] Which provider credentials a restore writes (owner
/// decision 2026-10-15, same rule on Android).
///
///   API-key class  `apiKey`, `manualOAuthToken` (a pasted token that never
///                  refreshes): the backup's value replaces this device's.
///   OAuth class    `oauthToken` with the `oauthEmail` / `oauthGcpProject`
///                  that describe the same login: replaced by the backup's
///                  ONLY when this device has no OAuth token or its token is
///                  marked as needing re-login. Otherwise this device's login
///                  is kept as a whole, and an OAuth field this device lacks is
///                  filled from the backup.
///
/// "Needs re-login" is `ProviderKeychainHelper.oauthNeedsReauth`, set only when
/// the token endpoint REJECTED a refresh. A token that expired while offline,
/// or whose refresh failed on the network, is not marked - it is kept, and the
/// user may still have to sign in again.
enum BackupCredentialPolicy {
    struct Local {
        var apiKey: String?
        var manualOAuthToken: String?
        var oauthToken: Data?
        var oauthEmail: String?
        var oauthGcpProject: String?
        var oauthNeedsReauth: Bool
    }

    struct Incoming {
        var apiKey: String?
        var manualOAuthToken: String?
        var oauthToken: Data?
        var oauthEmail: String?
        var oauthGcpProject: String?
    }

    /// Values to write; nil = leave this device's value alone.
    struct Plan: Equatable {
        var apiKey: String?
        var manualOAuthToken: String?
        var oauthToken: Data?
        var oauthEmail: String?
        var oauthGcpProject: String?
        /// The backup carried a credential this device already had and kept
        /// (identical, or a valid OAuth login).
        var keptLocal = false
        var keptLocalOAuth = false

        var wroteAny: Bool {
            apiKey != nil || manualOAuthToken != nil || oauthToken != nil
                || oauthEmail != nil || oauthGcpProject != nil
        }
    }

    static func plan(local: Local, backup: Incoming) -> Plan {
        var plan = Plan()
        // API-key class: the backup wins. Skip a write that changes nothing.
        if let v = backup.apiKey {
            if v != local.apiKey { plan.apiKey = v } else { plan.keptLocal = true }
        }
        if let v = backup.manualOAuthToken {
            if v != local.manualOAuthToken { plan.manualOAuthToken = v } else { plan.keptLocal = true }
        }

        // OAuth class: the backup's login replaces this device's only when
        // this device has none, or has one the provider rejected.
        let replaceLogin = local.oauthToken == nil || local.oauthNeedsReauth
        func oauth(_ b: String?, _ l: String?) -> String? {
            guard let b else { return nil }
            if replaceLogin { return b != l ? b : nil }
            return l == nil ? b : nil
        }
        if let t = backup.oauthToken {
            if replaceLogin, t != local.oauthToken {
                plan.oauthToken = t
            } else if !replaceLogin {
                plan.keptLocalOAuth = true
                plan.keptLocal = true
            }
        }
        plan.oauthEmail = oauth(backup.oauthEmail, local.oauthEmail)
        plan.oauthGcpProject = oauth(backup.oauthGcpProject, local.oauthGcpProject)
        return plan
    }
}
// END BackupCredentialPolicy
