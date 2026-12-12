#!/usr/bin/env swift
// [T-modelsdev-race] ModelsDevAPI's registry caches are shared by every task
// that fetches a provider's model list (the launch auto-refresh runs them
// concurrently) and by the detached models.dev background refresh. As bare
// `static var`s they crashed 1.15 (15) three ways on iOS 16: a SIGABRT from
// the exclusivity check in loadRegistry, and SIGSEGVs reading a registry
// dictionary a concurrent write had just released.
//
// Invariant checked here: outside a `locked { ... }` block, and outside the
// two functions documented as "Caller holds `stateLock`", nothing in
// ModelsDevAPI.swift reads or writes the guarded statics.
//
//   [1] the invariant over the shipping file
//   [2] the entry points take the lock the way the fix intends
//   [3] the checker itself: it flags the pre-fix shape
//
// Run: swift ModelsDevStateLockTests.swift   (pass = exit 0, no ❌)
// Optional: swift ModelsDevStateLockTests.swift <other ModelsDevAPI.swift>
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

let guarded = ["cachedRegistry", "cacheTimestamp", "isRefreshing",
               "cachedStage2Index", "stage2IndexBuiltFrom",
               "cachedAggregateIndex", "aggregateIndexBuiltFrom",
               "cachedReleaseIndex", "releaseIndexBuiltFrom"]
let lockHeldFunctions = ["private static func loadRegistryLocked()",
                         "private static func scheduleBackgroundRefresh()"]

/// Drop line comments so prose mentioning a name doesn't count.
func stripComments(_ s: String) -> String {
    s.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
        guard let r = line.range(of: "//") else { return String(line) }
        return String(line[..<r.lowerBound])
    }.joined(separator: "\n")
}

/// Remove `marker ... { balanced }` spans, from the first `{` at or after the
/// marker's start (for "locked {" that is the marker's own brace).
func removeBraced(after marker: String, in s: String) -> String {
    var out = s
    while let m = out.range(of: marker) {
        guard let open = out[m.lowerBound...].firstIndex(of: "{") else { break }
        var depth = 0
        var i = open
        var end: String.Index?
        while i < out.endIndex {
            if out[i] == "{" { depth += 1 }
            if out[i] == "}" { depth -= 1; if depth == 0 { end = out.index(after: i); break } }
            i = out.index(after: i)
        }
        guard let e = end else { break }
        out.replaceSubrange(m.lowerBound..<e, with: " ")
    }
    return out
}

/// Every guarded-name reference left once lock-held code is removed.
func unguardedUses(_ src: String) -> [String] {
    var s = stripComments(src)
    s = removeBraced(after: "locked {", in: s)
    for f in lockHeldFunctions { s = removeBraced(after: f, in: s) }
    var hits: [String] = []
    for (n, line) in s.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("private static var") { continue }   // the declarations
        for name in guarded {
            let pattern = "\\b\(name)\\b"
            if line.range(of: pattern, options: .regularExpression) != nil {
                hits.append("line~\(n + 1) [\(name)]: \(t)")
            }
        }
    }
    return hits
}

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let path = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : iosRoot.appendingPathComponent("Providers/ModelsDevAPI.swift").path
guard let src = try? String(contentsOfFile: path, encoding: .utf8) else {
    print("❌ cannot read \(path)"); exit(1)
}

print("[1] no guarded static is touched outside the lock")
let hits = unguardedUses(src)
for h in hits { print("     \(h)") }
check("0 unguarded references (found \(hits.count))", hits.isEmpty)

print("[2] lock entry points")
check("one NSLock guards the state", src.contains("private static let stateLock = NSLock()"))
check("loadRegistry runs its whole lookup under the lock",
      src.contains("locked { loadRegistryLocked() }"))
check("loadRegistryLocked is called only from loadRegistry",
      src.components(separatedBy: "loadRegistryLocked()").count == 3)  // decl + one call
check("scheduleBackgroundRefresh is called only from loadRegistryLocked",
      removeBraced(after: "private static func loadRegistryLocked()", in: stripComments(src))
        .components(separatedBy: "scheduleBackgroundRefresh()").count == 2)  // decl only
check("the network refresh publishes the new registry under the lock",
      src.contains("locked {\n                    cachedRegistry = parsed\n                    cacheTimestamp = Date()\n                }"))
check("isRefreshing is cleared under the lock", src.contains("defer { locked { isRefreshing = false } }"))
check("index builds stay outside the lock (built after the check returns)",
      src.contains("if let hit { return hit }\n        let index = buildStage2Index(registry)")
      && src.contains("if let hit { return hit }\n        let index = buildAggregateIndex(registry)"))

print("[3] the checker flags the pre-fix shape")
let prefix = """
private static var cachedRegistry: [String: ModelsDevProvider]?
private static var cacheTimestamp: Date?
private static func loadRegistry() -> [String: ModelsDevProvider]? {
    if let cached = cachedRegistry, let ts = cacheTimestamp { return cached }
    return nil
}
private static func refreshFromNetwork() async {
    cachedRegistry = parsed  // the racing write
}
"""
check("unlocked read + write are reported", unguardedUses(prefix).count >= 3)
let fixed = """
private static func loadRegistry() -> [String: ModelsDevProvider]? {
    locked { loadRegistryLocked() }
}
private static func loadRegistryLocked() -> [String: ModelsDevProvider]? {
    if let cached = cachedRegistry { return cached }
    return nil
}
private static func refreshFromNetwork() async {
    locked {
        cachedRegistry = parsed
    }
}
"""
check("the same accesses under the lock are not", unguardedUses(fixed).isEmpty)

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
