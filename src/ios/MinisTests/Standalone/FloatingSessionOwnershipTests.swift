// Tests for [FEAT-261108-03] M2: floating windows and minis-open URLs belong
// to the chat that made them. Compiles the real MinisOpenRouting block on its
// own (route / enqueue / expiry) and guards the wiring: the shell tool hands
// the broker its chat, the chat page reports appear / disappear / draft → real
// id, a remote chat gets no floating windows, and deleting or clearing a chat
// destroys its windows.
// Standalone: `swift FloatingSessionOwnershipTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ l: String, _ ok: Bool) {
    if ok { print("  ✅ \(l)") } else { print("  ❌ \(l)"); failures += 1 }
}
let root = FileManager.default.currentDirectoryPath + "/../../"
func src(_ p: String) -> String { (try? String(contentsOfFile: root + p, encoding: .utf8)) ?? "" }
let broker = src("Agent/Chat/ChatURLBrokerage.swift")
let tools = src("Agent/Chat/AIChatViewModel+ConcurrentTools.swift")
let chat = src("Views/Chat/AIChatView/AIChatView.swift")
let chatFloat = src("Views/Chat/AIChatView/AIChatView+Floating.swift")
let deletion = src("Agent/Chat/ChatStore+SessionDeletion.swift")
let clear = src("Agent/Chat/AIChatViewModel+BackgroundTask.swift")
let store = src("Views/Chat/AIChatView/Floating/FloatingWindowStore.swift")
let row = src("Views/ContentView/Sidebar/SessionRow.swift")
let terminal = src("iSH/Terminal/TerminalEmulator.swift")
check("sources readable", [broker, tools, chat, chatFloat, deletion, clear, store, row, terminal].allSatisfy { !$0.isEmpty })

print("▶️  the broker knows which chat a URL came from")
check("both shell capture sites pass the chat that ran the command (parent for a child)",
      tools.contains("let urlOwner = fsSessionId ?? sessionId")
      && tools.contains("MinisOpenURLBroker.shared.offer(u, ownerSessionId: urlOwner, float: capture.float)")
      && tools.contains("MinisOpenURLBroker.shared.offer(u, ownerSessionId: fsSessionId ?? sessionId,")
      && !tools.contains("MinisOpenURLBroker.shared.offer(u)\n"))
check("only a URL for the chat on screen (or no chat) is published",
      broker.contains("case .present:\n            pendingOwnerSessionId = ownerSessionId\n            pendingFloat = float\n            pendingURL = url"))
check("the owner is set before pendingURL fires", broker.range(of: "pendingOwnerSessionId = ownerSessionId")!.lowerBound
      < broker.range(of: "            pendingURL = url")!.lowerBound)
check("the interactive terminal keeps offering without an owner",
      terminal.contains("MinisOpenURLBroker.shared.offer(url)"))
check("a deleted chat's deferred URLs are dropped",
      broker.contains("MinisOpenURLBroker.shared.deferred[sid] = nil"))
check("the chat page re-checks the owner and keeps a mismatched URL for its chat",
      chat.contains("if let owner, owner != vm.sessionId {") && chat.contains("broker.offer(url, ownerSessionId: owner, float: float, activeSessionId: nil)"))
check("a deferred URL opens when its chat appears", chat.contains("presentDeferredMinisOpenURLs(for: sessionId)")
      && chatFloat.contains("MinisOpenURLBroker.shared.takeDeferred(for: sessionId)"))

print("▶️  the chat page drives which windows show")
check("appear: the chat key; a remote chat reports nil (no floating windows)",
      chat.contains("FloatingWindowStore.shared.chatAppeared(key: isReadOnly ? nil : (vm.sessionId ?? vm.draftId))"))
check("disappear: same key, so going back to the list hides them all",
      chat.contains("FloatingWindowStore.shared.chatDisappeared(key: isReadOnly ? nil : (vm.sessionId ?? vm.draftId))")
      && store.contains("guard activeSessionKey == key else { return }"))
check("draft → real id moves the windows", chat.contains("FloatingWindowStore.shared.chatKeyChanged(from: vm.draftId, to: newId)"))
check("windows keep clear of the composer", chat.contains("FloatingWindowStore.shared.setComposerHeight(height)"))

print("▶️  lifecycle")
check("every delete funnel posts chatSessionDidDelete",
      deletion.contains("NotificationCenter.default.post(name: .chatSessionDidDelete, object: id)"))
check("clearChat posts chatSessionDidClear",
      clear.contains("NotificationCenter.default.post(name: .chatSessionDidClear, object: sessionId)"))
check("the store destroys the windows of a deleted or cleared chat",
      store.contains("forName: .chatSessionDidDelete") && store.contains("destroySession(sid, reason: \"deleted\")")
      && store.contains("forName: .chatSessionDidClear") && store.contains("destroySession(sid, reason: \"cleared\")"))
check("the chat list marks a chat holding an unseen window",
      row.contains("floatingBadges.keys.contains(session.id)") && store.contains("FloatingPendingBadges.shared.update(unseen)"))

guard let b = broker.range(of: "// BEGIN MinisOpenRouting"), let e = broker.range(of: "// END MinisOpenRouting") else {
    print("❌ MinisOpenRouting block not found"); exit(1)
}
let harness = "import Foundation\n" + broker[b.lowerBound..<e.lowerBound] + #"""

typealias R = MinisOpenRouting
func p(_ k: String, _ v: Bool) { print("\(k)=\(v)") }
let u1 = URL(string: "https://a.example")!, u2 = URL(string: "https://b.example")!
let t0 = Date(timeIntervalSince1970: 1_000_000)
p("terminalPresents", R.route(owner: nil, active: nil) == .present && R.route(owner: nil, active: "A") == .present)
p("ownerOnScreenPresents", R.route(owner: "A", active: "A") == .present)
p("otherChatDefers", R.route(owner: "B", active: "A") == .deferToOwner)
p("listDefers", R.route(owner: "B", active: nil) == .deferToOwner)
var q: [R.Request] = []
q = R.enqueue(.init(url: u1, ownerSessionId: "B", float: false, createdAt: t0), into: q)
q = R.enqueue(.init(url: u2, ownerSessionId: "B", float: false, createdAt: t0), into: q)
p("plainKeepsLatest", q.count == 1 && q[0].url == u2)
for i in 0..<5 {
    q = R.enqueue(.init(url: URL(string: "https://f\(i).example")!, ownerSessionId: "B", float: true, createdAt: t0), into: q)
}
p("floatsCapped", q.filter(\.float).count == R.maxDeferredFloats && q.filter { !$0.float }.count == 1
    && q.last?.url.host == "f4.example" && !q.contains { $0.url.host == "f0.example" })
let fresh = R.live(q, now: t0.addingTimeInterval(60))
p("freshKept", fresh.count == q.count)
let stale = R.live(q, now: t0.addingTimeInterval(R.deferredLifetime + 1))
p("stalePlainDropped", stale.count == R.maxDeferredFloats && stale.allSatisfy(\.float))
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fso-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift"); try! harness.write(to: main, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let pr = Process(); pr.executableURL = URL(fileURLWithPath: exe); pr.arguments = args
    let pipe = Pipe(); pr.standardOutput = pipe; pr.standardError = pipe
    try! pr.run()
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    pr.waitUntilExit()
    return (pr.terminationStatus, out)
}
let bin = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-o", bin, main.path])
check("MinisOpenRouting compiles on its own", cs == 0)
if cs != 0 { print(cout.split(separator: "\n").filter { $0.contains("error") }.prefix(5).joined(separator: "\n")); exit(1) }
let (_, o) = run(bin, [])
func ok(_ k: String) -> Bool { o.contains("\(k)=true") }
print("▶️  routing (the real code)")
check("the terminal (no chat) and the chat on screen get it at once", ok("terminalPresents") && ok("ownerOnScreenPresents"))
check("another chat's URL never opens here: it waits for its chat", ok("otherChatDefers") && ok("listDefers"))
check("a waiting chat keeps only its latest plain URL", ok("plainKeepsLatest"))
check("…and at most 3 floating requests, newest kept", ok("floatsCapped"))
check("a plain URL expires after the lifetime; floating ones do not", ok("freshKept") && ok("stalePlainDropped"))

print(failures == 0 ? "\n🎉 all checks passed" : "\n❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
