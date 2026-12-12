#!/usr/bin/env swift
// [FIX-261029-09] GH #503 / #357 / #216: "Current time (approximate)" sat in
// the middle of the system prompt, so its hourly refresh changed the start of
// every request and the whole cached prefix (system prompt + full history)
// was read again - a ~300k-token chat re-prefilled for minutes.
//
// Now each prompt a person sends carries "[Current time: 2026-10-29 10:42
// +08:00]", stored with the message (RawMessage.sentTime / messages.sent_time)
// and re-sent as stored. Sub agents' reports and system-written rows get none.
// [PAR-261107-01] A scheduled task's fire (GH #201) is stamped like a person's
// prompt again (PAR-261102-02 had taken it out).
// [FIX-261107-09] For a fire, "has text" means the task's own prompt (the
// envelope's runner-written lines stripped), as on Android and Windows.
//
// [FIX-261029-22] A prompt is stamped only when more than 15 minutes passed
// since the session's last stamp (the newest user message that HAS one).
//
// [FIX-261029-23] A prompt without user text (an image, a file, attachments
// alone; spaces only) is never stamped.
//
// 1. compiles the shipping UserMessageTime block and checks it;
// 2. pins the wiring: stored, loaded, synced (COALESCE), backed up, copied on
//    fork, appended on the request side only, gone from the system prompt.
//
// Run: swift UserMessageTimeTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
func source(_ rel: String) -> String {
    let here = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: here.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ begin: String, _ end: String) -> String? {
    guard let b = s.range(of: begin), let e = s.range(of: end, range: b.upperBound..<s.endIndex) else { return nil }
    return String(s[b.upperBound..<e.lowerBound])
}

let conversion = source("Agent/Chat/RawMessage+Conversion.swift")
guard let block = between(conversion, "// BEGIN UserMessageTime\n", "// END UserMessageTime") else {
    print("❌ BEGIN/END UserMessageTime block not found"); exit(1)
}
// [FIX-261107-09] stampText uses ScheduledTaskDetailModel.cleanPrompt (a
// Foundation-only section), so the shipping section is compiled alongside.
guard let detailModel = between(source("Agent/Jobs/ScheduledTaskModels.swift"),
                                "// [T-scheduled-task-detail] BEGIN scheduled-task-detail-model\n",
                                "// [T-scheduled-task-detail] END scheduled-task-detail-model") else {
    print("❌ scheduled-task-detail-model block not found"); exit(1)
}

let tests = #"""
var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
    if !cond { failures += 1 }
}
print("▶️  the stamp")
// 2026-10-29 02:42:30 UTC
let t = Date(timeIntervalSince1970: 1_793_241_750)
let shanghai = UserMessageTime.stamp(t, timeZone: TimeZone(identifier: "Asia/Shanghai")!)
check("minute precision with the numeric offset", shanghai == "2026-10-29 10:42 +08:00", shanghai)
check("UTC reads +00:00", UserMessageTime.stamp(t, timeZone: TimeZone(identifier: "UTC")!) == "2026-10-29 02:42 +00:00")
check("a negative offset", UserMessageTime.stamp(t, timeZone: TimeZone(identifier: "America/New_York")!) == "2026-10-28 22:42 -04:00")
check("the note", UserMessageTime.note(shanghai) == "[Current time: 2026-10-29 10:42 +08:00]")
check("appended after a blank line", UserMessageTime.appending(to: "hello", stamp: shanghai) == "hello\n\n[Current time: 2026-10-29 10:42 +08:00]")
check("an empty text becomes the note alone", UserMessageTime.appending(to: "", stamp: shanghai) == "[Current time: 2026-10-29 10:42 +08:00]")
check("the same stored value gives the same bytes", UserMessageTime.appending(to: "hi", stamp: shanghai) == UserMessageTime.appending(to: "hi", stamp: shanghai))

print("\n▶️  who gets one")
check("a person's prompt", UserMessageTime.stamps(callbackKind: nil))
check("a scheduled task's fire (PAR-261107-01)", UserMessageTime.stamps(callbackKind: "scheduled"))
check("not a sub agent's report", !UserMessageTime.stamps(callbackKind: "finished"))
check("not a sub agent's progress note", !UserMessageTime.stamps(callbackKind: "progress"))
check("not a sub agent's expiry warning", !UserMessageTime.stamps(callbackKind: "expiring"))
check("not an interrupted sub agent", !UserMessageTime.stamps(callbackKind: "interrupted"))
check("not an unknown callback kind", !UserMessageTime.stamps(callbackKind: "something-new"))

print("\n▶️  every 15 minutes, not every prompt (FIX-261029-22)")
let sh = TimeZone(identifier: "Asia/Shanghai")!
// 2026-10-29 10:00:00 +08:00
let ten = Date(timeIntervalSince1970: 1_793_239_200)
let tenStamp = UserMessageTime.stamp(ten, timeZone: sh)
check("the stamp round-trips to its minute", tenStamp == "2026-10-29 10:00 +08:00" && UserMessageTime.date(fromStamp: tenStamp) == ten, tenStamp)
func due(_ seconds: TimeInterval, _ last: String? = tenStamp) -> Bool {
    UserMessageTime.isDue(now: ten.addingTimeInterval(seconds), lastStamp: last)
}
check("the interval is 15 minutes", UserMessageTime.restampInterval == 900)
check("0 minutes later: no stamp", !due(0))
check("14:59 later: no stamp", !due(14 * 60 + 59))
check("exactly 15:00 later: no stamp", !due(15 * 60))
check("15:01 later: stamp", due(15 * 60 + 1))
check("an hour later: stamp", due(3600))
check("no stamp in the session yet (new chat, chat from before stamps): stamp", due(10, nil))
check("the last stamp does not parse: stamp", due(10, "garbage") && due(10, "") && due(10, "2026-10-29 10:00"))
check("the clock is behind the last stamp: stamp", due(-60))
check("a custom interval", !UserMessageTime.isDue(now: ten.addingTimeInterval(60), lastStamp: tenStamp, interval: 120)
      && UserMessageTime.isDue(now: ten.addingTimeInterval(121), lastStamp: tenStamp, interval: 120))
// A time zone change (a flight Shanghai -> Tokyo): the stamp carries its own
// offset, so the gap is absolute time, not a comparison of the strings.
let tokyo = TimeZone(identifier: "Asia/Tokyo")!
let tokyoNow = UserMessageTime.stamp(ten.addingTimeInterval(10 * 60), timeZone: tokyo)
check("time zone change: the strings look 70 minutes apart (\(tokyoNow))", tokyoNow == "2026-10-29 11:10 +09:00")
check("time zone change: 10 real minutes after a +08:00 stamp, no stamp", !due(10 * 60))
check("time zone change: a +09:00 stamp read as absolute time",
      UserMessageTime.date(fromStamp: tokyoNow) == ten.addingTimeInterval(10 * 60))
check("time zone change: 16 real minutes after a -04:00 stamp, stamp",
      UserMessageTime.isDue(now: ten.addingTimeInterval(16 * 60), lastStamp: UserMessageTime.stamp(ten, timeZone: TimeZone(identifier: "America/New_York")!)))
// The stamp is the start of its minute: sent at 10:00:50, stamped "10:00".
// At 10:15:30 only 14:40 really passed, but the model reads "10:00", so it is
// stamped - a message without one is always within 15 minutes of the stamp read.
check("measured from the minute the model reads", due(15 * 60 + 30, UserMessageTime.stamp(ten.addingTimeInterval(50), timeZone: sh)))

print("\n▶️  which stamp is the last one")
typealias Row = (isUser: Bool, sentTime: String?)
check("an empty history has none", UserMessageTime.lastStamp(in: []) == nil)
check("history from before stamps has none", UserMessageTime.lastStamp(in: [(true, nil), (false, nil), (true, nil)]) == nil)
let mixed: [Row] = [(true, "2026-10-29 09:00 +08:00"), (false, nil), (true, tenStamp), (false, nil),
                    (true, nil), (false, nil), (true, nil) /* a sub agent's report */, (false, nil)]
check("the newest user message WITH a stamp, not the newest user message", UserMessageTime.lastStamp(in: mixed) == tenStamp)
check("assistant rows never count", UserMessageTime.lastStamp(in: [(true, tenStamp), (false, "2026-10-29 11:00 +08:00")]) == tenStamp)

// The chain: 10:00 stamped, 10:05 and 10:10 not, 10:16 stamped (16 minutes
// after 10:00, not 6 after 10:10), 10:20 not (4 after 10:16).
var history: [Row] = []
var chain: [String] = []
for minute in [0, 5, 10, 16, 20, 31, 32] {
    let now = ten.addingTimeInterval(TimeInterval(minute * 60))
    let stamp = UserMessageTime.isDue(now: now, lastStamp: UserMessageTime.lastStamp(in: history))
        ? UserMessageTime.stamp(now, timeZone: sh) : nil
    history.append((true, stamp)); history.append((false, nil))
    // A sub agent's report between prompts: no stamp, takes no part.
    history.append((true, nil))
    chain.append(stamp.map { "\(minute)=" + $0.suffix(12) } ?? "\(minute)=-")
}
let expected = ["0=10:00 +08:00", "5=-", "10=-", "16=10:16 +08:00", "20=-", "31=-", "32=10:32 +08:00"]
check("the chain 10:00 / 10:05 / 10:10 / 10:16 / 10:20 / 10:31 / 10:32", chain == expected, "\(chain)")

// An edit re-sent: the cut drops the edited prompt and everything after it,
// then send() decides again against what is left.
var edited: [Row] = [(true, tenStamp), (false, nil), (true, nil), (false, nil)]
edited.removeLast(2)  // edit the 10:05 prompt at 10:20
check("an edit re-sent at 10:20 is decided against 10:00 (stamp)",
      UserMessageTime.isDue(now: ten.addingTimeInterval(20 * 60), lastStamp: UserMessageTime.lastStamp(in: edited)))
var editedFirst: [Row] = [(true, tenStamp), (false, nil)]
editedFirst.removeAll()  // edit the stamped first prompt itself at 10:03
check("editing the stamped prompt itself leaves no stamp, so the re-send is stamped",
      UserMessageTime.isDue(now: ten.addingTimeInterval(3 * 60), lastStamp: UserMessageTime.lastStamp(in: editedFirst)))

print("\n▶️  no user text, no stamp (FIX-261029-23)")
// What send() and the queue ask: user text, a person's prompt, and due.
func sentTime(_ text: String, minute: Int, _ h: [Row]) -> String? {
    let now = ten.addingTimeInterval(TimeInterval(minute * 60))
    guard UserMessageTime.hasText(text), UserMessageTime.stamps(callbackKind: nil),
          UserMessageTime.isDue(now: now, lastStamp: UserMessageTime.lastStamp(in: h)) else { return nil }
    return UserMessageTime.stamp(now, timeZone: sh)
}
check("text has text", UserMessageTime.hasText("look") && UserMessageTime.hasText("  look \n"))
check("an image alone (no typed text) has none", !UserMessageTime.hasText(""))
check("a file alone has none, even in a new chat", sentTime("", minute: 0, []) == nil)
check("an image alone is not stamped in a new chat", sentTime("", minute: 0, []) == nil)
check("an image with text is stamped like any prompt", sentTime("what is this?", minute: 0, []) == tenStamp)
check("spaces and line breaks with an image count as no text", !UserMessageTime.hasText(" \n\t \r\n") && sentTime("  \n ", minute: 30, []) == nil)
var mixedChain: [Row] = []
var mixedOut: [String] = []
for (minute, text) in [(0, "hello"), (5, ""), (16, "and this?")] {
    let st = sentTime(text, minute: minute, mixedChain)
    mixedChain.append((true, st)); mixedChain.append((false, nil))
    mixedOut.append("\(minute)=" + (st.map { String($0.suffix(12)) } ?? "-"))
}
check("10:00 text stamped, 10:05 image alone not (and does not reset the clock), 10:16 text stamped",
      mixedOut == ["0=10:00 +08:00", "5=-", "16=10:16 +08:00"], "\(mixedOut)")

print("\n▶️  a scheduled fire follows the same rule (PAR-261107-01)")
// What send() / the queue ask for a fire: not a helper session, text, kind
// "scheduled", and due. `helper` stands for isHelper.
func fireTime(_ text: String, kind: String?, minute: Int, _ h: [Row], helper: Bool = false, body: String? = nil) -> String? {
    let now = ten.addingTimeInterval(TimeInterval(minute * 60))
    let judged = UserMessageTime.stampText(text, callbackKind: kind, callbackBody: body ?? fireBody)
    guard !helper, UserMessageTime.hasText(judged), UserMessageTime.stamps(callbackKind: kind),
          UserMessageTime.isDue(now: now, lastStamp: UserMessageTime.lastStamp(in: h)) else { return nil }
    return UserMessageTime.stamp(now, timeZone: sh)
}
let fireBody = "[Scheduled task \"daily\"]\ncheck the news"
let fire = "<agent_callback kind=\"scheduled\" job=\"ab12cd34\" title=\"daily\" status=\"running\">\n" + fireBody + "\n</agent_callback>"
check("a fire in a session with no stamp yet: stamped", fireTime(fire, kind: "scheduled", minute: 0, []) == tenStamp)
let afterTen: [Row] = [(true, tenStamp), (false, nil)]
check("a fire 10 minutes after the last stamp: none", fireTime(fire, kind: "scheduled", minute: 10, afterTen) == nil)
check("a fire exactly 15 minutes after: none", fireTime(fire, kind: "scheduled", minute: 15, afterTen) == nil)
check("a fire 16 minutes after: stamped with the delivery time",
      fireTime(fire, kind: "scheduled", minute: 16, afterTen) == UserMessageTime.stamp(ten.addingTimeInterval(16 * 60), timeZone: sh))
check("a fire in a sub agent's session: none", fireTime(fire, kind: "scheduled", minute: 30, afterTen, helper: true) == nil)
check("a fire without text: none", fireTime("  \n", kind: "scheduled", minute: 30, afterTen, body: "  \n") == nil)

print("\n▶️  a fire's text is the task's own prompt (FIX-261107-09)")
check("the round line is stripped", UserMessageTime.stampText(fire, callbackKind: "scheduled", callbackBody: fireBody) == "check the news")
check("the round line of a loop is stripped",
      UserMessageTime.stampText("", callbackKind: "scheduled",
                                callbackBody: "[Scheduled task \"x\" · fire 2 · remaining 3 · loop(60s×5)]\nping") == "ping")
let presetNote = "[This task's first step already ran for you: shell — its call and output follow. Work from that output; re-run only if it failed.]\n"
check("the preset-tool note is stripped",
      UserMessageTime.stampText("", callbackKind: "scheduled", callbackBody: "[Scheduled task \"x\"]\n" + presetNote + "summarise it") == "summarise it")
for empty in ["[Scheduled task \"x\"]\n", "[Scheduled task \"x\"]\n  \n\t", "[Scheduled task \"x\"]\n" + presetNote, ""] {
    check("an empty task prompt has no text (\(empty.debugDescription.prefix(40)))",
          !UserMessageTime.hasText(UserMessageTime.stampText(fire, callbackKind: "scheduled", callbackBody: empty)))
}
check("a fire with an empty task prompt (a rerun target), even when due: none",
      fireTime(fire, kind: "scheduled", minute: 30, afterTen, body: "[Scheduled task \"rerun\"]\n") == nil)
check("... and in a new chat: none", fireTime(fire, kind: "scheduled", minute: 0, [], body: "[Scheduled task \"rerun\"]\n") == nil)
check("a fire with a task prompt, when due: stamped", fireTime(fire, kind: "scheduled", minute: 30, afterTen) != nil)
check("a person's text is judged as it is", UserMessageTime.stampText("  hi \n", callbackKind: nil, callbackBody: nil) == "  hi \n")
check("a person's text that looks like a round line is still text",
      UserMessageTime.hasText(UserMessageTime.stampText("[Scheduled task \"x\"]", callbackKind: nil, callbackBody: nil)))
for kind in ["finished", "progress", "expiring", "interrupted"] {
    check("a \(kind) callback is judged on its own text, and stays unstamped",
          UserMessageTime.stampText(fire, callbackKind: kind, callbackBody: "") == fire
          && fireTime(fire, kind: kind, minute: 30, afterTen) == nil)
}
for kind in ["finished", "progress", "expiring", "interrupted"] {
    check("a sub agent's \(kind) callback, even when due: none", fireTime(fire, kind: kind, minute: 30, afterTen) == nil)
}
check("a person's text is decided as before", fireTime("hi", kind: nil, minute: 16, afterTen) != nil && fireTime("hi", kind: nil, minute: 10, afterTen) == nil)
// The system prompt promises: "a user message without it was sent at most 15
// minutes after the latest stamp before it". A loop fire every minute, with
// person's prompts between: every unstamped user message, fire or typed, is
// within 15 minutes of the stamp before it, and fires take part in the chain.
var loop: [Row] = []
var gaps: [TimeInterval] = []
var loopStamps: [Int] = []
for minute in 0...40 {
    let text = minute % 7 == 3 ? "how is it going?" : fire
    let kind: String? = minute % 7 == 3 ? nil : "scheduled"
    let st = fireTime(text, kind: kind, minute: minute, loop)
    if st != nil { loopStamps.append(minute) }
    if st == nil, let last = UserMessageTime.lastStamp(in: loop).flatMap(UserMessageTime.date(fromStamp:)) {
        gaps.append(ten.addingTimeInterval(TimeInterval(minute * 60)).timeIntervalSince(last))
    }
    loop.append((true, st)); loop.append((false, nil))
}
check("a fire without a stamp is at most 15 minutes after the latest stamp (the system prompt's promise)",
      !gaps.isEmpty && gaps.allSatisfy { $0 <= UserMessageTime.restampInterval }, "\(gaps.max() ?? -1)")
check("a fire every minute is stamped about every 16 minutes, not every minute", loopStamps == [0, 16, 32], "\(loopStamps)")
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("usermsgtime-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! ("import Foundation\n" + detailModel + "\n" + block + "\n" + tests).write(to: main, atomically: true, encoding: .utf8)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
proc.arguments = ["swift", main.path]
try! proc.run(); proc.waitUntilExit()
if proc.terminationStatus != 0 { failures += 1 }

print("\n▶️  wiring")
let prompt = source("Agent/Chat/AIChatViewModel+SystemPrompt.swift")
check("the system prompt carries no clock",
      !prompt.contains("approximateTimeString") && !prompt.contains("Current time (approximate)")
      && !source("Agent/Chat/AIChatViewModel.swift").contains("_cachedTimeString"))
check("the system prompt sentence is unchanged, and now also holds for a scheduled fire (PAR-261107-01)",
      prompt.contains("\"A user message may end with [Current time: YYYY-MM-DD HH:MM ±HH:MM], the time it was sent. \"")
      && prompt.contains("\"It is added only when more than \\(Int(UserMessageTime.restampInterval / 60)) minutes have passed since the previous one, \"")
      && prompt.contains("\"so a user message without it was sent at most \\(Int(UserMessageTime.restampInterval / 60)) minutes after the latest stamp before it. \"")
      && !prompt.contains("Each user message ends with [Current time"))
check("AgentMessage and RawMessage carry it",
      source("Providers/AgentProvider.swift").contains("var sentTime: String? = nil")
      && source("Agent/Chat/ChatStoreModels.swift").contains("var sentTime: String? = nil"))
let send = source("Agent/Chat/AIChatViewModel+Send.swift")
check("a typed prompt, an edit re-sent or a scheduled fire is stamped when due (not in a sub agent's session, not a sub agent's report)",
      send.contains("let stampCallback = AgentCallback.parse(text)\n            if !self.isHelper,\n               UserMessageTime.hasText(UserMessageTime.stampText(text, callbackKind: stampCallback?.kind.rawValue,\n                                                                 callbackBody: stampCallback?.body)),\n               UserMessageTime.stamps(callbackKind: stampCallback?.kind.rawValue) {\n                userMessage.sentTime = self.sentTimeIfDue()"))
let queue = source("Agent/Chat/AIChatViewModel+PromptQueue.swift")
check("both queue deliveries are stamped by the same rule",
      queue.contains("if self.queuedPromptsGetSentTime(queued) { queueAgentMsg.sentTime = self.sentTimeIfDue() }")
      && queue.contains("if queuedPromptsGetSentTime(queued) { queueMsg.sentTime = sentTimeIfDue() }")
      && queue.contains("!isHelper && queued.contains {\n            let callback = AgentCallback.parse($0.text)\n            return UserMessageTime.hasText(UserMessageTime.stampText($0.text, callbackKind: callback?.kind.rawValue,\n                                                                     callbackBody: callback?.body))\n                && UserMessageTime.stamps(callbackKind: callback?.kind.rawValue)\n        }"))
check("creating a task rejects a prompt of spaces alone, except for a rerun target (FIX-261107-09)",
      source("NativeOffloads/ScheduledOffloadBridge.swift").contains("if case .rerun = target {} else if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {\n            return error(\"--prompt required (except for rerun target)\")"))
check("one decision for every path: the session's last stamp, the stamping clock, isDue",
      queue.contains("let now = UserMessageTime.now()\n        let last = UserMessageTime.lastStamp(in: agentHistory.map { ($0.role == .user, $0.sentTime) })\n        return UserMessageTime.isDue(now: now, lastStamp: last) ? UserMessageTime.stamp(now) : nil"))
let stampCalls = [send, queue].map { $0.components(separatedBy: "UserMessageTime.stamp(").count - 1 }.reduce(0, +)
check("no path stamps around it (the only UserMessageTime.stamp( call is in sentTimeIfDue)", stampCalls == 1)
check("the debug clock exists only in debug builds",
      source("Debug/DebugRPCProviderChat.swift").contains("#if DEBUG\n        if let offset = params[\"clockOffsetSeconds\"] as? Double {\n            UserMessageTime.debugClockOffset = offset"))
let persistence = source("Agent/Chat/AIChatViewModel+Persistence.swift")
check("persisted with the message", persistence.contains("raw.sentTime = msg.sentTime"))
check("restored on load", conversion.contains("msg.sentTime = sentTime"))
check("appended on the request side only, after the history filters",
      persistence.contains("let result = Self.dropOrphanedToolParts(withoutBridges, logger: logger)")
      && persistence.contains("return Self.withSentTimes(result)")
      && persistence.contains("guard msg.role == .user, let stamp = msg.sentTime else { return msg }"))
check("a stored stamp on a message without a text part (sent before FIX-261029-23) still goes out as its own part",
      persistence.contains("out.parts.append(.text(UserMessageTime.note(stamp)))"))
let messages = source("Agent/Chat/ChatStore+Messages.swift")
check("written and read in messages.sent_time",
      source("Agent/Chat/ChatStore+Schema.swift").contains("addColumnIfMissing(table: \"messages\", column: \"sent_time\", definition: \"TEXT\")")
      && messages.contains("reasoning_echo, sent_time)") && messages.contains("bindOptionalText(stmt, index: 18, value: message.sentTime)")
      && messages.contains("provider_instance_id, reasoning_echo, sent_time\n")
      && messages.contains("msg.sentTime = sqlite3_column_text(stmt, 15).map { String(cString: $0) }"))
check("sent by sync and merged with COALESCE (an older device cannot erase it)",
      source("Agent/Sync/V2/SyncedTypes.swift").contains("F.optionalString(\"sentTime\",          \\SyncedMessage.sentTime),")
      && source("Agent/Sync/V2/ChatStoreSyncHydrators.swift").contains("sentTime: optionalStringField(record, \"sentTime\")")
      && source("Agent/Chat/ChatStore+SyncRemoteSessions.swift").contains("sent_time = COALESCE(?, sent_time)")
      && source("Agent/Chat/ChatStore+SyncRemoteRecords.swift").contains("raw.sentTime = sqlite3_column_text(stmt, 9)"))
check("backup restore keeps it (export: RawMessage Codable)",
      source("Agent/Chat/ChatStore+BackupRestore.swift").contains("bindText(ins, 15, sentTime)")
      && source("Agent/Backup/BackupImporter+Categories.swift").contains("sentTime: msg.sentTime)"))
check("fork / duplicate copy it", source("Agent/Session/SessionForkManager.swift").contains("newMsg.sentTime = msg.sentTime"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
