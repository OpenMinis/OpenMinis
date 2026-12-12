#!/usr/bin/env swift
// [T-icloud-dirty-table-fresh-install] A fresh install's first process could
// not queue a single iCloud upload: `ChatStore.createTables` added
// sync_dirty_records.priority / created_at BEFORE creating the table, the
// ALTER failed on the missing table, and every markDirty INSERT and
// loadDirtyRecords SELECT then failed to prepare, silently. Field case
// 2026-10-17: Mac chats never reached the iPhone.
//
// This replays createTables' literal SQL, in source order, on an EMPTY
// in-memory database (exactly what a fresh install runs), including
// addColumnIfMissing's skip-if-present rule, then prepares the dirty-queue
// statements the sync engine uses. It also checks, for every table, that no
// column is added before the table's CREATE.
//
// Run: swift FreshInstallSchemaTests.swift
import Foundation
import SQLite3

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
let schema = source("Agent/Chat/ChatStore+Schema.swift")
let dirty = source("Agent/Chat/ChatStore+SyncDirty.swift")
guard let a = schema.range(of: "func createTables() {"),
      let b = schema.range(of: "func runDeferredMigrations()", range: a.upperBound..<schema.endIndex) else {
    print("❌ createTables not found"); exit(1)
}
let body = String(schema[a.upperBound..<b.lowerBound])

// Steps in source order: exec("""…""") / exec("…") and addColumnIfMissing(…).
enum Step { case sql(String), addColumn(table: String, column: String, definition: String) }
var steps: [(offset: Int, step: Step)] = []
func collect(_ pattern: String, _ make: (NSTextCheckingResult, NSString) -> Step) {
    let re = try! NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
    let ns = body as NSString
    for m in re.matches(in: body, range: NSRange(location: 0, length: ns.length)) {
        steps.append((m.range.location, make(m, ns)))
    }
}
collect(#"exec\("""\s*\n(.*?)"""\)"#) { m, ns in .sql(ns.substring(with: m.range(at: 1))) }
collect(#"exec\("((?:[^"\\]|\\.)*)"\)"#) { m, ns in .sql(ns.substring(with: m.range(at: 1))) }
collect(#"addColumnIfMissing\(table: "(\w+)", column: "(\w+)", definition: "((?:[^"\\]|\\.)*)"\)"#) { m, ns in
    .addColumn(table: ns.substring(with: m.range(at: 1)), column: ns.substring(with: m.range(at: 2)),
               definition: ns.substring(with: m.range(at: 3)).replacingOccurrences(of: "\\\"", with: "\""))
}
steps.sort { $0.offset < $1.offset }

var db: OpaquePointer?
sqlite3_open(":memory:", &db)
func columns(_ table: String) -> Set<String> {
    var stmt: OpaquePointer?; defer { sqlite3_finalize(stmt) }
    var out = Set<String>()
    guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &stmt, nil) == SQLITE_OK else { return out }
    while sqlite3_step(stmt) == SQLITE_ROW { out.insert(String(cString: sqlite3_column_text(stmt, 1))) }
    return out
}
var createdTables = Set<String>()
var addedBeforeCreate: [String] = []
for (_, step) in steps {
    switch step {
    case .sql(let sql):
        if let r = sql.range(of: #"CREATE TABLE IF NOT EXISTS (\w+)"#, options: .regularExpression) {
            createdTables.insert(String(sql[r].split(separator: " ").last!))
        }
        sqlite3_exec(db, sql, nil, nil, nil)   // failures here are what a device would log and ignore
    case .addColumn(let table, let column, let definition):
        if !createdTables.contains(table), schema.contains("CREATE TABLE IF NOT EXISTS \(table)") {
            addedBeforeCreate.append("\(table).\(column)")
        }
        if !columns(table).contains(column) {
            sqlite3_exec(db, "ALTER TABLE \(table) ADD COLUMN \(column) \(definition)", nil, nil, nil)
        }
    }
}

print("▶️  fresh install: createTables on an empty database")
check("replayed \(steps.count) schema steps", steps.count > 20)
check("no column is added before its table is created (\(addedBeforeCreate.joined(separator: ", ")))",
      addedBeforeCreate.isEmpty)
let dirtyCols = columns("sync_dirty_records")
check("sync_dirty_records has priority and created_at", dirtyCols.isSuperset(of: ["priority", "created_at"]))
check("sync_devices has upload_types", columns("sync_devices").contains("upload_types"))

func prepares(_ sql: String) -> Bool {
    var stmt: OpaquePointer?; defer { sqlite3_finalize(stmt) }
    let ok = sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK
    if !ok { print("     sqlite: \(String(cString: sqlite3_errmsg(db)))") }
    return ok
}
// The statements the sync engine actually runs, taken from the source.
let insert = "INSERT OR REPLACE INTO sync_dirty_records (record_type, record_id, zone_name, operation, priority, created_at)"
check("markDirty's INSERT is the one checked here", dirty.contains(insert))
check("markDirty INSERT prepares", prepares(insert + " VALUES (?, ?, ?, ?, ?, ?)"))
check("loadDirtyRecords SELECT prepares",
      prepares("SELECT record_type, record_id, zone_name, operation FROM sync_dirty_records ORDER BY priority ASC, created_at ASC LIMIT 100"))
check("countDirtyV2ByPriority SELECT prepares",
      prepares("SELECT priority, COUNT(*) FROM sync_dirty_records GROUP BY priority"))

print("\n▶️  repair path and visibility")
check("a table found without priority requests the history re-push (only when sync is on)",
      schema.contains("dirtyTableLackedPriority, UserDefaults.standard.bool(forKey: \"cloudSync.v2.enabled\")"))
check("v2 startup consumes the repair flag before migration",
      source("Agent/Sync/V2/SyncV2Bootstrap.swift").contains("ChatStore.dirtyTableRepairPendingKey"))
// [T-icloud-dirty-repair-force] The repair re-marks with force itself: a
// completed migration and the once-per-install backlog guard both skip.
let boot = source("Agent/Sync/V2/SyncV2Bootstrap.swift")
let repair = boot.components(separatedBy: "if defaults.bool(forKey: ChatStore.dirtyTableRepairPendingKey) {").dropFirst().first?
    .components(separatedBy: "STEP=migration begin").first ?? ""
check("repair re-marks every local record with force, not via the migration gate",
      repair.contains("await ChatStore.shared.markAllLocalForReupload(force: true)") && !repair.contains("setMigrationRequested(true)"))
check("…and runs before the migration step", repair.contains("defaults.removeObject(forKey: ChatStore.dirtyTableRepairPendingKey)"))
check("a failed dirty-queue statement is logged, not silent",
      dirty.contains("logDirtyQueueSQLFailure(\"markDirty INSERT") && dirty.contains("logDirtyQueueSQLFailure(\"loadDirtyRecords SELECT\""))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
