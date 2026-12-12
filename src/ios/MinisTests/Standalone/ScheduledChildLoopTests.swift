#!/usr/bin/env swift
// [T-sched-child-loop] A `--target child-of-current` loop or calendar job runs
// each fire's child as the scheduled job itself. The loop-end observer used to
// close that job when the first child ended (finish -> markFinished cancels the
// timer task), so `--interval 60s --count 3` fired once. Now the end of a child
// only ends that run: it is reported to the parent, and the job waits for its
// next fire. The last run, or a cancelled one, closes the job.
//
//   [1] runEndKeepsJobOpen, byte-identical with AgentJobRegistry.swift, over a
//       decision table
//   [2] a model of the timer loop + the child-end observer built on it:
//       a counted loop fires every run, an unbounded one keeps going, a cancel
//       stops it, the last run closes the job, an overlapping later fire keeps
//       the job running, on-completion dependents wake once
//   [3] source guards: the observer and finishRun really are wired that way
//   [4] [T-sched-child-idle] between runs (and before the first fire) the job
//       does not keep its parent busy: isWorking, byte-identical, and its
//       two readers
//
// Run: swift ScheduledChildLoopTests.swift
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

enum AgentJobRegistry {
    // BEGIN runEndKeepsJobOpen
    nonisolated static func runEndKeepsJobOpen(isLoop: Bool, isCron: Bool, remaining: Int?,
                                               cancelled: Bool, closesWhenRunEnds: Bool,
                                               otherRunsGoing: Bool) -> Bool {
        guard !cancelled else { return false }
        if otherRunsGoing { return true }
        guard !closesWhenRunEnds else { return false }
        if isLoop { return remaining.map { $0 > 0 } ?? true }
        return isCron
    }
    // END runEndKeepsJobOpen

    // BEGIN isWorking
    nonisolated static func isWorking(running: Bool, pending: Bool, immediate: Bool) -> Bool {
        running || (pending && immediate)
    }
    // END isWorking
}

print("▶️  1. runEndKeepsJobOpen")
let K = AgentJobRegistry.runEndKeepsJobOpen
check("a loop with runs left stays open", K(true, false, 2, false, false, false))
check("an unbounded loop stays open", K(true, false, nil, false, false, false))
check("a loop whose count is used up closes", !K(true, false, 0, false, false, false))
check("a calendar job stays open", K(false, true, nil, false, false, false))
check("a one-shot / immediate / on-completion job closes", !K(false, false, nil, false, false, false))
check("a cancelled run closes a loop", !K(true, false, 2, true, false, false))
check("a cancelled run closes a calendar job", !K(false, true, nil, true, false, false))
check("the run of the timer's last fire closes the job (loop)", !K(true, false, 0, false, true, false))
check("the run of the timer's last fire closes the job (calendar, no date left)", !K(false, true, nil, false, true, false))
check("[overlap] the timer is done but another child still runs: stays open", K(true, false, 0, false, true, true))
check("[overlap] a cancelled run closes the job even so", !K(true, false, 0, true, true, true))

print("\n▶️  2. model: timer loop + child-end observer")
enum State { case pending, running, done, cancelled }
struct Job {
    var isLoop = true
    var isCron = false
    var remaining: Int?
    var state = State.pending
    var fired = 0
    var timerAlive = true              // job.task not cancelled
    var closesWhenRunEnds = false
    var runSession: String?
    var running: Set<String> = []      // jobBySession entries of this job
    var callbacks: [(session: String, state: State)] = []
    var dependentsWoken = 0

    /// ScheduledJobRunner's loop body for one fire: markRunning, then the
    /// "count used up" finish, which defers while the child runs.
    mutating func timerFires(child: String) {
        guard timerAlive, state == .pending || state == .running else { return }
        state = .running
        fired += 1
        runSession = child
        running.insert(child)
        if let r = remaining { remaining = max(0, r - 1) }
        if let r = remaining, r <= 0 {
            // finish(keepIfChildRunning: true) with the child running: deferred.
            closesWhenRunEnds = true
            timerAlive = false         // the loop task returns
        }
    }
    /// finish(): terminal, cancels the timer, runs `then`, wakes dependents.
    mutating func finish(_ final: State, session: String?) {
        guard state == .pending || state == .running else { return }
        state = final
        timerAlive = false
        callbacks.append((session ?? "-", final))
        dependentsWoken += 1
    }
    /// sessionLoopDidEnd for `child`.
    mutating func childEnded(_ child: String, cancelled: Bool = false) {
        guard state == .running, running.contains(child) else { return }
        let final: State = cancelled ? .cancelled : .done
        let other: String? = (runSession != child && running.contains(runSession ?? "")) ? runSession
            : running.first { $0 != child }
        if AgentJobRegistry.runEndKeepsJobOpen(isLoop: isLoop, isCron: isCron, remaining: remaining,
                                               cancelled: cancelled, closesWhenRunEnds: closesWhenRunEnds,
                                               otherRunsGoing: other != nil) {
            // finishRun: report this run, then reopen (or hand to the other child).
            running.remove(child)
            callbacks.append((child, final))
            if let other { runSession = other } else { state = .pending }
        } else {
            running.remove(child)
            runSession = child
            finish(final, session: child)
        }
    }
}

var j = Job(remaining: 3)
j.timerFires(child: "c1")
check("fire 1 runs", j.state == .running && j.fired == 1 && j.remaining == 2)
j.childEnded("c1")
check("child 1 ending leaves the job pending with its timer", j.state == .pending && j.timerAlive)
check("…and reports that run as done", j.callbacks.count == 1 && j.callbacks[0].state == .done)
check("…without waking on-completion dependents", j.dependentsWoken == 0)
j.timerFires(child: "c2"); j.childEnded("c2")
j.timerFires(child: "c3")
check("fire 3 is the last: the timer is done, the job still running", j.fired == 3 && !j.timerAlive && j.state == .running)
j.childEnded("c3")
check("child 3 ending closes the job", j.state == .done)
check("three runs, three reports, each for its own child",
      j.callbacks.map(\.session) == ["c1", "c2", "c3"] && j.callbacks.allSatisfy { $0.state == .done })
check("dependents wake once, at the end", j.dependentsWoken == 1)
j.timerFires(child: "c4")
check("a closed job does not fire again", j.fired == 3)

var u = Job(remaining: nil)
for i in 1...5 { u.timerFires(child: "u\(i)"); u.childEnded("u\(i)") }
check("an unbounded loop keeps going", u.fired == 5 && u.state == .pending && u.timerAlive)
u.timerFires(child: "u6")
u.childEnded("u6", cancelled: true)
check("a cancelled run closes it", u.state == .cancelled && !u.timerAlive)
u.timerFires(child: "u7")
check("…and nothing fires after", u.fired == 6)

var o = Job(remaining: 5)
o.timerFires(child: "slow")
o.timerFires(child: "next")            // the interval is shorter than the run
o.childEnded("slow")
check("an earlier child ending while a later one runs keeps the job running",
      o.state == .running && o.runSession == "next")
o.childEnded("next")
check("…and the later one's end reopens it", o.state == .pending && o.callbacks.count == 2)

// [T-sched-child-overlap] The last fire comes while the run before it is
// still going (runs longer than the interval), in both orders of ending.
for lastEndsFirst in [false, true] {
    var v = Job(remaining: 3)
    v.timerFires(child: "r1"); v.childEnded("r1")
    v.timerFires(child: "r2")
    v.timerFires(child: "r3")          // the last fire: timer done, r2 still running
    let (first, second) = lastEndsFirst ? ("r3", "r2") : ("r2", "r3")
    let tag = lastEndsFirst ? "last ends first" : "earlier ends first"
    v.childEnded(first)
    check("[overlap, \(tag)] the first child to end does not close the job",
          v.state == .running && v.runSession == second)
    check("[overlap, \(tag)] …and is reported as itself", v.callbacks.last?.session == first)
    v.childEnded(second)
    check("[overlap, \(tag)] the last child to end closes it", v.state == .done)
    check("[overlap, \(tag)] three runs, three reports, each under its own child",
          v.callbacks.map(\.session) == ["r1", first, second] && v.dependentsWoken == 1)
}

var once = Job(isLoop: false, remaining: nil)
once.timerFires(child: "x"); once.childEnded("x")
check("a one-shot still closes when its child ends", once.state == .done && once.dependentsWoken == 1)

var cron = Job(isLoop: false, isCron: true, remaining: nil)
cron.timerFires(child: "d1"); cron.childEnded("d1")
check("a calendar job waits for its next date", cron.state == .pending && cron.timerAlive)
cron.timerFires(child: "d2")
cron.closesWhenRunEnds = true; cron.timerAlive = false   // no date left: finish deferred
cron.childEnded("d2")
check("…and closes with the run of its last date", cron.state == .done)

print("\n▶️  3. source guards")
let registry = source("Agent/Jobs/AgentJobRegistry.swift")
let me = (try? String(contentsOf: URL(fileURLWithPath: #filePath), encoding: .utf8)) ?? ""
let appFn = between(registry, "// BEGIN runEndKeepsJobOpen", "// END runEndKeepsJobOpen")
check("port is byte-identical with AgentJobRegistry",
      !appFn.isEmpty && appFn == between(me, "// BEGIN runEndKeepsJobOpen", "// END runEndKeepsJobOpen"))

let observer = between(registry, "private func sessionLoopDidEnd(_ sessionId: String) {", "// BEGIN runEndKeepsJobOpen")
let finishRunSrc = between(registry, "private func finishRun(", "\n    }\n")
check("the observer asks runEndKeepsJobOpen, for child-of-current jobs only",
      observer.contains("if job.target.isChildOfCurrent,\n               Self.runEndKeepsJobOpen(")
      && observer.contains("cancelled: state == .cancelled")
      && observer.contains("closesWhenRunEnds: job.closesWhenRunEnds,")
      && observer.contains("otherRunsGoing: other != nil"))
check("…ending the run when it says so, the job otherwise - as the run that ended",
      observer.contains("self.finishRun(job, sessionId: sessionId, stillRunning: other, state: state, result: text)")
      && observer.contains("job.runSessionId = sessionId\n                self.finish(jobId, state: state, result: text)"))
check("[overlap] another running child is looked up in jobBySession, the latest first",
      observer.contains("if let latest = job.runSessionId, latest != sessionId, self.jobBySession[latest] == jobId {")
      && observer.contains("return self.jobBySession.first { $0.value == jobId && $0.key != sessionId }?.key"))
check("[overlap] finishRun hands the job to that child and drops only the ended one's mapping",
      finishRunSrc.contains("job.reopenAfterRun(stillRunning: other)")
      && finishRunSrc.contains("jobBySession[sessionId] = nil"))

let finishRun = between(registry, "private func finishRun(", "\n    }\n")
check("finishRun reports the run: steers, model, tabs, hook, callback, queue",
      finishRun.contains("job.missedSteers = child?.pendingSteerMessages ?? []")
      && finishRun.contains("job.modelIdentity?.merge(child.lastEffectiveModel)")
      && finishRun.contains("child.browserTabPool.releaseTabs(owner: sessionId)")
      && finishRun.contains("job.completionHook?(job)")
      && finishRun.contains("runThen(for: job)")
      && finishRun.contains("drainQueuedDelegations()")
      && finishRun.contains("jobsDidChange()"))
check("…as the run's own state, before the job reopens",
      (finishRun.range(of: "job.markRunEnded(final, result: result, sessionId: sessionId)")?.lowerBound ?? finishRun.endIndex)
        < (finishRun.range(of: "runThen(for: job)")?.lowerBound ?? finishRun.startIndex)
      && (finishRun.range(of: "runThen(for: job)")?.lowerBound ?? finishRun.endIndex)
        < (finishRun.range(of: "job.reopenAfterRun(")?.lowerBound ?? finishRun.startIndex))
check("…and does not close the job: no markFinished, no finish notification, the timer's insurance stays",
      !finishRun.contains("markFinished") && !finishRun.contains(".agentJobDidFinish")
      && !finishRun.contains("JobInsuranceNotification.cancel"))
check("a job re-enabled while its child ran gets its timer back",
      finishRun.contains("if job.isEnabled, job.task == nil, job.state == .pending {\n            ScheduledJobRunner.arm(job)"))

let reopen = between(registry, "fileprivate func reopenAfterRun(stillRunning other: String?) {", "\n    }\n")
check("reopening returns to pending with a fresh start time, or to the later run",
      reopen.contains("state = .pending") && reopen.contains("startedAt = nil")
      && reopen.contains("state = .running") && reopen.contains("runSessionId = other"))
check("markFinished is still what cancels the timer",
      between(registry, "fileprivate func markFinished(", "\n    }\n").contains("task?.cancel()"))
let deferred = between(registry, "if keepIfChildRunning, job.state == .running", "return\n")
check("the timer's deferred finish marks the run as the last",
      deferred.contains("job.closesWhenRunEnds = true"))

print("\n▶️  4. a waiting schedule is not a sub agent at work")
let W = AgentJobRegistry.isWorking
check("a running child is at work, whatever started it", W(true, false, false) && W(true, false, true))
check("a delegation about to start is at work", W(false, true, true))
check("a loop / once / calendar job waiting on its timer is not", !W(false, true, false))
check("a finished job is not", !W(false, false, true) && !W(false, false, false))
check("port is byte-identical with AgentJobRegistry (isWorking)",
      !between(registry, "// BEGIN isWorking", "// END isWorking").isEmpty
      && between(registry, "// BEGIN isWorking", "// END isWorking") == between(me, "// BEGIN isWorking", "// END isWorking"))
check("the job's isWorking reads its state and trigger",
      registry.contains("Self.isWorking(running: state == .running, pending: state == .pending,\n                       immediate: trigger == .immediate)"))
let busy = between(registry, "func hasActiveChildren(parent parentSessionId: String) -> Bool {", "\n    }\n")
check("the composer's Stop (hasActiveChildren) counts working jobs only, queued delegations still",
      busy.contains("&& $0.isWorking\n                && !$0.looksStuck")
      && busy.contains("if queuedCount(parent: parentSessionId) > 0 { return true }")
      && !busy.contains("$0.state == .pending"))
let spinners = between(registry, "var parentsWithActiveChildren: Set<String> {", "\n    }\n")
check("the sidebar's set (parentsWithActiveChildren) too",
      spinners.contains("for job in jobs.values where job.isWorking {") && !spinners.contains(".pending"))
check("activeChildren still lists every live child job (the agents list, cancelAll(parent:))",
      between(registry, "func activeChildren(parent parentSessionId: String) -> [AgentJob] {", "\n    }\n")
        .contains("($0.state == .running || $0.state == .pending)"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
