#!/usr/bin/env swift
// [T-mcp-oauth-signin] GitHub #432: "Sign in with browser" for a remote MCP
// server stopped at a "Ready to sign in" card whose Continue button did
// nothing. The form built its server entry without an `oauth` block in that
// mode, so the code behind Continue returned at a silent guard; saving the
// form dropped the mode as well. The sign-in is one action now, its decisions
// live in `MCPOAuthSignInLogic` (MCPOAuthDiscovery.swift), and no way out of it
// is silent.
//
//   [1] the SHIPPING decisions, cut out of MCPOAuthDiscovery.swift and run:
//       the registered-client cache (v1 read as v2, redirect URI and secret
//       expiry decide reuse), what a failed token request means
//       (invalid_client / invalid_grant), how a wait for the browser ended,
//       one re-registration per sign-in, the issuer check, which mode a saved
//       entry opens as, what a browser-mode entry is saved with, when the
//       button is enabled
//   [2] source guards on the wiring: the form saves the browser mode and has
//       no silent return on the sign-in path, the controller's sign-in
//       forgets a rejected client and registers again, the sign-in page
//       throws when there is no window, and the card with Continue is gone
//
// The app cannot be linked for a test here (deps/libs/libish_emu.a is
// device-only), so [1] compiles the block on its own: it needs Foundation only.
//
// Run: swift MCPOAuthSignInTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return "" }
    return String(s[r0.upperBound..<r1.lowerBound])
}

let discovery = source("Agent/Session/MCPOAuthDiscovery.swift")
let controller = source("Agent/Session/MCPOAuthController.swift")
let form = source("Views/MCP/MCPFormSheet.swift")

// MARK: - 1. The shipping decisions

print("▶️  1. MCPOAuthSignInLogic (the shipping code)")
let logic = between(discovery, "// BEGIN MCPOAuthSignInLogic\n", "// END MCPOAuthSignInLogic")
check("the logic block is in MCPOAuthDiscovery.swift", !logic.isEmpty)

let driver = #"""

var failed = 0
func expect(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failed += 1 }
}
typealias L = MCPOAuthSignInLogic
let redirect = "http://localhost:54546/callback"
let issuer = "https://auth.example.com"

// --- cache: v1 is read as a v2 record, v2 wins, nothing is rewritten
let v1: [String: Any] = [issuer: "old-client"]
let fromV1 = L.record(issuer: issuer, v2: nil, v1: v1, defaultRedirectURI: redirect)
expect("a v1 entry reads as a registration made with the default redirect URI",
       fromV1 == L.ClientRecord(clientId: "old-client", redirectURI: redirect, registeredAt: 0))
expect("a v1 registration is reused as it is", L.reuse(fromV1, redirectURI: redirect, now: 1_000) == .reuse)
let stored = L.ClientRecord(clientId: "new-client", redirectURI: redirect, registeredAt: 500, secretExpiresAt: 2_000)
let v2: [String: Any] = [issuer: stored.plist]
expect("a v2 record survives the property list round trip",
       L.record(issuer: issuer, v2: v2, v1: nil, defaultRedirectURI: redirect) == stored)
expect("v2 wins over v1 for the same issuer",
       L.record(issuer: issuer, v2: v2, v1: v1, defaultRedirectURI: redirect)?.clientId == "new-client")
expect("another issuer has no registration",
       L.record(issuer: "https://other.example.com", v2: v2, v1: v1, defaultRedirectURI: redirect) == nil)
expect("a damaged v2 value falls back to v1",
       L.record(issuer: issuer, v2: [issuer: "not a record"], v1: v1, defaultRedirectURI: redirect)?.clientId == "old-client")
expect("the cache keys are v1 and v2 of the same name",
       L.cacheKeyV1 == "mcp.oauth.dcr.clients.v1" && L.cacheKeyV2 == "mcp.oauth.dcr.clients.v2")

// --- reuse
expect("no registration: register", L.reuse(nil, redirectURI: redirect, now: 0) != .reuse)
expect("registered for another redirect URI: register again",
       L.reuse(stored, redirectURI: "http://127.0.0.1:54546/callback", now: 1_000) != .reuse)
expect("localhost and 127.0.0.1 are different redirect URIs",
       L.reuse(L.ClientRecord(clientId: "c", redirectURI: "http://127.0.0.1:54546/callback", registeredAt: 1),
               redirectURI: redirect, now: 1) != .reuse)
expect("secret not expired yet: reuse", L.reuse(stored, redirectURI: redirect, now: 1_999) == .reuse)
expect("secret expired: register again", L.reuse(stored, redirectURI: redirect, now: 2_000) != .reuse)
expect("an expiry of 0 means the secret does not expire",
       L.reuse(L.ClientRecord(clientId: "c", redirectURI: redirect, registeredAt: 1, secretExpiresAt: 0),
               redirectURI: redirect, now: 9_999_999_999) == .reuse)
expect("no expiry at all: reuse",
       L.reuse(L.ClientRecord(clientId: "c", redirectURI: redirect, registeredAt: 1),
               redirectURI: redirect, now: 9_999_999_999) == .reuse)

// --- reset: the entry names its client, the cache is kept by issuer
let two: [String: Any] = [issuer: stored.plist,
                          "https://b.example.com": L.ClientRecord(clientId: "b", redirectURI: redirect, registeredAt: 1).plist]
expect("reset finds the issuer of a v2 client", L.issuers(withClientId: "new-client", v2: two, v1: nil) == [issuer])
expect("reset finds the issuer of a v1 client", L.issuers(withClientId: "old-client", v2: two, v1: v1) == [issuer])
expect("reset with an unknown or empty client forgets nothing",
       L.issuers(withClientId: "nobody", v2: two, v1: v1).isEmpty && L.issuers(withClientId: "", v2: two, v1: v1).isEmpty)

// --- a failed token request
func body(_ s: String) -> Data { Data(s.utf8) }
expect("invalid_client: the client was rejected",
       L.tokenFailure(body: body(#"{"error":"invalid_client"}"#), status: 401) == .clientRejected)
expect("unauthorized_client: the client was rejected",
       L.tokenFailure(body: body(#"{"error":"unauthorized_client","error_description":"x"}"#), status: 400) == .clientRejected)
expect("invalid_grant: the grant was rejected",
       L.tokenFailure(body: body(#"{"error":"invalid_grant"}"#), status: 400) == .grantRejected)
expect("another error shows its description",
       L.tokenFailure(body: body(#"{"error":"server_error","error_description":"try later"}"#), status: 500) == .other("try later"))
expect("another error without a description shows its code",
       L.tokenFailure(body: body(#"{"error":"temporarily_unavailable"}"#), status: 503) == .other("temporarily_unavailable"))
expect("a body that is not JSON is shown as it is",
       L.tokenFailure(body: body("Bad Gateway"), status: 502) == .other("Bad Gateway"))
expect("an empty body shows the status", L.tokenFailure(body: Data(), status: 500) == .other("HTTP 500"))

// --- the wait for the browser
expect("Deny is a decision", L.callbackFailure(message: "OAuth error: access_denied") == .denied)
expect("closing the page is a cancel", L.callbackFailure(message: "OAuth callback cancelled") == .cancelled)
expect("no answer is a timeout", L.callbackFailure(message: "OAuth callback timeout") == .timedOut)
expect("an authorization page that rejects the client",
       L.callbackFailure(message: "OAuth error: invalid_client - unknown client") == .clientRejected)
expect("anything else keeps its text", L.callbackFailure(message: "Failed to bind port 54546") == .other("Failed to bind port 54546"))

// --- one re-registration per sign-in, for our own registrations only
expect("a rejected dynamic client is registered again the first time",
       L.registersAgain(afterClientRejectedOnAttempt: 0, dynamic: true))
expect("...and not a second time in the same sign-in",
       !L.registersAgain(afterClientRejectedOnAttempt: 1, dynamic: true))
expect("a Client ID the user typed is never re-registered",
       !L.registersAgain(afterClientRejectedOnAttempt: 0, dynamic: false))

// --- RFC 9207
expect("the same issuer passes", L.issuerMatches(expected: issuer, received: issuer))
expect("a trailing slash is not a different issuer", L.issuerMatches(expected: issuer, received: issuer + "/"))
expect("another issuer is refused", !L.issuerMatches(expected: issuer, received: "https://evil.example.com"))
expect("a response without iss passes", L.issuerMatches(expected: issuer, received: nil))
expect("nothing to compare with passes", L.issuerMatches(expected: nil, received: issuer))

// --- which mode a saved entry opens as
expect("mode dynamic opens as the browser sign-in", L.authKind(hasOAuthBlock: true, mode: "dynamic") == .browser)
expect("mode static opens as the manual form", L.authKind(hasOAuthBlock: true, mode: "static") == .manual)
expect("an unknown mode opens as the manual form", L.authKind(hasOAuthBlock: true, mode: "something-newer") == .manual)
expect("no oauth block opens as None (also the entry the old bug left)", L.authKind(hasOAuthBlock: false, mode: nil) == .none)

// --- what a browser-mode entry is saved with (#432: nothing at all)
let bare = L.browserBlock(discovered: nil)
expect("before the first sign-in the entry keeps its mode", bare.mode == "dynamic" && bare.clientId.isEmpty)
let full = L.browserBlock(discovered: ("cid", "https://a/authorize", "https://a/token", "read write", redirect))
expect("after a sign-in it carries what was discovered",
       full.mode == "dynamic" && full.clientId == "cid" && full.authorizationEndpoint == "https://a/authorize"
           && full.tokenEndpoint == "https://a/token" && full.scopes == "read write" && full.redirectURI == redirect)
expect("saved and reopened, it is the browser sign-in again",
       L.authKind(hasOAuthBlock: true, mode: bare.mode) == .browser && L.authKind(hasOAuthBlock: true, mode: full.mode) == .browser)

// --- the button
expect("a name and a URL enable the button", L.canSignIn(name: "srv", url: "https://x/mcp", busy: false))
expect("no name: disabled", !L.canSignIn(name: "", url: "https://x/mcp", busy: false))
expect("a name of blanks: disabled", !L.canSignIn(name: "   ", url: "https://x/mcp", busy: false))
expect("no URL: disabled", !L.canSignIn(name: "srv", url: " ", busy: false))
expect("while a sign-in runs: disabled", !L.canSignIn(name: "srv", url: "https://x/mcp", busy: true))

print(failed == 0 ? "LOGIC OK" : "LOGIC FAILED \(failed)")
exit(failed == 0 ? 0 : 1)
"""#

let scratch = FileManager.default.temporaryDirectory
    .appendingPathComponent("mcp-oauth-signin-\(UUID().uuidString)", isDirectory: true)
try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: scratch) }
let scratchFile = scratch.appendingPathComponent("main.swift")
try? ("import Foundation\n" + logic + driver).write(to: scratchFile, atomically: true, encoding: .utf8)
if logic.isEmpty {
    check("the decisions ran", false)
} else {
    let run = Process()
    run.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    run.arguments = ["swift", scratchFile.path]
    let pipe = Pipe()
    run.standardOutput = pipe
    run.standardError = pipe
    try? run.run()
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    run.waitUntilExit()
    print(out, terminator: "")
    check("every decision is as expected", run.terminationStatus == 0 && out.contains("LOGIC OK"))
    failures += out.components(separatedBy: "❌").count - 1
}

// MARK: - 2. The wiring

print("▶️  2. the form, the controller and discovery are wired to them")

// The form
let buildConfig = between(form, "private func buildConfig() -> MCPServerConfig {", "private func save()")
check("buildConfig saves an oauth block in the browser mode",
      buildConfig.contains("if authMode == .oauthBrowser") && buildConfig.contains("MCPOAuthSignInLogic.browserBlock")
          && buildConfig.components(separatedBy: "config.oauth = oauth").count == 3)
let populate = between(form, "private func populate() {", "private func buildConfig()")
check("populate opens a dynamic entry as the browser sign-in",
      populate.contains("MCPOAuthSignInLogic.authKind") && populate.contains("authMode = .oauthBrowser")
          && populate.contains("browserOAuth = server.oauth"))
check("the confirmation card and its Continue step are gone",
      !form.contains("pendingDiscovery") && !form.contains("continueBrowserAuthorize")
          && !form.contains("\"Ready to sign in\"") && !form.contains("runDiscovery"))
let signIn = between(form, "private func runBrowserSignIn() async {", "private func resetBrowserSignIn()")
check("the form's sign-in is one call into the controller", signIn.contains("MCPOAuthController.shared.signIn("))
check("the entry is saved with what was discovered before the page opens",
      signIn.contains("browserOAuth = discovered") && signIn.contains("store.add(buildConfig())"))
check("no automatic registration: the manual form, with the reason",
      signIn.contains("case .dcrUnsupported = err") && signIn.contains("authMode = .oauthStatic")
          && signIn.contains("This service does not support automatic registration"))
check("cancel, Deny and a timeout are calm notes, not errors",
      signIn.contains("OAuthError.cancelled") && signIn.contains("OAuthError.denied") && signIn.contains("OAuthError.timedOut"))
check("the notes show under either mode (the switch to the manual form used to hide its own reason)",
      between(form, "private var oauthSection: some View {", "} header: {").contains("if let discoveryNote")
          && !between(form, "private var browserAuthRows: some View {", "private static func phaseText").contains("if let discoveryNote"))
// On a device the reason sat at the bottom of the section, below the fold and
// under the six fields it says to fill in "below".
let manualRows = between(form, "if authMode == .oauthStatic {", "SecureField(")
check("the reason for the manual form is drawn right under the picker, above the Client ID field",
      (manualRows.range(of: "if let manualFallbackNote")?.lowerBound ?? manualRows.endIndex)
          < (manualRows.range(of: "AppLocalized(\"Client ID\")")?.lowerBound ?? manualRows.startIndex)
          && signIn.contains("manualFallbackNote = AppLocalized(\"This service does not support automatic registration"))
check("the button follows canSignIn (a name is required)",
      form.contains(".disabled(!MCPOAuthSignInLogic.canSignIn(name: name, url: url, busy: isAuthorizing))"))
check("Sign Out and Reset Sign-In are offered",
      form.contains("MCPOAuthController.signOut(server:") && form.contains("MCPOAuthController.resetSignIn(server:")
          && form.contains("confirmResetSignIn"))
check("a saved sign-in is checked when the entry opens", form.contains(".task { await checkSignInStillWorks() }")
          && form.contains("== .needsSignIn"))

/// Every `guard … else { return }` of `text` whose else-branch neither logs
/// nor tells the user. A guard that only checks "is there anything to do"
/// before any action started is allowed by naming it in `allowed`.
func silentReturns(in text: String, allowed: [String] = []) -> [String] {
    var out: [String] = []
    let lines = text.components(separatedBy: "\n")
    for (i, line) in lines.enumerated() where line.contains("guard ") || line.contains("else {") {
        guard line.contains("else {") else { continue }
        // Find the guard this `else {` closes (same line or a few lines up).
        var start = i
        while start > 0 && !lines[start].contains("guard ") && i - start < 4 { start -= 1 }
        guard lines[start].contains("guard ") else { continue }
        var bodyLines: [String] = []
        if let r = line.range(of: "else {") {
            let rest = String(line[r.upperBound...])
            if rest.contains("}") { bodyLines = [rest] } else {
                var j = i + 1
                while j < lines.count && !lines[j].trimmingCharacters(in: .whitespaces).hasPrefix("}") {
                    bodyLines.append(lines[j]); j += 1
                }
            }
        }
        let bodyText = bodyLines.joined(separator: "\n")
        let says = bodyText.contains("logger.") || bodyText.contains("oauthError =") || bodyText.contains("throw ")
            || bodyText.contains("return .")
        let header = lines[start...i].joined(separator: " ")
        if !says && bodyText.contains("return") && !allowed.contains(where: { header.contains($0) }) {
            out.append(header.trimmingCharacters(in: .whitespaces))
        }
    }
    return out
}
let formAuthPath = between(form, "private func runBrowserSignIn() async {", "private var stdioSection")
let formSilent = silentReturns(in: formAuthPath, allowed: [
    // Before anything was started: there is no saved sign-in to check.
    "MCPOAuthController.isAuthorized(server: server.id)",
])
check("no way out of the form's sign-in and authorize paths is silent\(formSilent.isEmpty ? "" : " — \(formSilent)")",
      formSilent.isEmpty && !formAuthPath.isEmpty)
check("the guard that was #432 now says so", formAuthPath.contains("has no oauth settings to authorize with")
          && !form.contains("guard let oauth = config.oauth else { return }"))

// The controller
let controllerSignIn = between(controller, "func signIn(server: String, serverURL: String,", "static func resetSignIn")
check("signIn discovers, saves, opens the page, in that order",
      controllerSignIn.range(of: "MCPOAuthDiscovery.discover(") != nil
          && (controllerSignIn.range(of: "persist(outcome.config)")?.lowerBound ?? controllerSignIn.endIndex)
              < (controllerSignIn.range(of: "try await authorize(")?.lowerBound ?? controllerSignIn.startIndex))
check("a rejected client is forgotten and registered again, once",
      controllerSignIn.contains("catch OAuthError.clientRejected")
          && controllerSignIn.contains("MCPOAuthSignInLogic.registersAgain(afterClientRejectedOnAttempt: attempt, dynamic: true)")
          && controllerSignIn.contains("MCPOAuthDiscovery.forgetClientId(issuer: outcome.issuer)")
          && controllerSignIn.contains("forceRegister = true") && controllerSignIn.contains("attempt += 1"))
check("the sign-in checks the issuer of the answer", controllerSignIn.contains("expectedIssuer: outcome.issuer"))
let present = between(controller, "private func presentSafari(url: URL) throws {", "// MARK: - Browser sign-in")
check("no window to show the page in is an error, not a five-minute wait",
      present.contains("throw OAuthError.noWindow") && present.contains("logger.error")
          && controller.contains("try presentSafari(url: authURL)"))
check("the page goes up in the foreground-active scene", present.contains(".foregroundActive"))
let exchange = between(controller, "// Token exchange.", "guard let obj = try? JSONSerialization.jsonObject(with: data)")
check("the token request reads the error code: invalid_grant clears the tokens only",
      exchange.contains("MCPOAuthSignInLogic.tokenFailure(") && exchange.contains("throw OAuthError.clientRejected")
          && exchange.contains("Self.signOut(server: server)") && exchange.contains("throw OAuthError.grantRejected"))
check("the token request carries the resource and the PKCE verifier",
      exchange.contains("\"code_verifier\": verifier") && exchange.contains("form[\"resource\"] = resource"))
let loopback = between(controller, "private func runLoopbackFlow(", "private func runSchemeFlow(")
check("closing the page, Deny and a timeout are told apart",
      loopback.contains("MCPOAuthSignInLogic.callbackFailure(") && loopback.contains("throw OAuthError.cancelled")
          && loopback.contains("throw OAuthError.denied") && loopback.contains("throw OAuthError.timedOut"))
check("the state of the answer is still checked", loopback.contains("guard result.state == state"))
let fresh = between(controller, "func freshness(server: String, oauth: MCPOAuthConfig) async -> Freshness {", "\n    }\n")
check("a refused renewal signs the entry out and says so",
      controller.contains("case .clientRejected, .grantRejected:") && controller.contains("return .needsSignIn") && !fresh.isEmpty)
check("reset signs out and forgets the registration",
      between(controller, "static func resetSignIn(server: String, clientId: String) {", "enum Freshness")
          .contains("purge(server: server)")
          && controller.contains("MCPOAuthDiscovery.forgetClient(clientId: clientId)"))

// Discovery
let discover = between(discovery, "static func discover(serverURL: String, redirectURI: String, forceRegister: Bool = false)", "// MARK: - Steps")
check("discovery reuses a registration only when the decision says so",
      discover.contains("MCPOAuthSignInLogic.reuse(cached, redirectURI: redirectURI")
          && discover.contains("forceRegister") && discover.contains("case .registerAgain"))
check("a new registration is stored as a v2 record with its redirect URI and secret expiry",
      discover.contains("cacheClient(MCPOAuthSignInLogic.ClientRecord(") && discover.contains("redirectURI: redirectURI")
          && discover.contains("secretExpiresAt: made.clientSecretExpiresAt"))
check("the registration's secret goes to the Keychain, not to the entry",
      discover.contains("MCPOAuthController.setRegistrationSecret(made.clientSecret, issuer: issuer)")
          && !between(discovery, "var config = MCPOAuthConfig()", "return Outcome(").contains("ecret"))
let forget = between(discovery, "static func forgetClientId(issuer: String) {", "static func forgetClient(clientId: String)")
check("forgetting a registration drops it from v2 AND v1 (v1 would bring it back)",
      forget.contains("MCPOAuthSignInLogic.cacheKeyV2") && forget.contains("MCPOAuthSignInLogic.cacheKeyV1"))
check("the registration says it is a native app", discovery.contains("\"application_type\": \"native\""))
check("no WWW-Authenticate falls back to the well-known path",
      discovery.contains("comps.path = \"/.well-known/oauth-protected-resource\""))
check("authorization server metadata: RFC 8414, then OIDC discovery",
      discovery.contains("[\"/.well-known/oauth-authorization-server\", \"/.well-known/openid-configuration\"]"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
