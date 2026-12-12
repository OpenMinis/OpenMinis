#!/usr/bin/env swift
// [FEAT-261018-11] minis-sessions-cli without --id acts on the chat that ran
// the command — only when the command's fs_context names that chat.
//
// Compiles the REAL `sessions-default-session` block of
// NativeOffloads/SessionsOffloadBridge.swift (between its BEGIN/END markers)
// and checks:
//   [1] an explicit id always wins, exactly as before (even inside a chat)
//   [2] no id + fs_context caller -> that chat, id_source "current_session"
//   [3] no id + no / unknown fs_context ("mounted (…)" fallback) -> missing:
//       the most recently mounted chat is never used as "current"
//   [4] which subcommands default (update/status/messages/open) and which
//       never do (send, retry, anything else)
//   [5] SessionsOffload.m wires every defaulting command through
//       resolve_session with the guest thread's fs_context, and keeps send /
//       retry on their own --session lookup
//
// Run: swift SessionsCliDefaultSessionTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let bridge = source("NativeOffloads/SessionsOffloadBridge.swift")
guard let a = bridge.range(of: "// BEGIN sessions-default-session"),
      let b = bridge.range(of: "// END sessions-default-session") else {
    print("❌ sessions-default-session markers not found"); exit(1)
}
let rules = "import Foundation\n" + String(bridge[a.lowerBound..<b.upperBound])
let objc = source("NativeOffloads/SessionsOffload.m")

// Source checks run here, in the driver, so the compiled program stays pure.
var sourceFailures = 0
func sourceCheck(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { sourceFailures += 1 }
}
func body(of fn: String) -> String {
    guard let s = objc.range(of: "static int \(fn)("),
          let e = objc.range(of: "\n}\n", range: s.upperBound..<objc.endIndex) else { return "" }
    return String(objc[s.lowerBound..<e.upperBound])
}
print("▶️  5. SessionsOffload.m wiring")
sourceCheck("resolve_session passes the guest thread's fs_context",
            objc.contains("callerFsContext:noff_current_fs_context()"))
for (fn, cmd) in [("cmd_update", "update"), ("cmd_status", "status"), ("cmd_messages", "messages"), ("cmd_open", "open")] {
    let b = body(of: fn)
    sourceCheck("\(fn) resolves via resolve_session(@\"\(cmd)\", …)", b.contains("resolve_session(@\"\(cmd)\""))
    sourceCheck("\(fn) reports id_source", b.contains("with_id_source("))
}
for fn in ["cmd_send", "cmd_retry"] {
    let b = body(of: fn)
    sourceCheck("\(fn) does NOT default to the current session", !b.isEmpty && !b.contains("resolve_session("))
    sourceCheck("\(fn) still reads its own --session", b.contains("noff_find_arg(argc, argv, \"--session\")"))
}
print("")

let main = #"""
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
typealias D = SessionsDefaultSession
let A = "AAAAAAAA-0000-0000-0000-000000000001"
let B = "BBBBBBBB-0000-0000-0000-000000000002"
func r(_ cmd: String, given: Bool = false, _ explicit: String? = nil, caller: String? = A, source: String = "fs_context") -> D.Resolution {
    D.resolve(command: cmd, explicitGiven: given, explicit: explicit, callerSid: caller, callerSource: source)
}
func missing(_ x: D.Resolution) -> Bool { if case .missing = x { return true }; return false }

print("▶️  1. explicit id wins")
check("--id B inside chat A -> B (explicit)", r("update", given: true, B) == .use(id: B, idSource: "explicit"))
check("--id B with no context -> B", r("status", given: true, B, caller: nil, source: "mounted (no fs_context)") == .use(id: B, idSource: "explicit"))
check("--id on a non-defaulting command still works", r("frob", given: true, B) == .use(id: B, idSource: "explicit"))
check("bare --id (no value) is an error, never a default", missing(r("update", given: true, nil)))
check("--id \"\" is an error, never a default", missing(r("messages", given: true, "")))

print("\n▶️  2. no id, caller known from fs_context")
for c in ["update", "status", "messages", "open"] {
    check("\(c) -> the calling chat", r(c) == .use(id: A, idSource: "current_session"))
}

print("\n▶️  3. no id, caller NOT known for certain")
check("no fs_context (terminal) -> missing", missing(r("update", caller: B, source: "mounted (no fs_context)")))
check("unknown fs_context -> missing", missing(r("status", caller: B, source: "mounted (unknown fs_context)")))
check("fs_context but nil sid -> missing", missing(r("messages", caller: nil)))
check("fs_context but empty sid -> missing", missing(r("open", caller: "")))
if case .missing(let m) = r("update", caller: B, source: "mounted (no fs_context)") {
    check("message says there is no current session and asks for --id", m.contains("No current session") && m.contains("--id"))
}

print("\n▶️  4. which commands default")
check("exactly update/status/messages/open", D.defaultingCommands == ["update", "status", "messages", "open"])
for c in ["send", "retry", "list", "search", "groups"] {
    check("\(c) never defaults, even inside a chat", missing(r(c)))
}

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)"); exit(1) }
"""#

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sessions-cli-default-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let files: [(String, String)] = [("Rules.swift", rules), ("main.swift", main)]
for (n, c) in files { try! c.write(to: dir.appendingPathComponent(n), atomically: true, encoding: .utf8) }
let bin = dir.appendingPathComponent("t").path
func run(_ exe: String, _ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    try? p.run(); p.waitUntilExit(); return p.terminationStatus
}
guard run("/usr/bin/xcrun", ["swiftc", "-target", "arm64-apple-macos15", "-o", bin] + files.map { dir.appendingPathComponent($0.0).path }) == 0 else {
    print("❌ compile failed"); exit(1)
}
let rc = run(bin, [])
if sourceFailures > 0 { print("❌ \(sourceFailures) source check(s) failed"); exit(1) }
exit(rc)
