import Foundation

// MARK: - Sign-in decisions

// [T-mcp-oauth-signin] The decisions of the browser sign-in that need no UI,
// network or Keychain, so they are tested on their own
// (MinisTests/Standalone/MCPOAuthSignInTests.swift cuts this block out of the
// file and runs it). GitHub #432: the browser sign-in stopped at a
// confirmation card whose Continue button did nothing, and a failure anywhere
// on the path was silent.
// BEGIN MCPOAuthSignInLogic
enum MCPOAuthSignInLogic {

    // MARK: Registered-client cache

    /// One dynamic registration, kept per authorization server (issuer).
    /// v1 kept the `client_id` alone; the redirect URI it was registered with
    /// and the secret's expiry decide whether it can still be used.
    struct ClientRecord: Equatable {
        var clientId: String
        var redirectURI: String
        /// Epoch seconds; 0 for a registration carried over from v1.
        var registeredAt: Double
        /// RFC 7591 `client_secret_expires_at`; nil or 0 = does not expire.
        var secretExpiresAt: Double?

        var plist: [String: Any] {
            var out: [String: Any] = ["clientId": clientId, "redirectURI": redirectURI, "registeredAt": registeredAt]
            if let secretExpiresAt { out["secretExpiresAt"] = secretExpiresAt }
            return out
        }

        init(clientId: String, redirectURI: String, registeredAt: Double, secretExpiresAt: Double? = nil) {
            self.clientId = clientId
            self.redirectURI = redirectURI
            self.registeredAt = registeredAt
            self.secretExpiresAt = secretExpiresAt
        }

        init?(plist: Any?) {
            guard let dict = plist as? [String: Any],
                  let clientId = dict["clientId"] as? String, !clientId.isEmpty,
                  let redirectURI = dict["redirectURI"] as? String else { return nil }
            self.clientId = clientId
            self.redirectURI = redirectURI
            self.registeredAt = (dict["registeredAt"] as? NSNumber)?.doubleValue ?? 0
            self.secretExpiresAt = (dict["secretExpiresAt"] as? NSNumber)?.doubleValue
        }
    }

    static let cacheKeyV1 = "mcp.oauth.dcr.clients.v1"
    static let cacheKeyV2 = "mcp.oauth.dcr.clients.v2"

    /// The registration known for `issuer`: the v2 record, else the v1
    /// `client_id` read as a registration made with the default redirect URI
    /// (the only one v1 builds ever registered). Read-only: old data is
    /// rewritten when the user next signs in, not in bulk.
    static func record(issuer: String, v2: [String: Any]?, v1: [String: Any]?,
                       defaultRedirectURI: String) -> ClientRecord? {
        if let rec = ClientRecord(plist: v2?[issuer]) { return rec }
        if let id = v1?[issuer] as? String, !id.isEmpty {
            return ClientRecord(clientId: id, redirectURI: defaultRedirectURI, registeredAt: 0)
        }
        return nil
    }

    enum Reuse: Equatable {
        case reuse
        case registerAgain(reason: String)
    }

    /// Whether a known registration can serve this sign-in. A redirect URI
    /// other than the registered one is refused by the authorization server
    /// (exact match), and an expired secret fails the token exchange, so both
    /// register again instead of failing later.
    static func reuse(_ record: ClientRecord?, redirectURI: String, now: Double) -> Reuse {
        guard let record else { return .registerAgain(reason: "no registration") }
        if record.redirectURI != redirectURI {
            return .registerAgain(reason: "registered for another redirect URI")
        }
        if let expires = record.secretExpiresAt, expires > 0, expires <= now {
            return .registerAgain(reason: "client secret expired")
        }
        return .reuse
    }

    /// The issuers whose registration is `clientId` - what "Reset Sign-In"
    /// forgets for a server entry, which names its client and not its issuer.
    static func issuers(withClientId clientId: String, v2: [String: Any]?, v1: [String: Any]?) -> [String] {
        guard !clientId.isEmpty else { return [] }
        var out = Set<String>()
        for (issuer, value) in v2 ?? [:] where ClientRecord(plist: value)?.clientId == clientId { out.insert(issuer) }
        for (issuer, value) in v1 ?? [:] where (value as? String) == clientId { out.insert(issuer) }
        return out.sorted()
    }

    // MARK: Failures

    /// What a failed token request means for the next step (the official
    /// TypeScript SDK's `auth()` makes the same split).
    enum TokenFailure: Equatable {
        /// `invalid_client` / `unauthorized_client`: the server no longer
        /// knows this client. A dynamic registration is forgotten and made
        /// again; a Client ID the user typed is theirs to correct.
        case clientRejected
        /// `invalid_grant`: the code or refresh token is no good. Tokens go,
        /// the registration stays, the user signs in again.
        case grantRejected
        case other(String)
    }

    static func tokenFailure(body: Data, status: Int) -> TokenFailure {
        let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let code = (obj?["error"] as? String) ?? ""
        let detail = (obj?["error_description"] as? String) ?? ""
        switch code {
        case "invalid_client", "unauthorized_client": return .clientRejected
        case "invalid_grant": return .grantRejected
        default:
            if !detail.isEmpty { return .other(detail) }
            if !code.isEmpty { return .other(code) }
            let text = String(data: body.prefix(200), encoding: .utf8) ?? ""
            return .other(text.isEmpty ? "HTTP \(status)" : text)
        }
    }

    /// How the wait for the browser's redirect ended, when it did not end
    /// with a code. The loopback server is shared with the provider sign-ins
    /// and reports everything as one error with a message.
    enum CallbackFailure: Equatable {
        case denied
        case cancelled
        case timedOut
        case clientRejected
        case other(String)
    }

    static func callbackFailure(message: String) -> CallbackFailure {
        let m = message.lowercased()
        if m.contains("access_denied") { return .denied }
        if m.contains("invalid_client") || m.contains("unauthorized_client") { return .clientRejected }
        if m.contains("callback cancelled") { return .cancelled }
        if m.contains("callback timeout") { return .timedOut }
        return .other(message)
    }

    /// A rejected client is registered again once per sign-in, and only when
    /// the registration was ours to make.
    static func registersAgain(afterClientRejectedOnAttempt attempt: Int, dynamic: Bool) -> Bool {
        dynamic && attempt == 0
    }

    /// RFC 9207: an authorization response that names its issuer must name
    /// the one the sign-in was started with. A response without `iss` passes.
    static func issuerMatches(expected: String?, received: String?) -> Bool {
        guard let received, !received.isEmpty, let expected, !expected.isEmpty else { return true }
        func norm(_ s: String) -> String {
            var s = s
            while s.hasSuffix("/") { s.removeLast() }
            return s
        }
        return norm(expected) == norm(received)
    }

    // MARK: The form

    enum AuthKind: Equatable {
        case none, browser, manual
    }

    /// Which authorization a saved entry opens as. `mode` is "dynamic" for a
    /// browser sign-in; anything else - "static", a value a newer build
    /// invented, none at all - is the manual form, which shows every field.
    static func authKind(hasOAuthBlock: Bool, mode: String?) -> AuthKind {
        guard hasOAuthBlock else { return .none }
        return mode == "dynamic" ? .browser : .manual
    }

    /// The fields of the `oauth` block a browser-mode entry is saved with:
    /// what the last sign-in discovered, or the bare mode before the first
    /// one. Saving the form never drops the block (#432: it did, and the entry
    /// reopened as "None" with its sign-in gone from the sandbox's view).
    static func browserBlock(discovered: (clientId: String, authorizationEndpoint: String, tokenEndpoint: String,
                                          scopes: String?, redirectURI: String?)?)
        -> (mode: String, clientId: String, authorizationEndpoint: String, tokenEndpoint: String,
            scopes: String?, redirectURI: String?) {
        guard let d = discovered else { return ("dynamic", "", "", "", nil, nil) }
        return ("dynamic", d.clientId, d.authorizationEndpoint, d.tokenEndpoint, d.scopes, d.redirectURI)
    }

    /// The sign-in button needs a name (the key everything is stored under)
    /// and a URL, and nothing already running.
    static func canSignIn(name: String, url: String, busy: Bool) -> Bool {
        !busy && !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !url.trimmingCharacters(in: .whitespaces).isEmpty
    }
}
// END MCPOAuthSignInLogic

/// [T-mcp-oauth-dcr] Discovery + Dynamic Client Registration for remote MCP
/// servers — the half of the MCP authorization spec that lets a user connect
/// WITHOUT pasting a Client ID (issue #315 / #319).
///
/// Everything downstream of a `client_id` already existed
/// (`MCPOAuthController`: PKCE/S256, ASWebAuthenticationSession + loopback,
/// RFC 8707 `resource`, Keychain tokens, refresh). What was missing is how to
/// obtain that `client_id` automatically. This file adds exactly that and then
/// hands a filled-in `MCPOAuthConfig` back to the existing flow, so the manual
/// path is untouched and remains the fallback.
///
/// Chain (MCP authorization spec, 2025-06-18):
///   1. unauthenticated request → 401 + `WWW-Authenticate: Bearer
///      resource_metadata="…"`                                    (RFC 9728 §5.1)
///   2. GET that URL → `authorization_servers[]`                   (RFC 9728)
///   3. GET `<AS>/.well-known/oauth-authorization-server`          (RFC 8414)
///   4. if it advertises `registration_endpoint` → POST it        (RFC 7591)
///      else → report `.dcrUnsupported` so the UI can fall back to manual
///
/// Deliberately NOT doing token work here: that would duplicate logic that
/// already exists and can drift. This type's only output is a config.
enum MCPOAuthDiscovery {

    private static let logger = AppLogger(category: "MCPOAuthDCR")

    // MARK: - Errors

    enum DiscoveryError: LocalizedError {
        /// The AS metadata parsed fine but advertises no `registration_endpoint`.
        /// This is the documented fallback branch, not a failure of ours.
        case dcrUnsupported(issuer: String)
        /// Server answered, but not in a way the spec allows.
        case notProtected
        case malformed(String)
        case registrationRejected(String)
        case network(String)

        var errorDescription: String? {
            switch self {
            case .dcrUnsupported:
                return AppLocalized("This service does not support automatic registration. Enter a Client ID manually.")
            case .notProtected:
                return AppLocalized("This server did not ask for authorization, so there is nothing to connect.")
            case .malformed(let m):
                return m
            case .registrationRejected(let m):
                return m
            case .network(let m):
                return m
            }
        }
    }

    // MARK: - Wire types

    /// RFC 9728 protected resource metadata (only the fields we act on).
    private struct ResourceMetadata: Decodable {
        let resource: String?
        let authorizationServers: [String]?
        enum CodingKeys: String, CodingKey {
            case resource
            case authorizationServers = "authorization_servers"
        }
    }

    /// RFC 8414 authorization server metadata (only the fields we act on).
    struct ASMetadata: Decodable {
        let issuer: String?
        let authorizationEndpoint: String?
        let tokenEndpoint: String?
        let registrationEndpoint: String?
        let codeChallengeMethodsSupported: [String]?
        let scopesSupported: [String]?
        enum CodingKeys: String, CodingKey {
            case issuer
            case authorizationEndpoint = "authorization_endpoint"
            case tokenEndpoint = "token_endpoint"
            case registrationEndpoint = "registration_endpoint"
            case codeChallengeMethodsSupported = "code_challenge_methods_supported"
            case scopesSupported = "scopes_supported"
        }
    }

    /// RFC 7591 client registration response.
    private struct RegistrationResponse: Decodable {
        let clientId: String
        let clientSecret: String?
        /// Epoch seconds; 0 = the secret does not expire.
        let clientSecretExpiresAt: Double?
        enum CodingKeys: String, CodingKey {
            case clientId = "client_id"
            case clientSecret = "client_secret"
            case clientSecretExpiresAt = "client_secret_expires_at"
        }
    }

    // MARK: - Registered-client cache

    /// [T-mcp-oauth-dcr] DCR results are cached BY AS ISSUER, not by MCP
    /// server, because that is the identity the registration actually belongs
    /// to: two MCP servers behind one authorization server should reuse a
    /// single registration rather than each burning a new one (TC-06).
    ///
    /// UserDefaults is the right store here — a `client_id` from an
    /// unauthenticated `/register` is a public identifier, not a secret. Any
    /// `client_secret` goes to the Keychain via the existing
    /// `MCPOAuthController.setClientSecret`, which is where secrets already live.
    /// [T-mcp-oauth-signin] v2 keeps the redirect URI and the secret's expiry
    /// beside the `client_id` (`MCPOAuthSignInLogic.ClientRecord`). v1 is still
    /// read, and left in place for an older build to find.
    private static var cacheV1: [String: Any]? {
        UserDefaults.standard.dictionary(forKey: MCPOAuthSignInLogic.cacheKeyV1)
    }

    private static var cacheV2: [String: Any]? {
        UserDefaults.standard.dictionary(forKey: MCPOAuthSignInLogic.cacheKeyV2)
    }

    static func cachedClient(issuer: String, defaultRedirectURI: String) -> MCPOAuthSignInLogic.ClientRecord? {
        MCPOAuthSignInLogic.record(issuer: issuer, v2: cacheV2, v1: cacheV1, defaultRedirectURI: defaultRedirectURI)
    }

    private static func cacheClient(_ record: MCPOAuthSignInLogic.ClientRecord, issuer: String) {
        var map = cacheV2 ?? [:]
        map[issuer] = record.plist
        UserDefaults.standard.set(map, forKey: MCPOAuthSignInLogic.cacheKeyV2)
    }

    /// Drop a cached registration — used when an AS rejects a `client_id` it
    /// once issued (server-side wipe), so the next attempt re-registers
    /// instead of failing forever on a dead id. Both generations of the cache
    /// go, or the v1 entry would bring the dead id back.
    static func forgetClientId(issuer: String) {
        if var map = cacheV2, map[issuer] != nil {
            map[issuer] = nil
            UserDefaults.standard.set(map, forKey: MCPOAuthSignInLogic.cacheKeyV2)
        }
        if var map = cacheV1, map[issuer] != nil {
            map[issuer] = nil
            UserDefaults.standard.set(map, forKey: MCPOAuthSignInLogic.cacheKeyV1)
        }
        MCPOAuthController.setRegistrationSecret(nil, issuer: issuer)
        logger.info("[DCR] dropped cached client for issuer=\(issuer)")
    }

    /// "Reset Sign-In" for a server entry: forget the registration its
    /// `client_id` came from. Returns how many were forgotten.
    @discardableResult
    static func forgetClient(clientId: String) -> Int {
        let issuers = MCPOAuthSignInLogic.issuers(withClientId: clientId, v2: cacheV2, v1: cacheV1)
        issuers.forEach { forgetClientId(issuer: $0) }
        return issuers.count
    }

    // MARK: - Step 1: 401 → WWW-Authenticate

    /// Parse `resource_metadata="…"` out of a `WWW-Authenticate` header
    /// (RFC 9728 §5.1). Tolerates parameter order, extra parameters, and
    /// unquoted values, which real servers vary on.
    static func resourceMetadataURL(fromWWWAuthenticate header: String) -> URL? {
        guard let range = header.range(of: "resource_metadata", options: .caseInsensitive) else { return nil }
        var rest = header[range.upperBound...].drop(while: { $0 == " " })
        guard rest.first == "=" else { return nil }
        rest = rest.dropFirst().drop(while: { $0 == " " })
        let value: String
        if rest.first == "\"" {
            let body = rest.dropFirst()
            guard let end = body.firstIndex(of: "\"") else { return nil }
            value = String(body[..<end])
        } else {
            value = String(rest.prefix(while: { $0 != "," && $0 != " " }))
        }
        return URL(string: value)
    }

    // MARK: - Public entry

    /// What a discovery attempt produced.
    struct Outcome {
        /// Ready to hand to `MCPOAuthController.authorize`.
        var config: MCPOAuthConfig
        /// AS issuer, for cache bookkeeping and for the confirmation card.
        var issuer: String
        /// True when the client_id came from cache rather than a fresh POST
        /// (TC-06 asserts this).
        var reusedCachedClient: Bool
        /// [T-mcp-oauth-signin] The registration's `client_secret`, when the
        /// authorization server issued one (it rarely does for a public
        /// client). Kept in the Keychain per issuer; the sign-in copies it to
        /// the server's own secret, where the token requests look.
        var clientSecret: String?
    }

    /// Run the whole chain for `serverURL`, returning a config with a
    /// `client_id` filled in.
    ///
    /// Throws `.dcrUnsupported` when the AS advertises no registration
    /// endpoint — the caller is expected to present the existing manual form
    /// rather than treat it as an error (TC-08).
    ///
    /// [T-mcp-oauth-signin] `forceRegister` skips the cached registration: the
    /// sign-in passes it after the authorization server rejected the cached
    /// `client_id`.
    static func discover(serverURL: String, redirectURI: String, forceRegister: Bool = false) async throws -> Outcome {
        guard let mcpURL = URL(string: serverURL), mcpURL.scheme?.hasPrefix("http") == true else {
            throw DiscoveryError.malformed(AppLocalized("The server URL is not valid."))
        }

        // 1. Unauthenticated probe. A 401 is the EXPECTED answer here.
        logger.info("[DCR] probing \(mcpURL.absoluteString)")
        let resourceMetaURL = try await probeForResourceMetadata(mcpURL)

        // 2. RFC 9728 → authorization_servers[]
        let resourceMeta: ResourceMetadata = try await getJSON(resourceMetaURL, label: "protected-resource")
        guard let asBase = resourceMeta.authorizationServers?.first, !asBase.isEmpty else {
            throw DiscoveryError.malformed(AppLocalized("The server did not name an authorization server."))
        }
        // Multiple authorization servers are allowed; we take the first, which
        // is the spec's own ordering hint (TC-04). Logged so a surprise is
        // visible rather than silent.
        if (resourceMeta.authorizationServers?.count ?? 0) > 1 {
            logger.info("[DCR] \(resourceMeta.authorizationServers?.count ?? 0) authorization servers offered — using the first: \(asBase)")
        }

        // 3. RFC 8414 (with the OIDC path as a documented fallback — some
        //    servers only publish there).
        let meta = try await fetchASMetadata(asBase: asBase)
        let issuer = meta.issuer ?? asBase
        guard let authEndpoint = meta.authorizationEndpoint, let tokenEndpoint = meta.tokenEndpoint else {
            throw DiscoveryError.malformed(AppLocalized("The authorization server's metadata is incomplete."))
        }
        // PKCE S256 is mandatory under OAuth 2.1. If a server explicitly lists
        // its methods and S256 is absent, say so plainly rather than starting a
        // flow that cannot succeed.
        if let methods = meta.codeChallengeMethodsSupported, !methods.contains("S256") {
            throw DiscoveryError.malformed(AppLocalized("This authorization server does not support PKCE (S256), which is required."))
        }

        // 4. DCR, or the documented fallback.
        guard let registration = meta.registrationEndpoint, !registration.isEmpty else {
            logger.info("[DCR] issuer=\(issuer) advertises no registration_endpoint — manual fallback")
            throw DiscoveryError.dcrUnsupported(issuer: issuer)
        }

        // [T-mcp-oauth-signin] A registration is reused only while it can
        // still work: same redirect URI, secret not expired, and not just
        // rejected by the server.
        var reused = false
        let clientId: String
        var clientSecret: String?
        let cached = cachedClient(issuer: issuer, defaultRedirectURI: redirectURI)
        let decision: MCPOAuthSignInLogic.Reuse = forceRegister
            ? .registerAgain(reason: "the authorization server rejected the cached client")
            : MCPOAuthSignInLogic.reuse(cached, redirectURI: redirectURI, now: Date().timeIntervalSince1970)
        switch decision {
        case .reuse:
            logger.info("[DCR] reusing cached client for issuer=\(issuer)")
            clientId = cached?.clientId ?? ""
            clientSecret = MCPOAuthController.registrationSecret(issuer: issuer)
            reused = true
            // A registration an older build made (v1: the `client_id` alone)
            // is written in the new form the first time it is used again.
            if let cached, MCPOAuthSignInLogic.ClientRecord(plist: cacheV2?[issuer]) == nil {
                cacheClient(cached, issuer: issuer)
                logger.info("[DCR] carried the v1 registration for issuer=\(issuer) over to v2")
            }
        case .registerAgain(let reason):
            if cached != nil {
                logger.info("[DCR] not reusing the cached client for issuer=\(issuer): \(reason)")
            }
            let made = try await register(endpoint: registration, redirectURI: redirectURI)
            clientId = made.clientId
            clientSecret = made.clientSecret
            cacheClient(MCPOAuthSignInLogic.ClientRecord(
                clientId: made.clientId, redirectURI: redirectURI,
                registeredAt: Date().timeIntervalSince1970,
                secretExpiresAt: made.clientSecretExpiresAt), issuer: issuer)
            MCPOAuthController.setRegistrationSecret(made.clientSecret, issuer: issuer)
            logger.info("[DCR] registered new client for issuer=\(issuer) (secret=\(made.clientSecret != nil))")
        }

        var config = MCPOAuthConfig()
        config.mode = "dynamic"
        config.clientId = clientId
        config.authorizationEndpoint = authEndpoint
        config.tokenEndpoint = tokenEndpoint
        config.redirectURI = redirectURI
        if let scopes = meta.scopesSupported, !scopes.isEmpty {
            config.scopes = scopes.joined(separator: " ")
        }
        return Outcome(config: config, issuer: issuer, reusedCachedClient: reused, clientSecret: clientSecret)
    }

    // MARK: - Steps

    /// Send an unauthenticated request and read the challenge. Falls back to
    /// the well-known path when a server 401s without the header — some
    /// deployments omit it even though RFC 9728 §5.1 says MUST.
    private static func probeForResourceMetadata(_ mcpURL: URL) async throws -> URL {
        var req = URLRequest(url: mcpURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.data(using: .utf8)
        req.timeoutInterval = 20

        let (_, response): (Data, URLResponse)
        do {
            (_, response) = try await NetworkSessionFactory.plain(tag: NetworkScope.mcp.tag).data(for: req)
        } catch {
            throw DiscoveryError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw DiscoveryError.malformed(AppLocalized("The server gave an unexpected response."))
        }
        guard http.statusCode == 401 || http.statusCode == 403 else {
            throw DiscoveryError.notProtected
        }
        let header = http.value(forHTTPHeaderField: "WWW-Authenticate") ?? ""
        if let url = resourceMetadataURL(fromWWWAuthenticate: header) {
            return url
        }
        logger.info("[DCR] 401 without a usable WWW-Authenticate — trying the well-known path")
        guard var comps = URLComponents(url: mcpURL, resolvingAgainstBaseURL: false) else {
            throw DiscoveryError.malformed(AppLocalized("The server URL is not valid."))
        }
        comps.path = "/.well-known/oauth-protected-resource"
        comps.query = nil
        comps.fragment = nil
        guard let url = comps.url else {
            throw DiscoveryError.malformed(AppLocalized("The server URL is not valid."))
        }
        return url
    }

    /// RFC 8414 path first, OIDC discovery second.
    private static func fetchASMetadata(asBase: String) async throws -> ASMetadata {
        guard var comps = URLComponents(string: asBase) else {
            throw DiscoveryError.malformed(AppLocalized("The authorization server URL is not valid."))
        }
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.query = nil
        comps.fragment = nil

        for suffix in ["/.well-known/oauth-authorization-server", "/.well-known/openid-configuration"] {
            comps.path = basePath + suffix
            guard let url = comps.url else { continue }
            do {
                return try await getJSON(url, label: "as-metadata")
            } catch {
                logger.info("[DCR] \(suffix) did not resolve — \(error.localizedDescription)")
                continue
            }
        }
        throw DiscoveryError.malformed(AppLocalized("Could not read the authorization server's metadata."))
    }

    /// RFC 7591. `token_endpoint_auth_method: "none"` marks us a PUBLIC client
    /// — a mobile app cannot hold a client secret, and PKCE is what actually
    /// protects the exchange.
    ///
    /// [T-mcp-oauth-signin] `application_type: "native"` (MCP 2026-07-28): an
    /// OIDC server otherwise assumes a web client and refuses the loopback
    /// redirect URI.
    private static func register(endpoint: String, redirectURI: String) async throws -> RegistrationResponse {
        guard let url = URL(string: endpoint) else {
            throw DiscoveryError.malformed(AppLocalized("The registration endpoint is not valid."))
        }
        let body: [String: Any] = [
            "redirect_uris": [redirectURI],
            "client_name": "Minis",
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
            "application_type": "native",
        ]
        guard JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body) else {
            throw DiscoveryError.malformed(AppLocalized("Could not build the registration request."))
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = data
        req.timeoutInterval = 20

        let (respData, response): (Data, URLResponse)
        do {
            (respData, response) = try await NetworkSessionFactory.plain(tag: NetworkScope.mcp.tag).data(for: req)
        } catch {
            throw DiscoveryError.network(error.localizedDescription)
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...201).contains(code) else {
            // Surface the AS's own error code — "invalid_redirect_uri" is
            // actionable, "registration failed" is not (TC-09).
            let detail = (try? JSONSerialization.jsonObject(with: respData) as? [String: Any])
                .flatMap { ($0?["error_description"] as? String) ?? ($0?["error"] as? String) }
            throw DiscoveryError.registrationRejected(
                detail ?? String(format: AppLocalized("The authorization server refused the registration (HTTP %d)."), code))
        }
        guard let parsed = try? JSONDecoder().decode(RegistrationResponse.self, from: respData) else {
            throw DiscoveryError.malformed(AppLocalized("The registration response could not be read."))
        }
        return parsed
    }

    private static func getJSON<T: Decodable>(_ url: URL, label: String) async throws -> T {
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 20
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await NetworkSessionFactory.plain(tag: NetworkScope.mcp.tag).data(for: req)
        } catch {
            throw DiscoveryError.network(error.localizedDescription)
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            throw DiscoveryError.malformed(String(format: AppLocalized("%@ returned HTTP %d."), label, code))
        }
        guard let parsed = try? JSONDecoder().decode(T.self, from: data) else {
            throw DiscoveryError.malformed(String(format: AppLocalized("%@ returned data that could not be read."), label))
        }
        return parsed
    }
}
