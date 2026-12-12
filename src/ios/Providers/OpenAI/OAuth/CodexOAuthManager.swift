import Foundation
import CryptoKit
import os.log

private let logger = AppLogger(category: "CodexOAuth")

@MainActor
final class CodexOAuthManager: NSObject, ObservableObject {

    static let shared = CodexOAuthManager()

    // MARK: - OAuth Config

    private let authURL = "https://auth.openai.com/oauth/authorize"
    private let tokenURL = "https://auth.openai.com/oauth/token"
    private let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    private let callbackPort: UInt16 = 1455
    private var redirectURI: String { "http://localhost:\(callbackPort)/auth/callback" }
    private let scopes = "openid profile email offline_access"

    private let refreshBuffer: TimeInterval = 5 * 60

    // MARK: - Published State

    @Published private(set) var isAuthenticating = false

    // MARK: - Private

    private var callbackServer: OAuthCallbackServer?
    private let authBrowser = AuthBrowser()

    /// [T-oauth-refresh-race] Instance-level single-flight for token refresh.
    private let refreshSingleFlight = OAuthRefreshSingleFlight<CodexTokenStorage>()

    private override init() {
        super.init()
    }

    // MARK: - Public API (per-instance)

    func isAuthenticated(instanceId: String) -> Bool {
        ProviderKeychainHelper.loadOAuthToken(instanceId: instanceId, as: CodexTokenStorage.self)?.accessToken != nil
    }

    func maskedToken(instanceId: String) -> String? {
        guard let token = ProviderKeychainHelper.loadOAuthToken(instanceId: instanceId, as: CodexTokenStorage.self)?.accessToken else { return nil }
        return ClaudeOAuthManager.maskToken(token)
    }

    func accountId(instanceId: String) -> String? {
        backfilledStorage(instanceId: instanceId)?.accountId
    }

    func planType(instanceId: String) -> String? {
        backfilledStorage(instanceId: instanceId)?.planType
    }

    /// [T-ios-codex-account-id-claim] The stored token, with the account id and
    /// plan filled in from its own tokens when they are missing. Sign-ins made
    /// before the login path read the namespaced claim (GH #447) stored none;
    /// the value is written back once, so no new sign-in is needed. Load and
    /// save run on the main actor with no suspension between them, so a
    /// refresh cannot land in between and have its rotated tokens overwritten.
    private func backfilledStorage(instanceId: String) -> CodexTokenStorage? {
        guard let storage = ProviderKeychainHelper.loadOAuthToken(instanceId: instanceId, as: CodexTokenStorage.self) else { return nil }
        guard let filled = CodexAccountClaims.backfilled(storage) else { return storage }
        // Saving also clears the needs-re-login mark; a token marked dead
        // stays marked, and the value is only returned.
        if !ProviderKeychainHelper.oauthNeedsReauth(instanceId: instanceId) {
            ProviderKeychainHelper.saveOAuthToken(filled, instanceId: instanceId)
            let source = CodexAccountClaims.extract(idToken: storage.idToken, accessToken: storage.accessToken).source
            logger.info("Account claims backfilled (instance: \(instanceId)) hasAccountId=\(filled.accountId != nil) source=\(source?.rawValue ?? "none")")
        }
        return filled
    }

    func login(instanceId: String) async throws {
        logger.info("=== Codex OAuth login started (instance: \(instanceId)) ===")
        // Defensive cleanup: stop any leftover server from a previous failed attempt
        callbackServer?.stop()
        callbackServer = nil
        isAuthenticating = true
        defer {
            isAuthenticating = false
            callbackServer?.stop()
            callbackServer = nil
            authBrowser.dismiss()
        }

        let (verifier, challenge) = generatePKCE()
        let state = generateState()
        logger.info("PKCE generated — verifier length: \(verifier.count), challenge: \(challenge.prefix(16))...")

        // 1. Start local HTTP server
        let server = OAuthCallbackServer(port: callbackPort, callbackPath: "/auth/callback")
        self.callbackServer = server
        try server.start()
        logger.info("Callback server started on port \(self.callbackPort)")

        // 2. Build authorization URL
        var components = URLComponents(string: authURL)!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: scopes),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "id_token_add_organizations", value: "true"),
            URLQueryItem(name: "codex_cli_simplified_flow", value: "true"),
            URLQueryItem(name: "originator", value: "codex_cli_rs"),
        ]
        let authorizationURL = components.url!
        logger.info("Authorization URL: \(authorizationURL.absoluteString)")

        // 3. Open in-app Safari
        authBrowser.present(authorizationURL)

        // 4. Wait for callback (5 min timeout)
        logger.info("Waiting for callback...")
        let result = try await server.waitForCallback(timeout: 300)
        logger.info("Callback received — code length: \(result.code.count), state match: \(result.state == state)")

        // 5. Validate state
        guard result.state == state else {
            logger.error("State mismatch!")
            throw LLMError.providerError(message: "OAuth state mismatch")
        }

        // 6. Exchange code for token
        logger.info("Exchanging code for token...")
        let token = try await exchangeCode(result.code, verifier: verifier)
        logger.info("Token exchange successful")

        ProviderKeychainHelper.saveOAuthToken(token, instanceId: instanceId)
        logger.info("=== Codex OAuth login complete (instance: \(instanceId)) ===")
    }

    func logout(instanceId: String) {
        logger.info("Logout — clearing token (instance: \(instanceId))")
        ProviderKeychainHelper.deleteOAuthToken(instanceId: instanceId)
    }

    /// [FEAT-261021-14] A refresh here serves this instance's requests, so it
    /// follows the instance's route in Settings > Network. Sign-in does not
    /// (it runs before the user picks a route): it stays on the default route.
    func validAccessToken(instanceId: String) async throws -> String {
        try await NetworkSessionFactory.withProvider(instanceId) {
            try await validAccessTokenUnrouted(instanceId: instanceId)
        }
    }

    private func validAccessTokenUnrouted(instanceId: String) async throws -> String {
        guard var storage = ProviderKeychainHelper.loadOAuthToken(instanceId: instanceId, as: CodexTokenStorage.self) else {
            throw LLMError.invalidAPIKey(detail: "Codex: no OAuth token found for instance \(instanceId)")
        }

        let needsRefresh = storage.refreshToken != nil
            && (storage.expireDate.map({ $0.timeIntervalSinceNow <= refreshBuffer }) ?? false)

        if needsRefresh {
            storage = try await refreshTokenGuarded(instanceId: instanceId, existingStorage: storage)
        }

        guard let token = Optional(storage.accessToken), !token.isEmpty else {
            throw LLMError.invalidAPIKey(detail: "Codex: access token is empty for instance \(instanceId)")
        }
        return token
    }

    /// Returns true when the refresh error indicates the refresh token itself
    /// is invalid (revoked, expired, already used) vs a transient network issue.
    /// [T-oauth-refresh-race-classify] Structured classification via the shared
    /// classifier. Codex (ChatGPT OAuth) rotates + rejects reused refresh tokens.
    /// The old bare `refresh_token` substring is dropped: it was the widest
    /// false-positive source (matched benign mentions like refresh_token_expiry);
    /// the precise `invalid_grant` / `refresh_token_reused` codes + auth statuses
    /// cover real revocation without it.
    private func isRefreshTokenInvalid(_ error: LLMError) -> Bool {
        OAuthRefreshErrorClassifier.isTokenInvalid(
            error,
            fatalErrorCodes: ["invalid_grant", "invalid_token", "invalid_request",
                              "unauthorized_client", "refresh_token_reused"]
        )
    }

    /// [T-oauth-refresh-race] Refresh under instance-level single-flight, with a
    /// compare-before-delete backstop on failure so a stale concurrent refresh
    /// never wipes a token another caller just rotated. Mirrors ClaudeOAuthManager.
    private func refreshTokenGuarded(instanceId: String, existingStorage: CodexTokenStorage) async throws -> CodexTokenStorage {
        let staleRefreshToken = existingStorage.refreshToken!
        do {
            return try await refreshSingleFlight.run(instanceId: instanceId) { [weak self] in
                guard let self else { throw LLMError.providerError(message: "OAuth manager deallocated") }
                logger.info("Refreshing Codex token on-demand (instance: \(instanceId))...")
                let refreshed = try await self.performRefresh(refreshToken: staleRefreshToken, previous: existingStorage)
                ProviderKeychainHelper.saveOAuthToken(refreshed, instanceId: instanceId)
                return refreshed
            }
        } catch {
            return try OAuthRefreshCoordinator.resolveAfterRefreshFailure(
                providerName: "Codex",
                staleRefreshToken: staleRefreshToken,
                existingStorage: existingStorage,
                error: error,
                isFatal: { [weak self] in self?.isRefreshTokenInvalid($0) ?? false },
                loadCurrent: { ProviderKeychainHelper.loadOAuthToken(instanceId: instanceId, as: CodexTokenStorage.self) },
                markNeedsReauth: { ProviderKeychainHelper.markOAuthNeedsReauth(instanceId: instanceId) },
                log: { logger.info($0) }
            )
        }
    }

    // MARK: - Legacy singleton Keychain (for migration)

    static let legacyKeychainService = "com.openminis.app.openai-oauth"
    static let legacyKeychainAccount = "token"

    static func loadLegacyToken() -> CodexTokenStorage? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyKeychainService,
            kSecAttrAccount as String: legacyKeychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(CodexTokenStorage.self, from: data)
    }

    static func deleteLegacyToken() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyKeychainService,
            kSecAttrAccount as String: legacyKeychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - PKCE

    private func generatePKCE() -> (verifier: String, challenge: String) {
        var bytes = [UInt8](repeating: 0, count: 64)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let verifier = Data(bytes).base64URLEncodedCodex()

        let hash = SHA256.hash(data: Data(verifier.utf8))
        let challenge = Data(hash).base64URLEncodedCodex()

        return (verifier, challenge)
    }

    private func generateState() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URLEncodedCodex()
    }

    // MARK: - Token Exchange

    private func exchangeCode(_ code: String, verifier: String) async throws -> CodexTokenStorage {
        let body: [String: String] = [
            "grant_type": "authorization_code",
            "client_id": clientID,
            "code": code,
            "redirect_uri": redirectURI,
            "code_verifier": verifier,
        ]

        return try await postTokenRequest(body: body, context: "Token exchange")
    }

    private func performRefresh(refreshToken: String, previous: CodexTokenStorage) async throws -> CodexTokenStorage {
        let body: [String: String] = [
            "grant_type": "refresh_token",
            "client_id": clientID,
            "refresh_token": refreshToken,
            "scope": scopes,
        ]

        let response = try await postTokenRequest(body: body, context: "Token refresh")
        // OpenAI may not return a new refresh token or id_token on every
        // refresh; keep the existing ones, and the account id and plan.
        let storage = CodexAccountClaims.refreshed(response, previous: previous, usedRefreshToken: refreshToken)
        logger.info("Token refresh: idToken \(response.idToken != nil ? "new" : "kept") hasAccountId=\(storage.accountId != nil)")
        return storage
    }

    private func postTokenRequest(body: [String: String], context: String) async throws -> CodexTokenStorage {
        var request = URLRequest(url: URL(string: tokenURL)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let jsonData = try JSONSerialization.data(withJSONObject: body)
        request.httpBody = jsonData

        logger.info("\(context) POST \(self.tokenURL)")

        let (data, response) = try await NetworkSessionFactory.plain().data(for: request)
        let http = response as? HTTPURLResponse
        let statusCode = http?.statusCode ?? -1
        let responseBody = String(data: data, encoding: .utf8) ?? "<binary>"

        logger.info("\(context) Response status: \(statusCode)")

        guard (200..<300).contains(statusCode) else {
            #if DEBUG
            logger.error("\(context) FAILED — status \(statusCode): \(responseBody)")
            #else
            logger.error("\(context) FAILED — status \(statusCode)")
            #endif
            // [T-oauth-refresh-race-classify] Embed real HTTP status structurally.
            throw LLMError.providerError(message: "\(context) failed: " + OAuthRefreshErrorClassifier.makeErrorMessage(status: statusCode, body: responseBody))
        }

        return try parseTokenResponse(data)
    }

    private func parseTokenResponse(_ data: Data) throws -> CodexTokenStorage {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]

        guard let accessToken = json["access_token"] as? String else {
            throw LLMError.decodingError(underlying: NSError(domain: "OAuth", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Missing access_token"]))
        }

        let refreshToken = json["refresh_token"] as? String
        let expiresIn = json["expires_in"] as? TimeInterval
        let expireDate = expiresIn.map { Date().addingTimeInterval($0) }
        let idToken = json["id_token"] as? String

        // Account id and plan, from the id_token or else the access_token.
        // [T-ios-codex-account-id-claim] Read the top level only before
        // GH #447, where OpenAI's id_token does not have them.
        let claims = CodexAccountClaims.extract(idToken: idToken, accessToken: accessToken)
        logger.info("Account claims: hasAccountId=\(claims.accountId != nil) hasPlanType=\(claims.planType != nil) source=\(claims.source?.rawValue ?? "none")")

        return CodexTokenStorage(
            accessToken: accessToken,
            refreshToken: refreshToken,
            idToken: idToken,
            expireDate: expireDate,
            lastRefresh: Date(),
            accountId: claims.accountId,
            planType: claims.planType
        )
    }

    // MARK: - JWT Decode

    /// Decode the payload (segment[1]) of a JWT without signature verification.
    static func decodeJWTPayload(_ jwt: String) -> [String: Any]? {
        CodexAccountClaims.decodeJWTPayload(jwt)
    }
}

// MARK: - Token Storage Model

// BEGIN CodexTokenStorage
struct CodexTokenStorage: Codable {
    let accessToken: String
    let refreshToken: String?
    let idToken: String?
    let expireDate: Date?
    let lastRefresh: Date?
    let accountId: String?
    let planType: String?

    var isExpired: Bool {
        guard let expire = expireDate else { return false }
        return expire < Date()
    }
}
// END CodexTokenStorage

extension CodexTokenStorage: RefreshableOAuthToken {}

// MARK: - Account Claims

// BEGIN CodexAccountClaims
/// [T-ios-codex-account-id-claim] The ChatGPT account id and plan of a Codex
/// sign-in (GH #447). They are sent as the Chatgpt-Account-Id header on Codex
/// inference, model discovery and quota requests.
///
/// OpenAI's tokens carry them in the namespaced claim object
/// "https://api.openai.com/auth"; the top level of the payload is accepted as
/// a fallback. The id_token is read first, then the access_token when it is a
/// JWT with the same claims. Each claim is taken from the first place that has
/// a non-empty value. Same order as Android's
/// OpenAIOAuthManager.claimsFromTokens. Foundation only: a Standalone test
/// compiles this block as it ships.
enum CodexAccountClaims {
    static let namespace = "https://api.openai.com/auth"

    /// Where the account id came from (for logs; never the value).
    enum Source: String {
        case idTokenNested = "id_token/nested"
        case idTokenTopLevel = "id_token/top-level"
        case accessTokenNested = "access_token/nested"
        case accessTokenTopLevel = "access_token/top-level"
    }

    struct Found {
        var accountId: String?
        var planType: String?
        var source: Source?
    }

    /// Decode the payload (segment[1]) of a JWT without signature verification.
    static func decodeJWTPayload(_ jwt: String) -> [String: Any]? {
        let segments = jwt.split(separator: ".")
        guard segments.count >= 2 else { return nil }

        var base64 = String(segments[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        // Pad to multiple of 4
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }

        guard let data = Data(base64Encoded: base64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func extract(idToken: String?, accessToken: String?) -> Found {
        // The places to look, in order, each with its source.
        var places: [([String: Any], Source)] = []
        for (token, nested, top) in [(idToken, Source.idTokenNested, Source.idTokenTopLevel),
                                     (accessToken, Source.accessTokenNested, Source.accessTokenTopLevel)] {
            guard let token, let payload = decodeJWTPayload(token) else { continue }
            if let auth = payload[namespace] as? [String: Any] { places.append((auth, nested)) }
            places.append((payload, top))
        }
        func first(_ claim: String) -> (String, Source)? {
            for (claims, source) in places {
                if let value = claims[claim] as? String, !value.isEmpty { return (value, source) }
            }
            return nil
        }
        let account = first("chatgpt_account_id")
        return Found(accountId: account?.0, planType: first("chatgpt_plan_type")?.0, source: account?.1)
    }

    /// `storage` with a missing account id or plan filled in from its own
    /// tokens; nil when there is nothing to add (so nothing to write). A
    /// stored value is never replaced.
    static func backfilled(_ storage: CodexTokenStorage) -> CodexTokenStorage? {
        guard storage.accountId == nil || storage.planType == nil else { return nil }
        let found = extract(idToken: storage.idToken, accessToken: storage.accessToken)
        let accountId = storage.accountId ?? found.accountId
        let planType = storage.planType ?? found.planType
        guard accountId != storage.accountId || planType != storage.planType else { return nil }
        return CodexTokenStorage(accessToken: storage.accessToken, refreshToken: storage.refreshToken,
                                 idToken: storage.idToken, expireDate: storage.expireDate,
                                 lastRefresh: storage.lastRefresh, accountId: accountId, planType: planType)
    }

    /// The token to save after a refresh: the `response`, keeping what it left
    /// out. The refresh token and the id_token may not come back on every
    /// refresh; without the id_token a sign-in that has no account id stored
    /// could never backfill it. A new id_token's claims replace the stored
    /// ones; a token without them keeps what was stored.
    static func refreshed(_ response: CodexTokenStorage, previous: CodexTokenStorage,
                          usedRefreshToken: String) -> CodexTokenStorage {
        let idToken = response.idToken ?? previous.idToken
        let found = extract(idToken: idToken, accessToken: response.accessToken)
        return CodexTokenStorage(accessToken: response.accessToken,
                                 refreshToken: response.refreshToken ?? usedRefreshToken,
                                 idToken: idToken, expireDate: response.expireDate,
                                 lastRefresh: response.lastRefresh,
                                 accountId: found.accountId ?? previous.accountId,
                                 planType: found.planType ?? previous.planType)
    }
}
// END CodexAccountClaims

// MARK: - Helpers

private extension Data {
    func base64URLEncodedCodex() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
