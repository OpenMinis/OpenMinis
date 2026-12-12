#!/usr/bin/env swift
// Crash batch 2026-10-14 (1.16 build 1), the two fixes made from it.
//
// [1] [T-ios-crash-objectdestroy-sendbutton-uaf] iOS 16.0.3 reports with
//     `destroy for ChatSendButton` (x2) and `destroy for
//     CollectionViewMessageListV3` (x1) as the app frame: the next owners in
//     the stale-AIChatView-copy family (CrashBatch0924Tests covers the
//     earlier ones). A child view that STORES a closure capturing AIChatView
//     keeps a copy of it; iOS 16/17 crash destroying that copy. The stored
//     closures must capture one class reference (`vm` or the action channel).
// [2] [T-ios-healthkit-stats-range-crash] HealthKit raised an NSException
//     from enumerateStatisticsFromDate:toDate: inside the results handler,
//     on HealthKit's queue, uncaught.
//
// Run: swift CrashBatch1014Tests.swift
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func slice(_ text: String, from start: String, to end: String) -> String {
    guard let a = text.range(of: start),
          let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return "" }
    return String(text[a.lowerBound..<b.upperBound])
}
/// The stored closures of a call site: every `name: {` argument up to its
/// matching brace on the same or following lines.
func closureArguments(_ call: String) -> [(name: String, body: String)] {
    var out: [(String, String)] = []
    let chars = Array(call)
    var i = 0
    while i < chars.count {
        // find "<identifier>: {"
        if chars[i] == "{", i >= 2, chars[i - 1] == " ", chars[i - 2] == ":" {
            var j = i - 3
            var name = ""
            while j >= 0, chars[j].isLetter || chars[j].isNumber { name = String(chars[j]) + name; j -= 1 }
            var depth = 0, k = i
            while k < chars.count {
                if chars[k] == "{" { depth += 1 }
                if chars[k] == "}" { depth -= 1; if depth == 0 { break } }
                k += 1
            }
            out.append((name, String(chars[i...min(k, chars.count - 1)])))
            i = k
        }
        i += 1
    }
    return out
}

print("▶️  1. ChatSendButton / message list store no AIChatView copy")
let controls = source("Views/Chat/AIChatView/AIChatView+ComposerControls.swift")
let button = slice(controls, from: "ChatSendButton(vm: vm,", to: "composerActions.send(.enqueue) })")
check("ChatSendButton call site located", !button.isEmpty)
check("onSend goes through the channel with an explicit capture",
      button.contains("onSend: { [composerActions] in _ = composerActions.send(.send) }"))
check("onEnqueue goes through the channel with an explicit capture",
      button.contains("onEnqueue: { [composerActions] in _ = composerActions.send(.enqueue) }"))
check("no performSend()/performEnqueue() call left in the stored closures",
      !button.contains("{ performSend() }") && !button.contains("{ performEnqueue() }"))

let area = source("Views/Chat/AIChatView/AIChatView+MessagesArea.swift")
let list = slice(area, from: "CollectionViewMessageListV3(", to: "composerLiveHeight: composerLiveHeight")
check("message list call site located", !list.isEmpty)
let closures = closureArguments(list)
check("the list's stored closures were found (\(closures.count))", closures.count >= 14)
for c in closures {
    let explicit = c.body.hasPrefix("{ [vm] ") || c.body.hasPrefix("{ [composerActions] ")
    check("\(c.name) captures only `vm` or the channel", explicit && !c.body.contains("[self]"))
}
check("`vm` is a local before the closures (so `[vm]` captures the object, not the view)",
      area.contains("let vm = vm\n        return ZStack {"))

let wiring = slice(source("Views/Chat/AIChatView/AIChatView+InputBar.swift"),
                   from: "func wireComposerActions() {", to: "private func handleReturnKey()")
for (action, effect) in [(".send:", "performSend()"), (".enqueue:", "performEnqueue()"),
                         (".openSoulSettings:", "handleMinisURLTap(url)"),
                         (".editMessage(let id):", "vm.editMessage(id)"),
                         (".compactMessage(let id):", "compactConfirmMessageId = id"),
                         (".shareMessage(let id):", "openSharePicker(selecting: id)")] {
    check("the channel handles \(action) → \(effect)", wiring.contains("case \(action)") && wiring.contains(effect))
}
check("editing a message still focuses the composer",
      slice(wiring, from: "case .editMessage(let id):", to: "case .compactMessage").contains("inputFocused = true"))

print("\n▶️  2. HealthKit statistics: a bad range is an error, not an uncaught exception")
let hk = source("NativeOffloads/HealthKitOffload.m")
let helper = slice(hk, from: "static NSArray<HKStatistics *> *statisticsCollectionWithError(", to: "[healthStore() executeQuery:query];")
check("helper located", !helper.isEmpty)
if let guardAt = helper.range(of: "[start compare:end] == NSOrderedDescending"),
   let queryAt = helper.range(of: "HKStatisticsCollectionQuery alloc") {
    check("the range is checked before the query is built", guardAt.lowerBound < queryAt.lowerBound)
} else {
    check("range check and query both present", false)
}
check("nil dates are rejected too", helper.contains("!start || !end"))
check("the enumeration is inside @try/@catch",
      slice(helper, from: "@try {", to: "@catch (NSException *ex)").contains("enumerateStatisticsFromDate:start toDate:end"))
check("the semaphore is signalled after the catch as well (no 15 s hang on the error path)",
      slice(helper, from: "@catch (NSException *ex)", to: "};").contains("dispatch_semaphore_signal(sem);"))
check("these errors are not reported as a timeout",
      hk.contains("HKOffloadErrorInvalidQuery = 2") && !slice(helper, from: "Invalid date range", to: "return nil;").contains("QueryTimeout"))
check("all four statistics commands go through the helper",
      hk.components(separatedBy: "= statisticsCollectionWithError(").count - 1 == 4
      && hk.components(separatedBy: "[result enumerateStatisticsFromDate:start").count - 1 == 1)

// [3] [T-ios-dns-config-serialized] SIGTRAP in libsystem_notify under
//     res_ninit, from -[ISHKernel configureDns] on the network monitor's
//     queue. The cause is res_nclose leaving each res_ninit's libnotify
//     registration behind until the per-process limit traps; res_ndestroy
//     releases it. configureDns also runs one pass at a time.
print("\n▶️  3. configureDns runs one pass at a time")
let kernel = source("iSH/ISHKernel.m")
let entry = slice(kernel, from: "- (void)configureDns {", to: "- (void)configureDnsSerialized {")
check("configureDns takes a lock around the whole pass and always releases it",
      entry.contains("[lock lock];") && entry.contains("[self configureDnsSerialized];")
      && slice(entry, from: "@finally {", to: "}").contains("[lock unlock];"))
check("every caller goes through the locking entry point",
      kernel.components(separatedBy: "[self configureDnsSerialized]").count - 1 == 1)
let pass = slice(kernel, from: "- (void)configureDnsSerialized {", to: "- (void)writeResolvConf:")
check("the resolver state is destroyed, not just closed",
      pass.contains("res_ndestroy(&res);") && !pass.contains("res_nclose(&res);"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
