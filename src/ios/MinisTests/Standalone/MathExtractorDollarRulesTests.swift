// [T-math-dollar-rules] A dollar is also money and a shell's variable mark:
// "$5-$10" lost both dollars and became the formula "5-", and
// `PATH=$HOME/bin:$PATH` written without backticks lost its dollars the same
// way. MarkdownMathExtractor now keeps amounts and shell variables out of the
// formulas (the four rules above `variableNameLength`).
//
// The vectors below are the same list the Windows port runs
// (src/windows/crates/minis-markdown/src/math.rs, `DOLLAR_VECTORS`): the two
// extractors must agree on every one of them.
//
// This runs the SHIPPING code, not a copy: the extraction and its helpers are
// cut out of MinisMarkdownParser.swift (they only need Foundation), put in a
// scratch file with a small driver, and that file is run. The app itself
// cannot be linked for a test here (deps/libs/libish_emu.a is device-only).
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift MathExtractorDollarRulesTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ actual: Bool, _ expected: Bool = true) {
    if actual == expected { print("  ✅ \(label)") }
    else { print("  ❌ \(label) — expected \(expected), got \(actual)"); failures += 1 }
}

/// Source, then the LaTeX of each formula found.
let vectors: [(String, [String])] = [
    // A number between dollars is a formula; an amount in a sentence is not.
    ("$2$ and $2x$ and $0.5$", ["2", "2x", "0.5"]),
    ("$5和$10", []),
    ("$1,000,$2,000", []),
    ("$100, $200", []),
    ("价格$5元 原价$6元", []),
    // Amounts.
    ("It costs $5.", []),
    ("From $10.99 up", []),
    ("$5-$10", []),
    ("It costs $5-$10 per month, or $50-$100 a year.", []),
    ("$5+$3=$8", []),
    ("($5-10)/($3)", []),
    ("Pay $5-$10 and solve $x+1$", ["x+1"]),
    ("$x$ costs $5", ["x"]),
    // A formula may still start with a digit.
    ("$2x+1=5$", ["2x+1=5"]),
    ("$3 \\times 4 = 12$", ["3 \\times 4 = 12"]),
    // Shell variables.
    ("PATH=$HOME/bin:$PATH", []),
    ("export PATH=$PATH:$HOME/bin", []),
    ("echo ${HOME}/bin and ${USER}", []),
    ("${a}${b}", []),
    ("use $HOME or $USER", []),
    ("cd $HOME && echo $USER", []),
    ("echo $PATH and $x$", ["x"]),
    ("export A=$HOME; echo $x+y$", ["x+y"]),
    ("see $HOME, then $x^2$", ["x^2"]),
    ("run $CMD $ARGS", []),
    // Upper-case letters in formulas.
    ("$N$", ["N"]),
    ("$AB$", ["AB"]),
    ("$ABC$ is a triangle", ["ABC"]),
    ("$PV = nRT$", ["PV = nRT"]),
    ("$AB \\parallel CD$", ["AB \\parallel CD"]),
    ("$NaCl$", ["NaCl"]),
    ("$F = ma$", ["F = ma"]),
    ("${}^{14}C$", ["{}^{14}C"]),
    ("$E=mc^2$ and $a_1$", ["E=mc^2", "a_1"]),
    // The other spellings are untouched.
    ("\\(HOME/x\\) and $$PATH = 1$$", ["HOME/x", "PATH = 1"]),
    // A subscript is not part of a variable's name, and a braced group with
    // a script is a formula's (parity review rounds 11 and 12).
    ("$X_1, X_2, \\ldots, X_n$", ["X_1, X_2, \\ldots, X_n"]),
    ("$H_0: \\mu = 0$", ["H_0: \\mu = 0"]),
    ("$P_1 V_1 = P_2 V_2$", ["P_1 V_1 = P_2 V_2"]),
    ("${a}^{2}+{b}^{2}={c}^{2}$", ["{a}^{2}+{b}^{2}={c}^{2}"]),
    ("${x}^2$", ["{x}^2"]),
    ("$x_1, x_2$", ["x_1, x_2"]),
    ("$AB_1, CD_2$", ["AB_1, CD_2"]),
    ("$A_n$ and $B_{n+1}$", ["A_n", "B_{n+1}"]),
    ("${n}_k$ items", ["{n}_k"]),
    // ...while these are still variables.
    ("echo $MY_VAR and $XDG_CONFIG_HOME/minis", []),
    ("cp $SRC_DIR/$FILE_1 $DST", []),
    ("${HOME}_backup and ${USER}", []),
]

// MARK: - Cut the shipping extractor out of its file

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let parser = (try? String(
    contentsOf: root.appendingPathComponent("Agent/Markdown/MinisMarkdownParser.swift"), encoding: .utf8)) ?? ""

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

print("1. The extractor is where this test expects it")
let extractPart = slice(
    parser, from: "static func extract(from markdown: String)", to: "/// Restore math nodes in the parsed AST")
let helperPart = slice(parser, from: "// MARK: - Private Helpers", to: "private static func restoreBlock(")
check("extract(from:) found in MinisMarkdownParser.swift", extractPart != nil)
check("the private helpers found", helperPart != nil)
check("the dollar rules are in the helpers", helperPart?.contains("func opensVariable") == true)

// MARK: - Run it on the vectors

print("2. Amounts and shell variables are not formulas")
if let extractPart, let helperPart {
    // The vectors travel as JSON so no escaping rule of two languages is involved.
    let sources = vectors.map { $0.0 }
    let json = String(data: try! JSONSerialization.data(withJSONObject: sources), encoding: .utf8)!
    let driver = """
    import Foundation

    enum MarkdownMathExtractor {
        struct MathSpan {
            let placeholder: String
            let latex: String
            let isBlock: Bool
        }

    \(extractPart)
    \(helperPart)
    }

    let sources = try! JSONSerialization.jsonObject(
        with: FileHandle.standardInput.readDataToEndOfFile()) as! [String]
    let found = sources.map { MarkdownMathExtractor.extract(from: $0).1.map { $0.latex } }
    FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: found))
    """
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("math-dollar-rules-\(ProcessInfo.processInfo.processIdentifier)")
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

    if let found = (try? JSONSerialization.jsonObject(with: out)) as? [[String]], found.count == vectors.count {
        for ((source, expected), actual) in zip(vectors, found) {
            if actual == expected {
                print("  ✅ \(source)")
            } else {
                print("  ❌ \(source)\n     expected: \(expected)\n     actual:   \(actual)")
                failures += 1
            }
        }
    } else {
        print("  ❌ the cut-out extractor did not run (exit \(process.terminationStatus))")
        print(String(data: err, encoding: .utf8) ?? "")
        failures += 1
    }
}

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
