//
//  MCPOAuthController.swift
//  MinisApp
//
//  [T-mcp-static-oauth] Native OAuth for MCP servers — Static mode (user-supplied
//  Client ID + optional Client Secret, PKCE Authorization Code flow).
//
//  Ownership split with the in-guest minis-mcp-cli:
//    • Native (this file): interactive authorization (ASWebAuthenticationSession),
//      token exchange, credential storage (Keychain, non-synchronizable), and
//      materializing the "token bridge" file the guest transport reads.
//    • Guest (transport/http.py): attaches Authorization from the bridge file,
//      refreshes autonomously via refresh_token when a call hits 401/expiry, and
//      rewrites the bridge file so both sides stay current.
//
//  Storage decisions (deliberate):
//    1. client_secret + tokens live in the LOCAL Keychain (kSecAttrSynchronizable
//       = false) — never in servers.json, so the iCloud MCPServerItem sync ships
//       only the non-secret oauth config (endpoints/clientId). A peer device
//       receives the server and simply shows "Not authorized" until the user
//       authorizes there.
//    2. The guest bridge file (<MinisConfig>/mcp-servers/oauth/<name>.json,
//       chmod 600) duplicates access/refresh tokens + client credentials so the
//       daemon can self-refresh while the app is backgrounded. It sits OUTSIDE
//       servers.json and outside every sync fingerprint — container-local only.
//       This is the same practical trust level as the pre-existing plaintext
//       `Authorization: Bearer <token>` headers in servers.json, minus the sync.
//

import Foundation
import AuthenticationServices
import CryptoKit
import Security
#if os(iOS)
import SafariServices
import UIKit
#else
import AppKit
#endif

@MainActor
final class MCPOAuthController: NSObject, ObservableObject {
    static let shared = MCPOAuthController()

    private let logger = AppLogger(category: "MCPOAuth")
    private var activeSession: ASWebAuthenticationSession?
    /// [T-mcp-oauth-loopback] Loopback path state (RFC 8252): local HTTP
    /// server + in-app Safari, same pattern as ClaudeOAuthManager /
    /// CodexOAuthManager. OAuthCallbackServer is the shared implementation
    /// from ClaudeOAuthManager.swift (internal — same target).
    private var callbackServer: OAuthCallbackServer?
    #if os(iOS)
    private weak var safariVC: SFSafariViewController?
    #else
    /// macOS: the sign-in page opens in the default browser (AuthBrowser).
    private let authBrowser = AuthBrowser()
    #endif

    /// [T-mcp-oauth-loopback] Fixed loopback port for MCP OAuth. Chosen clear
    /// of the ports the other managers hold: Claude 54545, Codex 1455,
    /// Gemini 8085, Antigravity 8086, OpenRouter 3000, xAI 56121.
    static let loopbackPort: UInt16 = 54546
    /// Default redirect: loopback HTTP (Google "Web application"/"Desktop"
    /// clients accept http://localhost:*; custom schemes they reject).
    /// A custom-scheme redirect (e.g. reversed Google iOS client id) still
    /// works — authorize() auto-falls back to ASWebAuthenticationSession
    /// when the redirect URI isn't http(s)://localhost|127.0.0.1.
    static let defaultRedirectURI = "http://localhost:\(loopbackPort)/callback"

    enum OAuthError: LocalizedError {
        case badConfig(String)
        case cancelled
        /// [T-mcp-oauth-dcr] The user pressed Deny on the consent page. Kept
        /// apart from `exchangeFailed` so the UI can say something human
        /// instead of surfacing the raw `access_denied` OAuth code — a
        /// deliberate decision by the user is not a malfunction.
        case denied
        case exchangeFailed(String)
        /// [T-mcp-oauth-signin] The browser page was never answered.
        case timedOut
        /// The sign-in page could not be shown: no window of the app is in
        /// front. It used to return without a word and wait five minutes.
        case noWindow
        /// `invalid_client` / `unauthorized_client`: the authorization server
        /// does not know this client (any more). A browser sign-in registers
        /// again; a typed Client ID is the user's to correct.
        case clientRejected
        /// `invalid_grant`: the code or the refresh token was refused. The
        /// tokens are gone; the registration is kept.
        case grantRejected

        var errorDescription: String? {
            switch self {
            case .badConfig(let m): return m
            case .cancelled: return AppLocalized("Authorization was cancelled.")
            case .denied: return AppLocalized("Access was not granted. You can try connecting again.")
            case .exchangeFailed(let m): return m
            case .timedOut: return AppLocalized("Sign-in timed out. You can try again.")
            case .noWindow: return AppLocalized("Could not open the sign-in page. Bring Minis to the front and try again.")
            case .clientRejected: return AppLocalized("The service did not accept this Client ID.")
            case .grantRejected: return AppLocalized("The service did not accept the sign-in. Please sign in again.")
            }
        }
    }

    // MARK: - Keychain (non-synchronizable — secrets never ride iCloud)

    nonisolated private static let keychainService = "com.openminis.app.mcp-oauth"

    nonisolated private static func keychainSet(_ data: Data, account: String) {
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        var status = SecItemUpdate(match as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = match
            add.merge(attrs) { _, new in new }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        if status != errSecSuccess {
            AppLogger(category: "MCPOAuth").error("[Keychain] save failed account=\(account) status=\(status)")
        }
    }

    nonisolated private static func keychainGet(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    nonisolated private static func keychainDelete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - Client secret

    static func setClientSecret(_ secret: String, server: String) {
        let account = "\(server)#secret"
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            keychainDelete(account: account)
        } else {
            keychainSet(Data(trimmed.utf8), account: account)
        }
    }

    static func clientSecret(server: String) -> String? {
        keychainGet(account: "\(server)#secret").flatMap { String(data: $0, encoding: .utf8) }
    }

    // MARK: - Registration secret [T-mcp-oauth-signin]

    /// The `client_secret` a dynamic registration came with, kept per
    /// authorization server (the identity the registration belongs to) so a
    /// second server behind the same issuer gets it too. nil or empty deletes.
    nonisolated static func setRegistrationSecret(_ secret: String?, issuer: String) {
        let account = "dcr#\(issuer)#secret"
        let trimmed = (secret ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            keychainDelete(account: account)
        } else {
            keychainSet(Data(trimmed.utf8), account: account)
        }
    }

    nonisolated static func registrationSecret(issuer: String) -> String? {
        keychainGet(account: "dcr#\(issuer)#secret").flatMap { String(data: $0, encoding: .utf8) }
    }

    // MARK: - CLI-seeded client secret [T-mcp-cli-oauth-flags]

    /// `minis-mcp-cli add --oauth-client-secret` can't reach the Keychain from
    /// the guest, so it seeds <mcp-servers>/oauth/<name>.secret. Import it
    /// into the Keychain (the authority) and delete the file. Called when the
    /// server's edit form opens and before authorize — the seed is a handoff,
    /// not a storage location. Returns true when a seed was imported.
    @discardableResult
    static func importPendingSecretIfAny(server: String) -> Bool {
        let url = AIChatViewModel.minisMcpServersPersistentDir
            .appendingPathComponent("oauth", isDirectory: true)
            .appendingPathComponent("\(server).secret")
        guard let data = try? Data(contentsOf: url),
              let secret = String(data: data, encoding: .utf8)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !secret.isEmpty else { return false }
        setClientSecret(secret, server: server)
        try? FileManager.default.removeItem(at: url)
        AppLogger(category: "MCPOAuth").info("[SeedSecret] imported CLI-seeded client secret for '\(server)' into Keychain")
        return true
    }

    // MARK: - Token state

    struct StoredTokens: Codable {
        var accessToken: String
        var refreshToken: String?
        /// Epoch seconds; 0 = unknown.
        var expiresAt: TimeInterval
    }

    /// [T-ios-backup-credential-restore] Write tokens back from a backup.
    ///
    /// Narrow entry point so the importer doesn't need `keychainSet` (private)
    /// widened for everyone. Takes the already-decoded blob so the importer
    /// never has to know this type's storage layout.
    static func restoreTokens(_ tokens: StoredTokens, server: String) {
        guard let data = try? JSONEncoder().encode(tokens) else { return }
        keychainSet(data, account: "\(server)#tokens")
    }

    static func tokens(server: String) -> StoredTokens? {
        guard let data = keychainGet(account: "\(server)#tokens") else { return nil }
        return try? JSONDecoder().decode(StoredTokens.self, from: data)
    }

    static func isAuthorized(server: String) -> Bool {
        tokens(server: server) != nil
    }

    /// Sign out: drop Keychain tokens + the guest bridge file. Client secret is
    /// kept (it's configuration, not a session).
    static func signOut(server: String) {
        keychainDelete(account: "\(server)#tokens")
        try? FileManager.default.removeItem(at: bridgeFileURL(server: server))
    }

    /// Full cleanup on server delete: secret + tokens + bridge file.
    static func purge(server: String) {
        keychainDelete(account: "\(server)#secret")
        signOut(server: server)
    }

    // MARK: - RFC 8707 resource indicator [T-mcp-oauth-resource]

    /// Canonical MCP server URI for the `resource` parameter (RFC 8707 §2,
    /// required by the MCP authorization spec in both authorization and
    /// token requests): absolute URI, fragment stripped, no trailing slash.
    /// Returns nil for empty/scheme-less values — the parameter is then
    /// simply omitted (older configs keep working).
    static func canonicalResourceURI(_ raw: String?) -> String? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if let hash = s.firstIndex(of: "#") { s = String(s[..<hash]) }
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), url.scheme != nil, url.host != nil else { return nil }
        return s
    }

    /// Resource URI for a configured server — reads the server's current
    /// `url` from MCPStore so authorize / bridge writes never disagree.
    private static func resourceURI(server: String) -> String? {
        canonicalResourceURI(MCPStore.shared.servers.first(where: { $0.id == server })?.url)
    }

    // MARK: - Guest bridge file

    /// Host URL of the guest-visible token bridge for `server`
    /// (bind-mounted at /var/minis/mcp-servers/oauth/<name>.json).
    nonisolated static func bridgeFileURL(server: String) -> URL {
        AIChatViewModel.minisMcpServersPersistentDir
            .appendingPathComponent("oauth", isDirectory: true)
            .appendingPathComponent("\(server).json")
    }

    /// Write the bridge file the guest transport reads. Includes refresh
    /// material so the daemon can renew tokens without the app's help.
    /// [T-mcp-bridge-unreachable issue #380] Throws when the bridge file cannot be
    /// written OR cannot be read back, so an authorization is never reported as
    /// successful while the guest is unable to see the token.
    ///
    /// The failure this guards against is silent by construction: the host writes
    /// into its App Group and reports success, while the sandbox reads
    /// `/var/minis/mcp-servers` — a symlink that a guest-created placeholder
    /// directory can shadow. Everything on the host side looks fine; the guest
    /// simply never finds a token and reports "not authorized" forever.
    private static func materializeBridge(server: String, oauth: MCPOAuthConfig, tokens: StoredTokens) throws {
        var obj: [String: Any] = [
            "access_token": tokens.accessToken,
            "expires_at": Int(tokens.expiresAt),
            "token_endpoint": oauth.tokenEndpoint,
            "client_id": oauth.clientId,
        ]
        if let rt = tokens.refreshToken { obj["refresh_token"] = rt }
        if let secret = clientSecret(server: server), !secret.isEmpty {
            obj["client_secret"] = secret
        }
        // [T-mcp-oauth-resource] Ship the canonical resource URI so the
        // guest's refresh_token grant sends the same RFC 8707 parameter
        // without recomputing or hardcoding it.
        if let resource = resourceURI(server: server) {
            obj["resource"] = resource
        }
        let log = AppLogger(category: "MCPOAuth")
        let url = bridgeFileURL(server: server)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: obj)
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            log.error("[Bridge] write failed for '\(server)': \(error.localizedDescription)")
            throw OAuthError.exchangeFailed(
                AppLocalized("Could not save the authorization for the sandbox to read.")
                + " (\(error.localizedDescription))"
            )
        }

        // Read back what was just written. A write that "succeeded" into a
        // directory the guest cannot reach is the #380 failure mode, and it is
        // indistinguishable from success unless the bytes are verified here.
        do {
            let readBack = try Data(contentsOf: url)
            guard let parsed = try JSONSerialization.jsonObject(with: readBack) as? [String: Any],
                  (parsed["access_token"] as? String) == tokens.accessToken else {
                throw OAuthError.exchangeFailed(
                    AppLocalized("The saved authorization could not be verified.")
                )
            }
        } catch let e as OAuthError {
            log.error("[Bridge] verify failed for '\(server)': \(e.localizedDescription)")
            throw e
        } catch {
            log.error("[Bridge] read-back failed for '\(server)' at \(url.path): \(error.localizedDescription)")
            throw OAuthError.exchangeFailed(
                AppLocalized("The saved authorization could not be verified.")
                + " (\(error.localizedDescription))"
            )
        }
        // [T-mcp-bridge-guest-verify] The read-back above uses the host URL it
        // just wrote, so it cannot fail in the #380 state. Verify through the
        // guest-visible path in the rootfs data tree as well.
        let guestDir = RootfsManager.shared.dataPath
            .appendingPathComponent(String(AIChatViewModel.minisMcpServersLinuxDir.dropFirst()), isDirectory: true)
        if let problem = guestBridgeProblem(guestDir: guestDir, server: server, accessToken: tokens.accessToken) {
            log.error("[Bridge] guest cannot see the bridge for '\(server)': \(problem)")
            throw OAuthError.exchangeFailed(
                AppLocalized("The saved authorization could not be verified.") + " (\(problem))"
            )
        }
        log.info("[Bridge] materialized + verified for '\(server)' (expiresAt=\(Int(tokens.expiresAt)))")
    }

    /// [T-mcp-bridge-guest-verify] Why the guest cannot read the bridge file at
    /// `guestDir` (the host location of `/var/minis/mcp-servers`), or nil when
    /// it can. lstat, not stat: a guest-made real directory at that path is
    /// exactly the #380 shadow, and following links would hide the difference.
    /// A missing path is accepted: the rootfs has not been mounted yet, and the
    /// next mount links it to the persistent dir that already holds the file.
    private static func guestBridgeProblem(guestDir: URL, server: String, accessToken: String) -> String? {
        var st = stat()
        guard lstat(guestDir.path, &st) == 0 else {
            if errno == ENOENT { return nil }
            return "lstat \(guestDir.path) failed: errno=\(errno)"
        }
        guard (st.st_mode & S_IFMT) == S_IFLNK else {
            // Before the kernel boots, a real directory here (e.g. the legacy
            // pre-mount layout) is migrated and replaced by the link on the
            // next performMount, so the guest will still see the file.
            if !ISHKernel.shared.isBooted { return nil }
            return "\(guestDir.path) is not a link to the config dir (mode=0o\(String(st.st_mode & S_IFMT, radix: 8))); a guest-created directory is shadowing it"
        }
        let resolved = guestDir.resolvingSymlinksInPath().standardized.path
        let expected = AIChatViewModel.minisMcpServersPersistentDir.resolvingSymlinksInPath().standardized.path
        guard resolved == expected else {
            return "\(guestDir.path) links to \(resolved), expected \(expected)"
        }
        let guestFile = guestDir
            .appendingPathComponent("oauth", isDirectory: true)
            .appendingPathComponent("\(server).json")
        guard let data = try? Data(contentsOf: guestFile),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (parsed["access_token"] as? String) == accessToken else {
            return "the token is not readable through \(guestFile.path)"
        }
        return nil
    }

    // MARK: - PKCE Authorization Code flow

    /// Run the interactive authorization for `server`. Presents the system
    /// auth sheet; on success stores tokens (Keychain) and materializes the
    /// guest bridge file.
    ///
    /// [T-mcp-oauth-signin] `expectedIssuer` is the authorization server the
    /// sign-in discovered; a response that names another one is refused
    /// (RFC 9207). `onExchange` is called once the browser has answered and
    /// the token request starts.
    func authorize(server: String, oauth: MCPOAuthConfig, expectedIssuer: String? = nil,
                   onExchange: () -> Void = {}) async throws {
        guard !oauth.clientId.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw OAuthError.badConfig(AppLocalized("Client ID is required."))
        }
        guard let authBase = URL(string: oauth.authorizationEndpoint),
              authBase.scheme?.hasPrefix("http") == true else {
            throw OAuthError.badConfig(AppLocalized("Authorization Endpoint must be a valid https URL."))
        }
        guard URL(string: oauth.tokenEndpoint)?.scheme?.hasPrefix("http") == true else {
            throw OAuthError.badConfig(AppLocalized("Token Endpoint must be a valid https URL."))
        }
        let redirect = (oauth.redirectURI?.isEmpty == false ? oauth.redirectURI! : Self.defaultRedirectURI)
        guard let redirectURL = URL(string: redirect), let scheme = redirectURL.scheme else {
            throw OAuthError.badConfig(AppLocalized("Redirect URI is invalid."))
        }
        // [T-mcp-oauth-loopback] Loopback redirect (the default) → local HTTP
        // server + in-app Safari (RFC 8252; what Google et al. accept).
        // Anything else (custom scheme) → ASWebAuthenticationSession fallback.
        let isLoopback = (scheme == "http" || scheme == "https")
            && ["localhost", "127.0.0.1"].contains(redirectURL.host?.lowercased() ?? "")

        // PKCE verifier/challenge (RFC 7636, S256).
        let verifier = Self.randomURLSafe(length: 64)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8)))
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let state = Self.randomURLSafe(length: 24)

        var comps = URLComponents(url: authBase, resolvingAgainstBaseURL: false)!
        var items = comps.queryItems ?? []
        items.append(contentsOf: [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: oauth.clientId),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            // Ask for a refresh token where the provider supports these hints
            // (Google requires both; other providers ignore unknown params).
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
        ])
        // [T-mcp-oauth-resource] RFC 8707 Resource Indicator — the MCP auth
        // spec REQUIRES it on both the authorization and token requests,
        // valued as the MCP server's canonical URI. Servers that don't
        // understand it must ignore unknown parameters (RFC 6749 §3.1), so
        // this is a compatibility-safe addition.
        let resource = Self.resourceURI(server: server)
        if let resource {
            items.append(URLQueryItem(name: "resource", value: resource))
        }
        if let scopes = oauth.scopes, !scopes.trimmingCharacters(in: .whitespaces).isEmpty {
            items.append(URLQueryItem(name: "scope", value: scopes))
        }
        comps.queryItems = items
        guard let authURL = comps.url else {
            throw OAuthError.badConfig(AppLocalized("Could not build the authorization URL."))
        }

        logger.info("[Authorize] '\(server)' starting (endpointHost=\(authBase.host ?? "?"), mode=\(isLoopback ? "loopback" : "scheme:\(scheme)"))")
        let code: String
        if isLoopback {
            code = try await runLoopbackFlow(authURL: authURL, redirectURL: redirectURL, state: state)
        } else if scheme == "http" || scheme == "https" {
            // A public http(s) redirect can't be intercepted by a native app
            // (that's a web-app flow). Point the user at the loopback form.
            throw OAuthError.badConfig(AppLocalized("An http(s) Redirect URI must use localhost, e.g. \(Self.defaultRedirectURI)."))
        } else {
            code = try await runSchemeFlow(authURL: authURL, scheme: scheme, state: state, expectedIssuer: expectedIssuer)
        }
        onExchange()

        // Token exchange.
        var form: [String: String] = [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirect,
            "client_id": oauth.clientId,
            "code_verifier": verifier,
        ]
        if let secret = Self.clientSecret(server: server), !secret.isEmpty {
            form["client_secret"] = secret
        }
        // [T-mcp-oauth-resource] Same RFC 8707 parameter on the token request.
        if let resource {
            form["resource"] = resource
        }
        var req = URLRequest(url: URL(string: oauth.tokenEndpoint)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = form.map { "\($0.key)=\(Self.formEncode($0.value))" }
            .joined(separator: "&").data(using: .utf8)
        let (data, resp) = try await NetworkSessionFactory.plain(tag: NetworkScope.mcp.tag).data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode < 400 else {
            let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
            // [T-mcp-oauth-signin] The error code decides what happens next,
            // so it is read instead of being shown as a raw body.
            switch MCPOAuthSignInLogic.tokenFailure(body: data, status: status) {
            case .clientRejected:
                logger.error("[Authorize] '\(server)' token exchange HTTP \(status): the client was rejected")
                throw OAuthError.clientRejected
            case .grantRejected:
                logger.error("[Authorize] '\(server)' token exchange HTTP \(status): invalid_grant - tokens cleared")
                Self.signOut(server: server)
                throw OAuthError.grantRejected
            case .other(let detail):
                logger.error("[Authorize] '\(server)' token exchange HTTP \(status)")
                throw OAuthError.exchangeFailed(AppLocalized("Token exchange failed: \(detail)"))
            }
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = obj["access_token"] as? String else {
            throw OAuthError.exchangeFailed(AppLocalized("Token endpoint returned no access_token."))
        }
        let expiresIn = (obj["expires_in"] as? NSNumber)?.doubleValue ?? 0
        let stored = StoredTokens(
            accessToken: access,
            refreshToken: obj["refresh_token"] as? String,
            expiresAt: expiresIn > 0 ? Date().timeIntervalSince1970 + expiresIn : 0
        )
        Self.keychainSet(try JSONEncoder().encode(stored), account: "\(server)#tokens")
        try Self.materializeBridge(server: server, oauth: oauth, tokens: stored)
        logger.info("[Authorize] '\(server)' OK (hasRefresh=\(stored.refreshToken != nil), expiresIn=\(Int(expiresIn))s)")
    }

    // MARK: - Presentation flows

    /// [T-mcp-oauth-loopback] RFC 8252 loopback: local HTTP server on the
    /// redirect URI's port/path + in-app Safari. Mirrors ClaudeOAuthManager.
    private func runLoopbackFlow(authURL: URL, redirectURL: URL, state: String) async throws -> String {
        // Defensive cleanup of a previous failed attempt.
        callbackServer?.stop()
        callbackServer = nil
        // [T-mcp-oauth-signin] A page from the attempt before this one may
        // still be on its way out (a rejected client is registered again and
        // the page opens a second time right away). Presenting over a view
        // controller that is being dismissed is dropped by UIKit without an
        // error, and the caller then waited five minutes for a page nobody
        // could see - found on a device. So the old page is gone, for certain,
        // before the new one goes up, and again before this function returns.
        await dismissSafari()
        let port = UInt16(redirectURL.port ?? Int(Self.loopbackPort))
        let path = redirectURL.path.isEmpty ? "/callback" : redirectURL.path
        let server = OAuthCallbackServer(port: port, callbackPath: path)
        callbackServer = server
        let answer: Result<OAuthCallbackResult, Error>
        do {
            try server.start()
            try presentSafari(url: authURL)
            answer = .success(try await server.waitForCallback(timeout: 300))
        } catch {
            answer = .failure(error)
        }
        server.stop()
        if callbackServer === server { callbackServer = nil }
        await dismissSafari()

        let result: OAuthCallbackResult
        switch answer {
        case .success(let r):
            result = r
        case .failure(let error as OAuthError):
            throw error
        case .failure(let error):
            // [T-mcp-oauth-dcr] OAuthCallbackServer is shared with the Claude /
            // Codex managers, so it reports an error-only callback as a generic
            // provider error. Recognise the cases here rather than widening
            // OAuthCallbackResult, which those flows also depend on.
            // [T-mcp-oauth-signin] Closing the browser page and a page nobody
            // answered are named too: they used to surface as the server's
            // internal "OAuth callback cancelled" text.
            switch MCPOAuthSignInLogic.callbackFailure(message: error.localizedDescription) {
            case .denied: throw OAuthError.denied
            case .cancelled: throw OAuthError.cancelled
            case .timedOut:
                logger.error("[Authorize] no answer from the sign-in page in 300s")
                throw OAuthError.timedOut
            case .clientRejected:
                logger.error("[Authorize] the authorization page rejected the client")
                throw OAuthError.clientRejected
            case .other:
                logger.error("[Authorize] callback failed: \(error.localizedDescription)")
                throw error
            }
        }
        guard result.state == state else {
            throw OAuthError.exchangeFailed(AppLocalized("State mismatch in the OAuth callback."))
        }
        return result.code
    }

    #if os(iOS)
    /// [T-mcp-oauth-signin] Take the sign-in page down and return once it is
    /// really gone. Never waits longer than two seconds: a page the user has
    /// already closed, or one UIKit never reports back on, must not hold the
    /// sign-in up.
    private func dismissSafari() async {
        guard let vc = safariVC else { return }
        safariVC = nil
        guard vc.presentingViewController != nil || vc.isBeingDismissed else { return }
        // Main actor only: the completion handlers and the timeout below all
        // run there, so the flag needs no lock.
        final class Once { var done = false }
        let once = Once()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let finish: @MainActor () -> Void = {
                guard !once.done else { return }
                once.done = true
                cont.resume()
            }
            if vc.isBeingDismissed, let coordinator = vc.transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { _ in
                    MainActor.assumeIsolated { finish() }
                }
            } else {
                vc.dismiss(animated: true) {
                    MainActor.assumeIsolated { finish() }
                }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                finish()
            }
        }
    }
    #else
    private func dismissSafari() async {
        authBrowser.dismiss()
    }
    #endif

    private func runSchemeFlow(authURL: URL, scheme: String, state: String, expectedIssuer: String?) async throws -> String {
        let callbackURL: URL = try await withCheckedThrowingContinuation { cont in
            let session = ASWebAuthenticationSession(url: authURL, callbackURLScheme: scheme) { url, error in
                if let url {
                    cont.resume(returning: url)
                } else if let error, (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                    cont.resume(throwing: OAuthError.cancelled)
                } else {
                    cont.resume(throwing: error ?? OAuthError.cancelled)
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.activeSession = session
            if !session.start() {
                cont.resume(throwing: OAuthError.exchangeFailed(AppLocalized("Could not present the authorization page.")))
            }
        }
        activeSession = nil

        let cbComps = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)
        guard cbComps?.queryItems?.first(where: { $0.name == "state" })?.value == state else {
            throw OAuthError.exchangeFailed(AppLocalized("State mismatch in the OAuth callback."))
        }
        // [T-mcp-oauth-signin] RFC 9207: a response that names its issuer
        // must name the one this sign-in was started with. (The loopback
        // path cannot check it yet: the shared callback server hands back
        // the code and the state only.)
        let iss = cbComps?.queryItems?.first(where: { $0.name == "iss" })?.value
        guard MCPOAuthSignInLogic.issuerMatches(expected: expectedIssuer, received: iss) else {
            logger.error("[Authorize] the response names another issuer (\(iss ?? "")) than the one signed in to")
            throw OAuthError.exchangeFailed(AppLocalized("The sign-in answer came from a different service than the one that was asked."))
        }
        guard let code = cbComps?.queryItems?.first(where: { $0.name == "code" })?.value else {
            let err = cbComps?.queryItems?.first(where: { $0.name == "error" })?.value ?? "no code"
            // [T-mcp-oauth-dcr] `access_denied` is the user saying no on the
            // consent page — report it as a decision, not a raw error code.
            if err == "access_denied" { throw OAuthError.denied }
            if err == "invalid_client" || err == "unauthorized_client" { throw OAuthError.clientRejected }
            throw OAuthError.exchangeFailed(AppLocalized("Authorization failed: \(err)"))
        }
        return code
    }

    #if os(iOS)
    /// Present the authorization page in in-app Safari, on top of whatever is
    /// currently presented (the MCP form sheet). Mirrors ClaudeOAuthManager.
    /// [T-mcp-oauth-signin] The page goes up in the window the user is in:
    /// the foreground-active scene's key window (with two windows on an iPad
    /// the first connected scene is not necessarily that one). With no such
    /// window this throws - it used to return, and the caller then waited
    /// five minutes for a page that was never shown.
    private func presentSafari(url: URL) throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive && $0.keyWindow != nil })
            ?? scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
        guard let scene,
              let root = (scene.keyWindow ?? scene.windows.first(where: { !$0.isHidden }))?.rootViewController else {
            logger.error("[Authorize] no window to show the sign-in page in (scenes=\(scenes.count))")
            throw OAuthError.noWindow
        }
        var topVC = root
        // A view controller on its way out cannot present (see dismissSafari).
        while let presented = topVC.presentedViewController, !presented.isBeingDismissed { topVC = presented }
        let vc = SFSafariViewController(url: url)
        vc.delegate = self
        topVC.present(vc, animated: true)
        safariVC = vc
    }
    #else
    /// macOS: open the authorization page in the default browser; the
    /// loopback callback server receives the code as on iOS.
    private func presentSafari(url: URL) throws {
        authBrowser.present(url)
    }
    #endif

    // MARK: - Browser sign-in [T-mcp-oauth-signin]

    /// The steps of one sign-in, for the form's status line.
    enum SignInPhase: Equatable {
        case discovering
        case registeringAgain
        case waitingForBrowser
        case finishing
    }

    /// "Sign in with browser" as ONE action (GitHub #432): find the
    /// authorization server from the MCP server's own 401, register this app
    /// with it (or reuse the registration), open the sign-in page, exchange
    /// the code and store the tokens. `persist` saves the server entry with
    /// the discovered `oauth` block before the page opens - the sandbox and
    /// the `resource` parameter both read the saved entry.
    ///
    /// A client the authorization server no longer knows is forgotten and
    /// registered again, once. Throws `MCPOAuthDiscovery.DiscoveryError
    /// .dcrUnsupported` when the service has no automatic registration; every
    /// other failure is an error the caller shows.
    @discardableResult
    func signIn(server: String, serverURL: String,
                persist: (MCPOAuthConfig) -> Void,
                progress: (SignInPhase) -> Void) async throws -> MCPOAuthConfig {
        var forceRegister = false
        var attempt = 0
        while true {
            progress(forceRegister ? .registeringAgain : .discovering)
            let outcome = try await MCPOAuthDiscovery.discover(
                serverURL: serverURL, redirectURI: Self.defaultRedirectURI, forceRegister: forceRegister)
            persist(outcome.config)
            // The registration's secret (usually none) is this server's
            // secret now; one left by an earlier manual setup must not ride
            // along with a client it does not belong to.
            Self.setClientSecret(outcome.clientSecret ?? "", server: server)
            progress(.waitingForBrowser)
            do {
                try await authorize(server: server, oauth: outcome.config, expectedIssuer: outcome.issuer,
                                    onExchange: { progress(.finishing) })
                return outcome.config
            } catch OAuthError.clientRejected
                        where MCPOAuthSignInLogic.registersAgain(afterClientRejectedOnAttempt: attempt, dynamic: true) {
                logger.info("[SignIn] '\(server)': issuer=\(outcome.issuer) no longer knows this client - registering again")
                MCPOAuthDiscovery.forgetClientId(issuer: outcome.issuer)
                forceRegister = true
                attempt += 1
            }
        }
    }

    /// "Reset Sign-In": sign out and forget the registration the entry's
    /// `client_id` came from, so the next sign-in registers afresh.
    static func resetSignIn(server: String, clientId: String) {
        purge(server: server)
        let forgotten = MCPOAuthDiscovery.forgetClient(clientId: clientId)
        AppLogger(category: "MCPOAuth").info("[SignIn] reset for '\(server)' (registrations forgotten: \(forgotten))")
    }

    enum Freshness: Equatable {
        /// The token is usable (or carries no expiry to judge by).
        case fresh
        /// It had expired and was renewed just now.
        case renewed
        /// It had expired and the service refused to renew it.
        case needsSignIn
        /// Could not tell (offline, the service did not answer).
        case unknown
    }

    /// Whether the saved sign-in still works, renewing an expired token.
    /// The sandbox renews tokens on its own while it talks to the server;
    /// this is for the settings page, which would otherwise show "Signed in"
    /// over a sign-in the service has already dropped. The sandbox's bridge
    /// file is read first: it holds the newest tokens when the service
    /// rotates refresh tokens.
    func freshness(server: String, oauth: MCPOAuthConfig) async -> Freshness {
        guard var stored = Self.tokens(server: server) else { return .needsSignIn }
        var clientSecret = Self.clientSecret(server: server)
        var resource = Self.resourceURI(server: server)
        if let data = try? Data(contentsOf: Self.bridgeFileURL(server: server)),
           let bridge = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let access = bridge["access_token"] as? String, !access.isEmpty {
            stored.accessToken = access
            stored.refreshToken = (bridge["refresh_token"] as? String) ?? stored.refreshToken
            stored.expiresAt = (bridge["expires_at"] as? NSNumber)?.doubleValue ?? stored.expiresAt
            clientSecret = (bridge["client_secret"] as? String) ?? clientSecret
            resource = (bridge["resource"] as? String) ?? resource
        }
        guard stored.expiresAt > 0, Date().timeIntervalSince1970 > stored.expiresAt - 60 else { return .fresh }
        guard let refresh = stored.refreshToken, !refresh.isEmpty,
              let endpoint = URL(string: oauth.tokenEndpoint), !oauth.clientId.isEmpty else {
            logger.info("[Refresh] '\(server)' expired and has nothing to renew it with")
            Self.signOut(server: server)
            return .needsSignIn
        }
        var form: [String: String] = [
            "grant_type": "refresh_token",
            "refresh_token": refresh,
            "client_id": oauth.clientId,
        ]
        if let clientSecret, !clientSecret.isEmpty { form["client_secret"] = clientSecret }
        if let resource { form["resource"] = resource }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = form.map { "\($0.key)=\(Self.formEncode($0.value))" }
            .joined(separator: "&").data(using: .utf8)
        guard let (data, resp) = try? await NetworkSessionFactory.plain(tag: NetworkScope.mcp.tag).data(for: req),
              let http = resp as? HTTPURLResponse else {
            logger.info("[Refresh] '\(server)' could not reach the token endpoint")
            return .unknown
        }
        guard http.statusCode < 400 else {
            switch MCPOAuthSignInLogic.tokenFailure(body: data, status: http.statusCode) {
            case .clientRejected, .grantRejected:
                logger.error("[Refresh] '\(server)' HTTP \(http.statusCode): the sign-in is no longer accepted - signed out")
                Self.signOut(server: server)
                return .needsSignIn
            case .other:
                logger.error("[Refresh] '\(server)' HTTP \(http.statusCode)")
                return .unknown
            }
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = obj["access_token"] as? String else {
            logger.error("[Refresh] '\(server)' answered without an access_token")
            return .unknown
        }
        let expiresIn = (obj["expires_in"] as? NSNumber)?.doubleValue ?? 0
        let renewed = StoredTokens(
            accessToken: access,
            refreshToken: (obj["refresh_token"] as? String) ?? refresh,
            expiresAt: expiresIn > 0 ? Date().timeIntervalSince1970 + expiresIn : 0)
        Self.restoreTokens(renewed, server: server)
        do {
            try Self.materializeBridge(server: server, oauth: oauth, tokens: renewed)
        } catch {
            logger.error("[Refresh] '\(server)' renewed but the sandbox copy failed: \(error.localizedDescription)")
        }
        logger.info("[Refresh] '\(server)' renewed (expiresIn=\(Int(expiresIn))s)")
        return .renewed
    }

    /// Re-materialize the bridge (e.g. after the user edits the client secret
    /// while already authorized, so the guest sees the new refresh material).
    static func refreshBridgeIfAuthorized(server: String, oauth: MCPOAuthConfig) {
        guard let t = tokens(server: server) else { return }
        // [issue #380] Best-effort: this runs on a settings edit, not on an
        // authorization, so there is no result to report and nothing to abort.
        // It is still logged as an error — the same unreachable-bridge condition
        // that fails an authorize will fail here, and a silent catch is what made
        // #380 invisible in the first place.
        do {
            try materializeBridge(server: server, oauth: oauth, tokens: t)
        } catch {
            AppLogger(category: "MCPOAuth").error("[Bridge] refresh for '\(server)' failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    private static func randomURLSafe(length: Int) -> String {
        let chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        return String((0..<length).compactMap { _ in chars.randomElement() })
    }

    private static func formEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

#if os(iOS)
extension MCPOAuthController: SFSafariViewControllerDelegate {
    /// User closed Safari manually — stop the server, which resumes the
    /// in-flight waitForCallback with "cancelled" (OAuthCallbackServer.stop
    /// serializes against a racing successful callback, see its comments).
    nonisolated func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        MainActor.assumeIsolated {
            // [T-mcp-oauth-signin] Only the page that is up now ends the
            // wait: a late callback from an earlier page used to stop the
            // server of the attempt that followed it.
            guard controller === safariVC else { return }
            callbackServer?.stop()
        }
    }
}
#endif

extension MCPOAuthController: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            #if os(iOS)
            UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.keyWindow }
                .first ?? ASPresentationAnchor()
            #else
            NSApplication.shared.keyWindow ?? ASPresentationAnchor()
            #endif
        }
    }
}
