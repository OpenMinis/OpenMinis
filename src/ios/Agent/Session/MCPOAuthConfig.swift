import Foundation

/// Non-secret OAuth config stored inside servers.json (syncs with the server).
struct MCPOAuthConfig: Codable, Hashable {
    /// "static" = user-supplied client credentials (this implementation);
    /// "dynamic" reserved for discovery+DCR (design-only for now).
    var mode: String = "static"
    var clientId: String = ""
    var authorizationEndpoint: String = ""
    var tokenEndpoint: String = ""
    /// Space-separated scopes, e.g. "openid email https://www.googleapis.com/auth/calendar".
    var scopes: String?
    /// Custom redirect URI. Default minis-mcp://oauth/callback; Google installed
    /// apps need the reversed-client-id scheme (com.googleusercontent.apps.X:/oauth2redirect).
    var redirectURI: String?
}
