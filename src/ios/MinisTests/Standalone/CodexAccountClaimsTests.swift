#!/usr/bin/env swift
// [T-ios-codex-account-id-claim] GH #447: a ChatGPT OAuth sign-in on iOS
// stored no account id, so the Chatgpt-Account-Id header was never sent.
// The login path read `chatgpt_account_id` from the top level of the
// id_token, while OpenAI puts it in the namespaced claim object
// "https://api.openai.com/auth" (where the import path and Android read it).
//
//   [1] the shipping CodexTokenStorage + CodexAccountClaims blocks, compiled
//       standalone with fake tokens (never real ones):
//       nested / top-level / both / neither / not a JWT / access_token
//       fallback / backfill of an old sign-in / refresh keeping or replacing
//       the id_token
//   [2] source guards: login, refresh, the per-instance getters and the
//       import path all go through CodexAccountClaims; no claim values logged
//
// Run: swift CodexAccountClaimsTests.swift   (needs swiftc)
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
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let manager = source("Providers/OpenAI/OAuth/CodexOAuthManager.swift")
let store = source("Providers/ProviderConfigStore.swift")

print("[1] CodexAccountClaims, compiled from the shipping source")
if let storage = between(manager, "// BEGIN CodexTokenStorage", "// END CodexTokenStorage"),
   let claims = between(manager, "// BEGIN CodexAccountClaims", "// END CodexAccountClaims") {
    let harness = """
    import Foundation
    \(storage)
    \(claims)
    var fails = 0
    func CHECK(_ label: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(label)"); if !ok { fails += 1 } }

    // A fake JWT: "header.payload.sig", payload base64url without padding.
    func jwt(_ payload: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: payload)
        let b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "eyJhbGciOiJub25lIn0." + b64 + ".sig"
    }
    let ns = "https://api.openai.com/auth"
    let nested = jwt(["email": "a@b.c", ns: ["chatgpt_account_id": "acct-nested", "chatgpt_plan_type": "team"]])
    let topLevel = jwt(["chatgpt_account_id": "acct-top", "chatgpt_plan_type": "plus"])
    let both = jwt(["chatgpt_account_id": "acct-top", "chatgpt_plan_type": "plus",
                    ns: ["chatgpt_account_id": "acct-nested", "chatgpt_plan_type": "team"]])
    let neither = jwt(["email": "a@b.c"])
    let emptyNested = jwt([ns: ["chatgpt_account_id": ""], "chatgpt_account_id": "acct-top"])

    // The login path before the fix, kept as the reference it is measured against.
    func legacyLoginAccountId(_ idToken: String) -> String? {
        CodexAccountClaims.decodeJWTPayload(idToken)?["chatgpt_account_id"] as? String
    }
    CHECK("reference: the old login read missed a nested-only account id", legacyLoginAccountId(nested) == nil)

    var f = CodexAccountClaims.extract(idToken: nested, accessToken: nil)
    CHECK("nested only -> account id and plan", f.accountId == "acct-nested" && f.planType == "team")
    CHECK("nested only -> source id_token/nested", f.source == .idTokenNested)
    f = CodexAccountClaims.extract(idToken: topLevel, accessToken: nil)
    CHECK("top level only -> still read", f.accountId == "acct-top" && f.planType == "plus" && f.source == .idTokenTopLevel)
    f = CodexAccountClaims.extract(idToken: both, accessToken: nil)
    CHECK("both -> the nested object wins", f.accountId == "acct-nested" && f.planType == "team" && f.source == .idTokenNested)
    f = CodexAccountClaims.extract(idToken: emptyNested, accessToken: nil)
    CHECK("an empty nested value falls back to the top level", f.accountId == "acct-top")
    f = CodexAccountClaims.extract(idToken: neither, accessToken: nil)
    CHECK("neither -> nil, no source", f.accountId == nil && f.planType == nil && f.source == nil)
    f = CodexAccountClaims.extract(idToken: "opaque-token", accessToken: "also-opaque")
    CHECK("not a JWT -> nil", f.accountId == nil && f.source == nil)
    f = CodexAccountClaims.extract(idToken: "a.!!!.c", accessToken: nil)
    CHECK("a payload that is not base64 JSON -> nil, no crash", f.accountId == nil)

    f = CodexAccountClaims.extract(idToken: nil, accessToken: nested)
    CHECK("no id_token -> the access_token's claim", f.accountId == "acct-nested" && f.source == .accessTokenNested)
    f = CodexAccountClaims.extract(idToken: neither, accessToken: topLevel)
    CHECK("id_token without the claim -> the access_token's top-level claim", f.accountId == "acct-top" && f.source == .accessTokenTopLevel)
    f = CodexAccountClaims.extract(idToken: nested, accessToken: topLevel)
    CHECK("the id_token wins over the access_token", f.accountId == "acct-nested" && f.source == .idTokenNested)
    f = CodexAccountClaims.extract(idToken: nil, accessToken: "opaque")
    CHECK("an opaque access_token is skipped", f.accountId == nil)

    func token(access: String = "opaque", refresh: String? = "rt-1", id: String?,
               account: String? = nil, plan: String? = nil) -> CodexTokenStorage {
        CodexTokenStorage(accessToken: access, refreshToken: refresh, idToken: id, expireDate: nil,
                          lastRefresh: nil, accountId: account, planType: plan)
    }

    // An old sign-in: the id_token is stored but the account id was not.
    let old = token(id: nested)
    let filled = CodexAccountClaims.backfilled(old)
    CHECK("old sign-in -> backfilled from the stored id_token",
          filled?.accountId == "acct-nested" && filled?.planType == "team")
    CHECK("backfill keeps the tokens", filled?.accessToken == "opaque" && filled?.refreshToken == "rt-1" && filled?.idToken == nested)
    CHECK("backfill from the access_token when no id_token was stored",
          CodexAccountClaims.backfilled(token(access: topLevel, id: nil))?.accountId == "acct-top")
    CHECK("nothing to add -> nil (no write)", CodexAccountClaims.backfilled(token(id: neither)) == nil)
    CHECK("already stored -> nil (no write)",
          CodexAccountClaims.backfilled(token(id: nested, account: "acct-nested", plan: "team")) == nil)
    CHECK("a stored value is never replaced by a backfill",
          CodexAccountClaims.backfilled(token(id: nested, account: "acct-kept"))?.accountId == "acct-kept")

    // Refresh: the response may omit the id_token and the refresh token.
    let before = token(access: "old-access", refresh: "rt-old", id: nested)
    var r = CodexAccountClaims.refreshed(token(access: "new-access", refresh: nil, id: nil),
                                         previous: before, usedRefreshToken: "rt-old")
    CHECK("refresh without id_token keeps the old id_token", r.idToken == nested)
    CHECK("refresh without refresh_token keeps the used one", r.refreshToken == "rt-old")
    CHECK("refresh takes the new access token", r.accessToken == "new-access")
    CHECK("refresh of an old sign-in fills the account id from the kept id_token", r.accountId == "acct-nested")
    let newer = jwt([ns: ["chatgpt_account_id": "acct-2", "chatgpt_plan_type": "business"]])
    r = CodexAccountClaims.refreshed(token(access: "new-access", refresh: "rt-new", id: newer),
                                     previous: token(id: nested, account: "acct-nested", plan: "team"),
                                     usedRefreshToken: "rt-1")
    CHECK("refresh with a new id_token stores it", r.idToken == newer && r.refreshToken == "rt-new")
    CHECK("refresh with a new id_token updates account id and plan", r.accountId == "acct-2" && r.planType == "business")
    r = CodexAccountClaims.refreshed(token(access: "new-access", id: neither),
                                     previous: token(id: nested, account: "acct-nested", plan: "team"),
                                     usedRefreshToken: "rt-1")
    CHECK("a new id_token without the claim keeps the stored account id", r.accountId == "acct-nested" && r.planType == "team")

    exit(fails == 0 ? 0 : 1)
    """
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("codex-claims-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h").path
    try! harness.write(to: src, atomically: true, encoding: .utf8)
    let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
    if cc != 0 {
        print(ccOut); check("harness compiles", false)
    } else {
        let (status, out) = run(bin, [])
        print(out, terminator: "")
        check("harness passes", status == 0)
    }
} else {
    check("CodexTokenStorage / CodexAccountClaims blocks found in CodexOAuthManager.swift", false)
}

print("[2] source guards")
let parse = between(manager, "func parseTokenResponse", "// MARK: - JWT") ?? ""
check("login does not read the claim from the id_token's top level",
      !parse.isEmpty && !parse.contains("claims?[\"chatgpt_account_id\"]"))
check("login extracts through CodexAccountClaims", parse.contains("CodexAccountClaims.extract("))
check("no account id value is logged", !manager.contains("Extracted accountId: \\(") && !manager.contains("logger.info(\"Extracted planType: \\("))
check("refresh goes through CodexAccountClaims.refreshed", manager.contains("CodexAccountClaims.refreshed("))
check("accountId(instanceId:) backfills", between(manager, "func accountId(instanceId", "func planType")?.contains("backfilledStorage(") == true)
check("a backfill never clears a needs-re-login mark", manager.contains("oauthNeedsReauth(instanceId:"))
let importer = between(store, "func decodeCodexTokenFromRawOAuth", "private static func decodeClaudeTokenFromRawOAuth") ?? ""
check("import uses the same extraction", importer.contains("CodexAccountClaims.extract("))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
