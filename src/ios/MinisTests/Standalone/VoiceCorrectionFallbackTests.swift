// [T-voice-correction-fallback] Voice correction picked ONE model and, when that
// request failed, gave up and kept the raw transcript. It now walks its candidates
// (sub group, then primary group; at most 3), following the product decisions of
// 2026-10-15 (shared with Android):
//   1. each SEND to a model has its own 15 s budget; one stuck past it moves on to
//      the next candidate (no ceiling over the whole chain);
//   2. what an error leads to follows the candidate's group fallback strategy with
//      the chat path's rules - `Always Fall Back` moves on at once, `limited`
//      retries a network / 5xx error on the same model on the chat's ladder;
//   3. when all fail, the existing "Correction failed, original kept" notice is
//      shown with per-model reasons in the chat's existing words (no new strings).
//
// The CorrectionFallback block (CorrectionStrategy.swift) and the timeout helper
// (VoiceCorrectionEngine.swift) are cut out of the shipping files and run; the
// wiring is checked in the sources.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift VoiceCorrectionFallbackTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("  ✅ \(label)") } else { print("  ❌ \(label)"); failures += 1 }
}

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}

let strategy = source("Providers/Voice/CorrectionStrategy.swift")
let engine = source("Agent/Speech/VoiceCorrectionEngine.swift")
let config = source("Providers/Voice/CorrectionSignalSource.swift")
let ui = source("Views/Chat/Voice/InlineVoiceInputView.swift")
let strings = source("Localizable.xcstrings")
guard let block = between(strategy, "// BEGIN CorrectionFallback", "// END CorrectionFallback"),
      let timeoutFn = between(engine, "struct CorrectionTimeoutError: Error {}", "\n}\n") else {
    print("❌ CorrectionFallback block or withCorrectionTimeout not found"); exit(1)
}

let harness = """
import Foundation
struct Log { func info(_ s: String) {}; func warning(_ s: String) {} }
let logger = Log()
enum CorrectionError: Error { case noModelAvailable, emptyResponse, timedOut }
struct CorrectionTimeoutError: Error {}
\(timeoutFn)
}
struct RateLimited: Error {}
struct Network: Error {}
struct Decoding: Error {}
\(block)
func out(_ k: String, _ v: Any) { print("R \\(k)=\\(v)") }
typealias K = CorrectionFallback.ErrorKind
func classify(_ e: Error) -> K {
    switch e {
    case is CancellationError: return .cancelled
    case is CorrectionTimeoutError: return .timeout
    case is RateLimited: return .fallbackable
    case is Network: return .retryable
    case CorrectionError.emptyResponse: return .emptyResponse
    default: return .other
    }
}
func reason(_ e: Error, _ k: K, _ exhausted: Bool) -> String {
    exhausted ? "Retries exhausted" : (k == .timeout ? "Timed out" : (k == .emptyResponse ? "Empty response" : "\\(type(of: e))"))
}
// The chat's ladder: an immediate resend, then (here, a short one) 2 s, 5 s.
let ladder = [0, 2, 5]
struct M { let name: String; let mode: CorrectionFallback.Mode; let script: [String] }
final class Box: @unchecked Sendable { var sends: [String] = []; var sleeps: [Int] = []; var used: [String: Int] = [:] }
func scenario(_ models: [M], max: Int = CorrectionFallback.maxCandidates, timeoutMs: Int = 400) async -> String {
    let box = Box()
    do {
        let (r, m, n) = try await CorrectionFallback.run(
            models, maxCandidates: max, mode: { $0.mode }, classify: classify,
            retrySchedule: { _, _ in ladder }, reason: reason, label: { $0.name },
            sleep: { box.sleeps.append($0) }
        ) { model -> String in
            let i = box.used[model.name, default: 0]
            box.used[model.name] = i + 1
            let step = i < model.script.count ? model.script[i] : model.script.last!
            box.sends.append(model.name)
            return try await withCorrectionTimeout(ms: timeoutMs) { () -> String in
                switch step {
                case "ok": return "fixed by \\(model.name)"
                case "hang": try await Task.sleep(nanoseconds: 5_000_000_000); return "late"
                case "429": throw RateLimited()
                case "net": throw Network()
                case "decode": throw Decoding()
                case "empty": throw CorrectionError.emptyResponse
                case "cancel": throw CancellationError()
                default: return "?"
                }
            }
        }
        return "ok(\\(r)|\\(m.name)|cand\\(n))|sends=\\(box.sends.joined(separator: ","))|sleeps=\\(box.sleeps)"
    } catch let e as CorrectionFallback.Exhausted {
        return "exhausted(\\(e.failures.map { "\\($0.model):\\($0.reason)" }.joined(separator: ";"))|last=\\(e.lastKind))|sends=\\(box.sends.joined(separator: ","))|sleeps=\\(box.sleeps)"
    } catch is CancellationError {
        return "cancelled|sends=\\(box.sends.joined(separator: ","))"
    } catch {
        return "error(\\(error))"
    }
}
// action table
func a(_ k: K, _ m: CorrectionFallback.Mode, _ sends: Int) -> String {
    switch CorrectionFallback.action(kind: k, mode: m, sends: sends, schedule: [0, 3, 5, 10, 15, 30]) {
    case .stop: return "stop"
    case .retrySame(let s): return "retry\\(s)"
    case .nextModel(let x): return x ? "nextExhausted" : "next"
    }
}
out("act.timeout", [a(.timeout, .limited, 1), a(.timeout, .always, 1)].joined(separator: ","))
out("act.fallbackable", [a(.fallbackable, .limited, 1), a(.fallbackable, .always, 1)].joined(separator: ","))
out("act.empty", a(.emptyResponse, .limited, 1))
out("act.netAlways", a(.retryable, .always, 1))
out("act.netLimited", (1...7).map { a(.retryable, .limited, $0) }.joined(separator: ","))
out("act.otherLimited", [a(.other, .limited, 1), a(.other, .limited, 2)].joined(separator: ","))
out("act.otherAlways", a(.other, .always, 1))
out("act.cancel", [a(.cancelled, .limited, 1), a(.cancelled, .always, 1)].joined(separator: ","))
out("order", CorrectionFallback.order(sub: ["s1", "x", "s2"], primary: ["p1", "x"]).map { "\\($0.kind):\\($0.id)" }.joined(separator: ","))
let sem = DispatchSemaphore(value: 0)
Task {
    let t0 = Date()
    out("hang", await scenario([M(name: "A", mode: .limited, script: ["hang"]), M(name: "B", mode: .limited, script: ["ok"])]))
    out("hangMs", Int(Date().timeIntervalSince(t0) * 1000))
    out("always", await scenario([M(name: "A", mode: .always, script: ["net"]), M(name: "B", mode: .always, script: ["ok"])]))
    out("limitedRetry", await scenario([M(name: "A", mode: .limited, script: ["net", "net", "ok"]), M(name: "B", mode: .limited, script: ["ok"])]))
    out("limitedLadderOut", await scenario([M(name: "A", mode: .limited, script: ["net"]), M(name: "B", mode: .limited, script: ["ok"])]))
    out("limited429", await scenario([M(name: "A", mode: .limited, script: ["429"]), M(name: "B", mode: .limited, script: ["ok"])]))
    out("limitedDecode", await scenario([M(name: "A", mode: .limited, script: ["decode"]), M(name: "B", mode: .limited, script: ["ok"])]))
    out("allFail", await scenario([M(name: "A", mode: .always, script: ["429"]), M(name: "B", mode: .always, script: ["empty"]),
                                   M(name: "C", mode: .always, script: ["hang"])]))
    out("cap", await scenario([M(name: "A", mode: .always, script: ["429"]), M(name: "B", mode: .always, script: ["429"]),
                               M(name: "C", mode: .always, script: ["429"]), M(name: "D", mode: .always, script: ["ok"])]))
    out("cancel", await scenario([M(name: "A", mode: .always, script: ["cancel"]), M(name: "B", mode: .always, script: ["ok"])]))
    out("none", await scenario([]))
    sem.signal()
}
sem.wait()
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vcfallback_\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let mainFile = tmp.appendingPathComponent("main.swift")
try? harness.write(to: mainFile, atomically: true, encoding: .utf8)
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = ["swift", mainFile.path]
let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
try? p.run()
let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
p.waitUntilExit()
guard p.terminationStatus == 0 else { print("❌ harness failed\n\(output)"); exit(1) }
var r: [String: String] = [:]
for line in output.split(separator: "\n") where line.hasPrefix("R ") {
    let kv = line.dropFirst(2).split(separator: "=", maxSplits: 1)
    if kv.count == 2 { r[String(kv[0])] = String(kv[1]) }
}

print("1. Per-send budget (decision 1)")
check("a send stuck past its budget moves on to the next candidate, which answers",
      r["hang"] == "ok(fixed by B|B|cand2)|sends=A,B|sleeps=[]")
check("…promptly: the hung send is cut at its own budget, not the chain's", (Int(r["hangMs"] ?? "") ?? 99999) < 2500)
check("timeout moves on under both strategies (not retried on the same model)", r["act.timeout"] == "next,next")
check("the budget is 15 s per send", config.contains("static let perModelAttemptMs: Int = 15_000"))

print("\n2. Errors follow the group's fallback strategy (decision 2)")
check("Always Fall Back: a network error moves on at once, no wait",
      r["always"] == "ok(fixed by B|B|cand2)|sends=A,B|sleeps=[]" && r["act.netAlways"] == "next" && r["act.otherAlways"] == "next")
check("limited: a network error is retried on the SAME model on the chat's ladder (immediate, then 2 s)",
      r["limitedRetry"] == "ok(fixed by A|A|cand1)|sends=A,A,A|sleeps=[2]")
check("limited: once the ladder is used up it moves on, reported as Retries exhausted",
      r["limitedLadderOut"] == "ok(fixed by B|B|cand2)|sends=A,A,A,A,B|sleeps=[2, 5]")
check("limited ladder against the chat's real one: immediate, 3, 5, 10, 15, 30 s, then next",
      r["act.netLimited"] == "retry0,retry3,retry5,retry10,retry15,retry30,nextExhausted")
check("provider-level errors (rate limit / key / rejection) move on at once under both strategies",
      r["limited429"] == "ok(fixed by B|B|cand2)|sends=A,B|sleeps=[]" && r["act.fallbackable"] == "next,next")
check("limited, other errors: one immediate resend (the chat ladder's first attempt), then next",
      r["limitedDecode"] == "ok(fixed by B|B|cand2)|sends=A,A,B|sleeps=[]" && r["act.otherLimited"] == "retry0,nextExhausted")
check("an empty answer moves on", r["act.empty"] == "next")
check("a cancellation stops the chain under both strategies",
      r["cancel"] == "cancelled|sends=A" && r["act.cancel"] == "stop,stop")

print("\n3. Order, bound, all-failed (decision 3)")
check("sub members first, then primary; a model in both is tried once", r["order"] == "sub:s1,sub:x,sub:s2,primary:p1")
check("at most 3 candidates", r["cap"]?.hasPrefix("exhausted(A:RateLimited;B:RateLimited;C:RateLimited|") == true
      && r["cap"]?.contains("sends=A,B,C|") == true)
check("all failed: one reason per model, in order, last failure's class kept",
      r["allFail"] == "exhausted(A:RateLimited;B:Empty response;C:Timed out|last=timeout)|sends=A,B,C|sleeps=[]")
check("no model at all: exhausted with nothing tried", r["none"] == "exhausted(|last=other)|sends=|sleeps=[]")

print("\n4. Wiring")
let correct = between(strategy, "let strategyIdentifier = \"llm\"", "static func errorKind") ?? ""
check("each send is wrapped in its own perModelAttemptMs timeout",
      correct.contains("try await withCorrectionTimeout(ms: VoiceCorrectionConfig.perModelAttemptMs) {"))
check("the engine no longer caps the whole correction",
      !engine.contains("withCorrectionTimeout(ms: VoiceCorrectionConfig.correctionBudgetMs)")
      && !config.contains("correctionBudgetMs: Int") && engine.contains("let outcome = try await self.strategy.correct("))
check("the retry ladder is the chat's own (AIChatViewModel.retryDelaysFor)",
      correct.contains("[0] + AIChatViewModel.retryDelaysFor(error: error, hasGroup: hasNext)"))
check("error classes come from LLMError's own isFallbackable / isRetryable",
      strategy.contains("if llm.isFallbackable { return .fallbackable }") && strategy.contains("if llm.isRetryable { return .retryable }"))
check("a candidate's strategy is its group's fallbackStrategy (always / limited)",
      strategy.contains("groupId.flatMap { store.group(for: $0) }?.fallbackStrategy == .always ? .always : .limited"))
check("reasons reuse the chat's words: Retries exhausted / Timed out / Empty response / fallbackReason / Error",
      strategy.contains("AppLocalized(\"Retries exhausted\")") && strategy.contains("AppLocalized(\"Timed out\")")
      && strategy.contains("AppLocalized(\"Empty response\")") && strategy.contains("(error as? LLMError)?.fallbackReason ?? AppLocalized(\"Error\")"))
check("…and every one of them already exists in the string catalog (no new copy)",
      ["\"Retries exhausted\" : {", "\"Timed out\" : {", "\"Empty response\" : {", "\"Error\" : {",
       "\"Correction failed, original kept\" : {"].allSatisfy { strings.contains($0) })
check("the UI shows the existing notice with the per-model reasons under it",
      ui.contains("let base = AppLocalized(\"Correction failed, original kept\",")
      && ui.contains("MinisToast.show(detail.isEmpty ? base : base + \"\\n\" + detail,"))
check("the engine hands the reasons over and keeps llm_timeout for a final timeout",
      engine.contains("exhausted?.lastKind == .timeout") && engine.contains("failureDetail: (detail?.isEmpty ?? true) ? nil : detail"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
