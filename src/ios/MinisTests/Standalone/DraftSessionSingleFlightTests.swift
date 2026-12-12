#!/usr/bin/env swift
// [INV-261108-02] A new chat must become at most one session, and never one
// the user did not ask for. User logs:
//   2026-11-08: a pile of empty "New Chat" rows after switching the model on
//     a new chat (Minis 1.16 (24), iOS 27.2);
//   2026-11-09 20:05 (full log): a never-sent draft (vm=E08856), app to the
//     background for 22 s and back; ChatStore was busy with the foreground
//     interrupted-session scan, then ran TWO createSession calls for that one
//     draft in the same millisecond (514D9B60, 4D456222); the first stayed
//     empty. Both creations logged only when they finished, with no caller.
//
//   [1] the 2026-11-09 scenario with a busy ChatStore and two callers on one
//       draft VM:
//         before e73f76264 (reduced copy of the old function)   -> 2 sessions
//         shipping ensureSessionReturningId (single flight)      -> 1 session
//         shipping model-picker path on a never-sent draft       -> 0 sessions
//         shipping picker path while a send is creating it       -> 1 (joins)
//   [2] source guards: every creation names a reason and its call site is
//       logged; persistence and the model picker never create; lifecycle /
//       foreground code has no path to a creation; a draft pick is applied at
//       creation; an empty new-chat session is discarded when its page leaves
//
// Run: swift DraftSessionSingleFlightTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) { print(ok ? "  ✅ \(label)" : "  ❌ \(label)"); if !ok { failures += 1 } }
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func src(_ p: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(p), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.lowerBound..<r1.lowerBound])
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let persistence = src("Agent/Chat/AIChatViewModel+Persistence.swift")
let vmSrc = src("Agent/Chat/AIChatViewModel.swift")
let picker = src("Views/Providers/SessionModelPicker.swift")
let chatView = src("Views/Chat/AIChatView/AIChatView.swift")

guard let ensure = between(persistence, "    @discardableResult\n    func ensureSessionReturningId(reason: SessionCreationReason,",
                           "\n    /// The one creation behind"),
      let pending = between(persistence, "    func existingOrPendingSessionId() async -> String? {", "\n    }\n").map({ $0 + "\n    }\n" }),
      let reasonEnum = between(persistence, "enum SessionCreationReason: String {", "\n}\n").map({ $0 + "\n}\n" }) else {
    print("❌ shipping functions not found"); exit(1)
}
let pickerResolve = (between(picker, "    private func resolveSessionId() async -> String? {", "\n    }\n").map { $0 + "\n    }\n" } ?? "")
    .replacingOccurrences(of: "private func", with: "func")   // callable from the harness

print("[1] one draft, a busy ChatStore, two callers (the 2026-11-09 log)")
let program = """
import Foundation
struct Log { func info(_ s: String) {} }
let logger = Log()
\(reasonEnum)
// ChatStore stand-in: an actor that is busy (the foreground interrupted-session
// scan held it ~4 s on the user's phone) and counts the sessions it creates.
actor Store {
    var created = 0
    func busy(_ ns: UInt64) async { try? await Task.sleep(nanoseconds: ns) }
    func scanBlocking(_ seconds: Double) { let end = Date().addingTimeInterval(seconds); while Date() < end {} }
    func createSession() -> String { created += 1; return "S\\(created)" }
}
let store = Store()

@MainActor final class OldVM {
    var sessionId: String?
    // Reduced copy of the function as it shipped before e73f76264 (1.16 (24)):
    // check, await the actor, then set - nothing in between holds the place.
    func ensureSessionReturningId() async -> String {
        if let sid = sessionId { return sid }
        let id = await store.createSession()
        sessionId = id
        return id
    }
}

@MainActor final class VM {
    var sessionId: String?
    var draftId: String? = "__new__2EB9056E"
    let vmInstanceId = "E08856"
    var ensureSessionInFlight: Task<String, Never>?
    func createDraftSession() async -> String {
        if let sid = sessionId { return sid }
        let id = await store.createSession()
        sessionId = id
        return id
    }
\(ensure)
\(pending)
}

// The model picker's resolution, verbatim from SessionModelPicker.
@MainActor struct Picker {
    let sessionId: String?
    var existingSessionId: (() async -> String?)?
\(pickerResolve)
}

@MainActor func scenario(_ two: @escaping @MainActor () async -> Void) async {
    // Foreground return: the scan occupies ChatStore while the callers arrive.
    let scan = Task { await store.scanBlocking(0.4) }
    try? await Task.sleep(nanoseconds: 50_000_000)
    await two()
    _ = await scan.value
}

@MainActor func main() async {
    // Before: two callers on one never-sent draft.
    let old = OldVM()
    var before = await store.created
    await scenario {
        async let a = old.ensureSessionReturningId()
        async let b = old.ensureSessionReturningId()
        _ = await (a, b)
    }
    print("R old=\\(await store.created - before)")

    // Shipping single flight: the same two callers.
    let vm = VM()
    before = await store.created
    await scenario {
        async let a = vm.ensureSessionReturningId(reason: .skillToggle)
        async let b = vm.ensureSessionReturningId(reason: .mcpToggle)
        let (x, y) = await (a, b)
        print("R sameId=\\(x == y && x == vm.sessionId)")
    }
    print("R singleFlight=\\(await store.created - before)")

    // Shipping picker on a never-sent draft: two picks while ChatStore is busy.
    let draft = VM()
    before = await store.created
    var kept: [String?] = []
    await scenario {
        let p = Picker(sessionId: nil, existingSessionId: { await draft.existingOrPendingSessionId() })
        async let a = p.resolveSessionId()
        async let b = p.resolveSessionId()
        let (x, y) = await (a, b)
        kept = [x, y]
    }
    print("R pickerDraft=\\(await store.created - before) keptOnDraft=\\(kept.allSatisfy { $0 == nil })")

    // Shipping picker while the send is creating the session: it binds to it.
    let sending = VM()
    before = await store.created
    await scenario {
        let send = Task { await sending.ensureSessionReturningId(reason: .send) }
        await Task.yield()
        let p = Picker(sessionId: nil, existingSessionId: { await sending.existingOrPendingSessionId() })
        let picked = await p.resolveSessionId()
        let sent = await send.value
        print("R pickerJoins=\\(picked == sent)")
    }
    print("R pickerDuringSend=\\(await store.created - before)")
}
await main()
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("draft_single_flight_\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let mainFile = tmp.appendingPathComponent("main.swift")
try! program.write(to: mainFile, atomically: true, encoding: .utf8)
let exe = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-swift-version", "5", mainFile.path, "-o", exe])
guard cs == 0 else { print("❌ compile failed\n\(cout)"); exit(1) }
let out = run(exe, []).1
print(out.split(separator: "\n").filter { $0.hasPrefix("R ") }.map { "     " + $0 }.joined(separator: "\n"))
func r(_ k: String) -> String? {
    out.split(separator: "\n").first { $0.hasPrefix("R \(k)=") }.map { String($0.dropFirst(k.count + 3)).split(separator: " ")[0] }.map(String.init)
}
check("before the fix: two callers on one draft -> 2 sessions (the user's 514D9B60 + 4D456222)", r("old") == "2")
check("shipping single flight: the same two callers -> 1 session, one id for both", r("singleFlight") == "1" && r("sameId") == "true")
check("shipping picker on a never-sent draft -> 0 sessions, the pick stays on the draft",
      r("pickerDraft") == "0" && out.contains("keptOnDraft=true"))
check("shipping picker while a send creates the session -> 1 session, the pick binds to it",
      r("pickerDuringSend") == "1" && r("pickerJoins") == "true")

print("[2] source guards")
let allSwift: [String] = {
    var files: [String] = []
    let e = FileManager.default.enumerator(atPath: iosRoot.path)
    while let f = e?.nextObject() as? String {
        if f.hasSuffix(".swift") && !f.hasPrefix("MinisTests/") { files.append(f) }
    }
    return files
}()
var unnamed: [String] = []
var callers: [String: Int] = [:]
for f in allSwift {
    let s = src(f)
    for line in s.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
        if line.contains("ensureSessionReturningId(") && !line.contains("func ensureSessionReturningId(") {
            if line.contains("ensureSessionReturningId(reason:") { callers[f, default: 0] += 1 } else { unnamed.append(f) }
        }
        if line.contains("ensureSession(") && !line.contains("func ensureSession(") && !line.contains("ensureSession(reason:") {
            unnamed.append(f)
        }
    }
}
check("every creation names a reason (no bare ensureSession calls) \(unnamed)", unnamed.isEmpty)
check("the request is logged with reason and call site before it waits",
      ensure.contains("ensureSession REQUESTED reason=\\(reason.rawValue) by=\\(file):\\(line)"))
check("reasons are explicit actions or own-chat flows only (no lifecycle case)",
      reasonEnum.contains("case send") && reasonEnum.contains("case skillToggle, mcpToggle")
      && reasonEnum.contains("case intent, cli, recap, debug")
      && !reasonEnum.lowercased().contains("foreground") && !reasonEnum.lowercased().contains("lifecycle"))
let lifecycleFiles = ["MinisApp.swift", "Agent/Chat/ChatLifecycleSupport.swift", "Agent/Background/BackgroundKeepAliveManager.swift"]
check("no lifecycle / foreground file calls a creation", lifecycleFiles.allSatisfy { callers[$0] == nil && !src($0).contains("ensureSession(reason:") })
let build = between(persistence, "func buildRawMessage(", "let parts = await Self.storedParts") ?? ""
check("persistence never creates: buildRawMessage only uses an existing / pending session",
      build.contains("guard let sessionId = await existingOrPendingSessionId() else {") && !build.contains("ensureSession"))
check("the model picker never creates: no ensure closure, existing-or-pending + keep on draft",
      !picker.contains("ensureSessionId") && picker.contains("keepOnDraft(.group(groupId: group.id, resolvedEntryId: \"\"))")
      && picker.contains("keepOnDraft(source)")
      && chatView.contains("existingSessionId: { await vm.existingOrPendingSessionId() },")
      && chatView.contains("onDraftChoice: { vm.chooseModelForDraft($0) },"))
check("the picker still ignores taps while a pick is applied",
      picker.components(separatedBy: "guard !isBinding else {").count - 1 == 2)
check("a draft pick is applied when the session is created (tier -1 / tier 0)",
      persistence.contains("if let picked = draftModelSource,") && persistence.contains("[NewSessionDefault] tier=-1 picked-on-draft")
      && persistence.contains("case .group(let groupId, let entryId) where entryId.isEmpty:\n            initialGroupId = groupId")
      && vmSrc.contains("var draftModelSource: SessionModelSource?"))
check("the title bar shows a model picked on a draft",
      src("Views/Chat/AIChatView/AIChatView+NavigationTitle.swift").components(separatedBy: "draftEntryId: vm.draftEntryId)").count - 1 == 4)
let actions = src("Views/ContentView/ContentView+SessionActions.swift")
let content = src("Views/ContentView/ContentView.swift")
check("an empty new-chat session is discarded when its page leaves (stack + split)",
      content.components(separatedBy: "discardEmptyNewChatIfLeft(draftId: outgoingId, incomingId:").count - 1 == 2
      && actions.contains("await Self.tearDownForDeletion([sid])\n            await ChatStore.shared.deleteSession(sid)"))
check("…only if nothing was sent, nothing typed, nothing running, not shown under its real id",
      persistence.contains("!isProcessing, messages.isEmpty, agentHistory.isEmpty, !hasUnsentDraft else { return nil }")
      && persistence.contains("guard await ChatStore.shared.messageCount(sessionId: sid) == 0 else { return nil }")
      && actions.contains("let sid = vm.sessionId, incomingId != sid else { return }")
      && actions.contains("guard vm.chatOnScreenCount == 0,"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
