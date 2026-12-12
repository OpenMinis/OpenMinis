// [T-math-command-names] The Unicode text version of a formula (shown when
// SwiftMath cannot draw it) replaced commands by substring: `\in` is the start
// of `\includegraphics`, which read "∈cludegraphics"; `\subseteq` read "⊂eq",
// `\inf` "∈f", `\pmod` "±od". Whatever command was left was then deleted.
// Now a command is matched by its whole name, and an unknown one stays as
// written (SwiftMathRenderer.replaceLatexCommands).
//
// The vectors below are the same list the Windows port runs
// (src/windows/crates/minis-markdown/src/math.rs, `COMMAND_VECTORS`).
//
// This runs the SHIPPING code, not a copy: the command pass and its two tables
// are cut out of SwiftMathRenderer.swift (they only need Foundation), put in a
// scratch file with a small driver, and that file is run.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift LatexToUnicodeCommandTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ actual: Bool, _ expected: Bool = true) {
    if actual == expected { print("  ✅ \(label)") }
    else { print("  ❌ \(label) — expected \(expected), got \(actual)"); failures += 1 }
}

/// Source, then what the command pass makes of it.
let vectors: [(String, String)] = [
    // The first letters of an unknown command are not a symbol; the command
    // stays as written.
    ("\\includegraphics", "\\includegraphics"),
    ("\\ce{H2O}", "\\ce{H2O}"),
    // A longer name is not its prefix plus a tail.
    ("A \\subseteq B", "A ⊆ B"),
    ("\\inf_x f", "inf_x f"),
    ("a \\leftrightarrow b", "a ↔ b"),
    ("x \\in A, y \\notin A", "x ∈ A, y ∉ A"),
    ("\\int_0^\\infty", "∫_0^∞"),
    ("\\cdots \\cdot \\dots", "⋯ · …"),
    ("a \\pmod{n}", "a  mod {n}"),
    ("\\top \\to \\tau", "⊤ → τ"),
    ("\\eta \\zeta \\beta \\theta", "η ζ β θ"),
    ("\\Bigg( \\bigg( \\Big( \\big(", "( ( ( ("),
    ("\\le \\leq \\ne \\neq \\ge \\geq", "≤ ≤ ≠ ≠ ≥ ≥"),
    // Functions read as their names; styling goes, its argument stays.
    ("\\sin x + \\log_2 y", "sin x + log_2 y"),
    ("\\mathbb{R} \\hat{x} \\left( a \\right)", "{R} {x} ( a )"),
    ("\\frac12", "12"),
    // Two-character commands, and a backslash that is not a command.
    ("a\\,b\\;c\\!d \\& \\% \\# \\$", "a b cd & % # $"),
    ("\\{a\\} \\", "\\{a\\} \\"),
    ("\\alpha2 \\alpha_1 \\alphax", "α2 α_1 \\alphax"),
    // Common commands that used to show as "\\name" (the group pass runs
    // first, as in the text version): boxes and braces keep what they hold,
    // a tag is in brackets, a binomial reads C(n, k).
    ("\\boxed{x = 2}", "{x = 2}"),
    ("E = mc^2 \\tag{1}", "E = mc^2 (1)"),
    ("a \\leqslant b \\geqslant c", "a ≤ b ≥ c"),
    ("\\lfloor x \\rfloor + \\lceil y \\rceil", "⌊ x ⌋ + ⌈ y ⌉"),
    ("\\binom{n}{k} + \\dbinom{a}{b}", "C(n, k) + C(a, b)"),
    ("\\lvert x \\rvert \\lVert v \\rVert", "| x | ‖ v ‖"),
    ("\\underbrace{a+b}_{n} \\overbrace{c}^{m}", "{a+b}_{n} {c}^{m}"),
    ("\\overset{?}{=} \\underset{x}{\\max} \\stackrel{d}{\\to}", "= max →"),
    ("\\therefore x \\because y", "∴ x ∵ y"),
    ("\\textcolor{red}{x} \\color{blue} y \\phantom{0}z", "x  y z"),
    ("A \\xrightarrow{f} B \\longrightarrow C", "A → B ⟶ C"),
    ("a\\ b\\:c", "a b c"),
]

// MARK: - Cut the shipping code out of its file

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let renderer = (try? String(
    contentsOf: root.appendingPathComponent("Agent/Markdown/SwiftMathRenderer.swift"), encoding: .utf8)) ?? ""
/// The text from the line holding `from` up to (not including) the line
/// holding `to`.
func slice(_ text: String, from: String, to: String) -> String? {
    guard let a = text.range(of: from), let b = text.range(of: to, range: a.upperBound..<text.endIndex) else {
        return nil
    }
    let start = text[..<a.lowerBound].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
    let end = text[..<b.lowerBound].lastIndex(of: "\n").map { text.index(after: $0) } ?? b.lowerBound
    return String(text[start..<end])
}

print("1. The command pass is where this test expects it")
let part = slice(
    renderer, from: "// MARK: - Commands of the Unicode text version", to: "/// Convert common LaTeX to Unicode text.")
check("replaceLatexCommands and its tables found in SwiftMathRenderer.swift", part?.contains("func replaceLatexCommands") == true)
check("latexToUnicode calls it", renderer.contains("s = replaceLatexCommands(s)"))
check("...after the group pass", renderer.contains("s = replaceLatexGroupCommands(s)\n        s = replaceLatexCommands(s)"))
check("the substring replace over the table is gone", !renderer.contains("for (cmd, repl) in replacements"))

print("2. A command is matched by its whole name")
if let part {
    let sources = vectors.map { $0.0 }
    let json = String(data: try! JSONSerialization.data(withJSONObject: sources), encoding: .utf8)!
    let driver = """
    import Foundation

    enum SwiftMathRenderer {
    \(part)
    }

    let sources = try! JSONSerialization.jsonObject(
        with: FileHandle.standardInput.readDataToEndOfFile()) as! [String]
    let made = sources.map { SwiftMathRenderer.replaceLatexCommands(SwiftMathRenderer.replaceLatexGroupCommands($0)) }
    FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: made))
    """
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("latex-commands-\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("main.swift")
    try! driver.write(to: file, atomically: true, encoding: .utf8)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["swift", file.path]
    let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
    process.standardInput = stdin
    process.standardOutput = stdout
    process.standardError = stderr
    try! process.run()
    stdin.fileHandleForWriting.write(json.data(using: .utf8)!)
    try? stdin.fileHandleForWriting.close()
    let out = stdout.fileHandleForReading.readDataToEndOfFile()
    let err = stderr.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()

    if let made = (try? JSONSerialization.jsonObject(with: out)) as? [String], made.count == vectors.count {
        for ((source, expected), actual) in zip(vectors, made) {
            if actual == expected {
                print("  ✅ \(source)")
            } else {
                print("  ❌ \(source)\n     expected: \(expected)\n     actual:   \(actual)")
                failures += 1
            }
        }
    } else {
        print("  ❌ the cut-out code did not run (exit \(process.terminationStatus))")
        print(String(data: err, encoding: .utf8) ?? "")
        failures += 1
    }
}

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
