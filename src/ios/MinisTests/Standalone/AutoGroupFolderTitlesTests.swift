// Tests for [T-autogroup-folder-titles] + [FEAT-261104-01] - auto-grouping
// shows the title model each candidate group's name, description and up to
// five recent member titles (manual placements first), at most 10 groups,
// within a 1000-character budget for the example titles spent round-robin.
// Compiles the REAL FolderOfferFormat out of
// Agent/Chat/AIChatViewModel+TitleGeneration.swift and runs it; also checks
// the wiring (only auto-grouping groups are candidates, none = no group
// segment, toggle off / filed session unchanged, one SQL statement, counts
// only in the log, group list after the conversation).
//
// Standalone: `swift AutoGroupFolderTitlesTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ l: String, _ ok: Bool) {
    if ok { print("  ✅ \(l)") } else { print("  ❌ \(l)"); failures += 1 }
}
func source(_ rel: String) -> String {
    let ios = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String {
    guard let r1 = s.range(of: a), let r2 = s.range(of: b, range: r1.upperBound..<s.endIndex) else { return "" }
    return String(s[r1.lowerBound..<r2.lowerBound])
}

let titleGen = source("Agent/Chat/AIChatViewModel+TitleGeneration.swift")
let folders = source("Agent/Chat/ChatStore+Folders.swift")
check("sources readable", !titleGen.isEmpty && !folders.isEmpty)
guard let s = titleGen.range(of: "enum FolderOfferFormat {"),
      let e = titleGen.range(of: "// END FolderOfferFormat", range: s.upperBound..<titleGen.endIndex) else {
    print("❌ FolderOfferFormat not found"); exit(1)
}
let helper = String(titleGen[s.lowerBound..<e.lowerBound])

let harness = "import Foundation\n" + helper + #"""
typealias F = FolderOfferFormat.Folder
typealias X = FolderOfferFormat.Example
func t(_ m: Double) -> Date { Date(timeIntervalSince1970: m * 60) }
func m(_ s: String) -> X { X(title: s, auto: false) }
func a(_ s: String) -> X { X(title: s, auto: true) }
func show(_ tag: String, _ r: (folders: [F], lines: [String], withTitles: Int, exampleChars: Int)) {
    print("\(tag).count=\(r.withTitles)")
    print("\(tag).chars=\(r.exampleChars)")
    print("\(tag).names=" + r.folders.map(\.name).joined(separator: ","))
    for (i, l) in r.lines.enumerated() { print("\(tag)[\(i)]=\(l)") }
}
let long = String(repeating: "x", count: 50)
// [1] format, truncation, quotes, de-duplication, five titles, default titles skipped
show("fmt", FolderOfferFormat.lines(
    folders: [F(id: "w", name: "工作", desc: "公司项目相关"), F(id: "p", name: "Personal", desc: nil)],
    recent: [
        "w": (t(10), [m("修复登录页"), m("周报草稿"), m("修复登录页"), m("新对话"), m("API 评审"), m("A4"), m("A5"), m("第六个不显示")]),
        "p": (t(5), [m("Line one\nline two"), m(long), m("Say \"hi\""), m("  "), m("New Chat")]),
    ]))
// [2] manual placements first, auto ones only to fill up
show("src", FolderOfferFormat.lines(
    folders: [F(id: "g", name: "G", desc: nil)],
    recent: ["g": (t(1), [a("auto newest"), m("manual 1"), a("auto 2"), m("manual 2"), a("auto 3"), a("auto 4")])]))
// [3] empty group: name (and description) only
show("empty", FolderOfferFormat.lines(
    folders: [F(id: "e", name: "Empty", desc: "nothing yet"), F(id: "b", name: "Bare", desc: nil)],
    recent: [:]))
// [4] at most 10 groups: the most recently active, then empty ones
var many: [F] = []
var recent: [String: (activity: Date, titles: [X])] = [:]
for i in 0..<14 {
    many.append(F(id: "f\(i)", name: "G\(i)", desc: nil))
    if i < 8 { recent["f\(i)"] = (t(Double(i)), [m("T\(i)")]) }   // f7 newest ... f0 oldest; f8..f13 empty
}
show("many", FolderOfferFormat.lines(folders: many, recent: recent))
// [5] budget: round-robin, drop the rest once over, exact fit allowed
func titles(_ n: Int, _ len: Int, _ tag: String) -> [String] { (0..<n).map { i in String(repeating: tag, count: len - 1) + "\(i)" } }
let rr = FolderOfferFormat.budgeted([titles(5, 10, "a"), titles(5, 10, "b"), titles(5, 10, "c")], budget: 70)
print("rr=" + rr.map { "\($0.count)" }.joined(separator: ","))
print("rr.order=" + rr.map { $0.joined(separator: "|") }.joined(separator: "/"))
let exact = FolderOfferFormat.budgeted([["12345"], ["12345"]], budget: 10)
print("exact=" + exact.map { "\($0.count)" }.joined(separator: ","))
let over = FolderOfferFormat.budgeted([["12345"], ["123456"], ["1"]], budget: 10)
print("over=" + over.map { "\($0.count)" }.joined(separator: ","))
let noCut = FolderOfferFormat.budgeted([["0123456789"]], budget: 9)
print("nocut=" + noCut.map { $0.joined() }.joined(separator: ","))
// [6] the default budget over 10 groups x 5 titles of 40 characters
var big: [F] = []
var bigRecent: [String: (activity: Date, titles: [X])] = [:]
for i in 0..<10 {
    big.append(F(id: "b\(i)", name: "B\(i)", desc: nil))
    bigRecent["b\(i)"] = (t(Double(100 - i)), (0..<5).map { j in m(String(repeating: "\(i)", count: 38) + "-\(j)") })
}
show("big", FolderOfferFormat.lines(folders: big, recent: bigRecent))
print("budget=\(FolderOfferFormat.exampleCharBudget) per=\(FolderOfferFormat.titlesPerFolder) max=\(FolderOfferFormat.maxFolders) limit=\(FolderOfferFormat.titleLimit)")
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("agft-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let main = tmp.appendingPathComponent("main.swift"); try! harness.write(to: main, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    try! p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}
let bin = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-o", bin, main.path])
check("FolderOfferFormat compiles standalone", cs == 0)
if cs != 0 { print(cout); exit(1) }
let (_, o) = run(bin, [])
let out = Set(o.split(separator: "\n").map(String.init))
func has(_ line: String) -> Bool { out.contains(line) }

print("▶️  limits")
check("1000-char budget, 5 per group, 10 groups, 40 chars a title", has("budget=1000 per=5 max=10 limit=40"))

print("▶️  [1] format, truncation, de-duplication")
check("description kept, five distinct titles, the 新对话 placeholder skipped",
      has(#"fmt[0]="工作" — 公司项目相关 (e.g. "修复登录页", "周报草稿", "API 评审", "A4", "A5")"#))
let cut = String(repeating: "x", count: 39) + "…"
check("newline flattened, 40-char cut with …, quotes made single, blank and New Chat skipped",
      has(#"fmt[1]="Personal" (e.g. "Line one line two", ""# + cut + #"", "Say 'hi'")"#))
check("both groups counted as titled", has("fmt.count=2"))

print("▶️  [2] manual placements first")
check("manual titles lead, auto ones fill up to five",
      has(#"src[0]="G" (e.g. "manual 1", "manual 2", "auto newest", "auto 2", "auto 3")"#))

print("▶️  [3] empty group")
check("an empty group keeps name and description only", has(#"empty[0]="Empty" — nothing yet"#))
check("…or just the name", has(#"empty[1]="Bare""#))
check("withTitles = 0, so the prompt adds no note", has("empty.count=0") && has("empty.chars=0"))

print("▶️  [4] at most 10 groups")
check("the 10 offered: active ones newest first, then empty ones in order",
      has("many.names=G7,G6,G5,G4,G3,G2,G1,G0,G8,G9"))
check("only the offered groups get lines", !o.contains("many[10]="))

print("▶️  [5] character budget")
check("round-robin: 7 titles of 10 under 70 → 3,2,2", has("rr=3,2,2"))
check("…taken a1 b1 c1, a2 b2 c2, then a3",
      has("rr.order=aaaaaaaaa0|aaaaaaaaa1|aaaaaaaaa2/bbbbbbbbb0|bbbbbbbbb1/ccccccccc0|ccccccccc1"))
check("exactly reaching the budget is allowed", has("exact=1,1"))
check("once a title would go over, later ones are dropped too (even a short one)", has("over=1,0,0"))
check("a title is never cut to fit", has("nocut="))
check("default budget over 10 x 5 x 40: 25 titles = 1000 chars, every group gets some",
      has("big.chars=1000") && has("big.count=10"))

print("▶️  wiring")
let offerFn = between(titleGen, "static func buildFolderOfferContext(", "static func applyFolderSuggestionIfOffered(")
check("buildFolderOfferContext found", !offerFn.isEmpty)
// The switch is read through AutoGroupingSetting since FIX-261108-01.
let toggle = offerFn.range(of: "guard AutoGroupingSetting.isOn else { return ([], [], false, false) }")
let filed = offerFn.range(of: "session.folderId == nil else { return ([], [], false, false) }")
let firstQuery = offerFn.range(of: "ChatStore.shared.listFolders()")
check("toggle off returns before any store query",
      toggle != nil && firstQuery != nil && toggle!.lowerBound < firstQuery!.lowerBound)
check("a filed session returns before listing folders or titles",
      filed != nil && firstQuery != nil && filed!.lowerBound < firstQuery!.lowerBound)
// [FEAT-261108-19] Changed (owner): one global switch; with it on, every
// group is a candidate (no per-group ChatFolder.autoAssign filter).
check("every group is a candidate (names deduplicated)",
      offerFn.contains("for f in await ChatStore.shared.listFolders() where seen.insert(f.name.lowercased()).inserted {")
      && !offerFn.contains("f.autoAssign"))
let none = offerFn.range(of: "guard !folders.isEmpty else {")
let titlesQuery = offerFn.range(of: "recentSessionTitlesByFolder(")
check("no such group: nothing offered, titles never read",
      none != nil && titlesQuery != nil && none!.lowerBound < titlesQuery!.lowerBound
      && between(offerFn, "guard !folders.isEmpty else {", "}").contains("return ([], [], false, false)"))
check("titles are read once for all groups", offerFn.components(separatedBy: "recentSessionTitlesByFolder(").count == 2)
check("only the offered groups' names can be answered", offerFn.contains("return (offer.folders.map(\\.name), offer.lines, true, offer.withTitles > 0)"))
check("the log line carries counts only",
      offerFn.contains(#"logger.info("[TitleGen] Folder offer: folders=\(offer.folders.count)/\(folders.count) withTitles=\(offer.withTitles) exampleChars=\(offer.exampleChars)")"#)
      && !offerFn.contains("\\(offer.lines"))
check("both title entry points pass hasTitleExamples (one call, title + group)",
      titleGen.components(separatedBy: "titleExamples: titleExamples,").count == 2
      && titleGen.contains("titleExamples: folderOffer.hasTitleExamples,"))
let apply = between(titleGen, "static func applyFolderSuggestionIfOffered(", "private static func applyFallbackTitle(")
check("the answer is resolved among every group and filed as auto",
      apply.contains("findFolderByName(folderName) {")
      && apply.contains("setFolderIfUnfiled(folder.id, forSession: sessionId, source: FolderSource.auto)"))
let prompt = between(titleGen, "let prompt = \"\"\"\n        Based on the following conversation", "let messages = [AgentMessage(role: .user, parts: [.text(prompt)])]")
let conv = prompt.range(of: "Conversation:")
let seg = prompt.range(of: "\\(folderSegment)")
let lang = prompt.range(of: "\\(langInjection)")
check("prompt: fixed instructions and language first, group list after the conversation",
      conv != nil && seg != nil && lang != nil && lang!.lowerBound < conv!.lowerBound && conv!.lowerBound < seg!.lowerBound)
check("the model may answer null, and is told a wrong group is worse",
      titleGen.contains(#"set "folder" to null — leaving it ungrouped is better than a wrong group."#))
check("note says the titles show the topic and are not titles to generate",
      titleGen.contains("they only show the group's topic and are not titles for this conversation."))
let suggest = between(titleGen, "static func suggestFolder(forSessionIds", "let provider = await AIChatViewModel.makeAgentProvider")
check("AI Suggest uses the same example lines (all groups; the user confirms)",
      suggest.contains("FolderOfferFormat.lines(") && suggest.contains("recentSessionTitlesByFolder(perFolder: FolderOfferFormat.fetchPerFolder)")
      && !suggest.contains("sessionIdsInFolder(f.id).prefix(3)"))

let fn = between(folders, "func recentSessionTitlesByFolder(", "return out")
check("ChatStore.recentSessionTitlesByFolder exists", !fn.isEmpty)
check("one statement, manual placements ranked before auto ones, newest first",
      fn.contains("ORDER BY CASE WHEN folder_source = 'auto' THEN 1 ELSE 0 END, updated_at DESC")
      && fn.contains("MAX(updated_at) OVER (PARTITION BY folder_id) AS act")
      && fn.components(separatedBy: "sqlite3_prepare_v2(").count == 2)
check("untitled and sub-agent child sessions are skipped",
      fn.contains("title IS NOT NULL AND TRIM(title) != ''")
      && fn.contains("(parent_session_id IS NULL OR parent_session_id = '')"))

print(failures == 0 ? "\n🎉 all checks passed" : "\n❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
