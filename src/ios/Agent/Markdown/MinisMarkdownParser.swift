import Foundation
import cmark_gfm
import cmark_gfm_extensions

// MARK: - Block & Inline Node types (inlined from swift-markdown-ui)

enum BlockNode: Hashable {
    case blockquote(children: [BlockNode])
    case bulletedList(isTight: Bool, items: [RawListItem])
    case numberedList(isTight: Bool, start: Int, items: [RawListItem])
    case taskList(isTight: Bool, items: [RawTaskListItem])
    case codeBlock(fenceInfo: String?, content: String)
    case htmlBlock(content: String)
    case paragraph(content: [InlineNode])
    case heading(level: Int, content: [InlineNode])
    case table(columnAlignments: [RawTableColumnAlignment], rows: [RawTableRow])
    case thematicBreak
    case mathBlock(content: String)
}

extension BlockNode {
    var children: [BlockNode] {
        switch self {
        case .blockquote(let children):
            return children
        case .bulletedList(_, let items):
            return items.map(\.children).flatMap { $0 }
        case .numberedList(_, _, let items):
            return items.map(\.children).flatMap { $0 }
        case .taskList(_, let items):
            return items.map(\.children).flatMap { $0 }
        default:
            return []
        }
    }

    var isParagraph: Bool {
        guard case .paragraph = self else { return false }
        return true
    }
}

struct RawListItem: Hashable {
    let children: [BlockNode]
}

struct RawTaskListItem: Hashable {
    let isCompleted: Bool
    let children: [BlockNode]
}

enum RawTableColumnAlignment: Character {
    case none = "\0"
    case left = "l"
    case center = "c"
    case right = "r"
}

struct RawTableRow: Hashable {
    let cells: [RawTableCell]
}

struct RawTableCell: Hashable {
    let content: [InlineNode]
}

enum InlineNode: Hashable, Sendable {
    case text(String)
    case softBreak
    case lineBreak
    case code(String)
    case html(String)
    case emphasis(children: [InlineNode])
    case strong(children: [InlineNode])
    case strikethrough(children: [InlineNode])
    case link(destination: String, children: [InlineNode])
    case image(source: String, children: [InlineNode])
    case inlineMath(String)
    /// `<u>` / `<sub>` / `<sup>` from the inline HTML whitelist
    /// (`InlineHTMLTags`); the other whitelisted tags map onto the cases above.
    case htmlStyle(InlineHTMLStyle, children: [InlineNode])
}

enum InlineHTMLStyle: Hashable, Sendable {
    case underline
    case `subscript`
    case superscript
}

extension InlineNode {
    var children: [InlineNode] {
        get {
            switch self {
            case .emphasis(let children): return children
            case .strong(let children): return children
            case .strikethrough(let children): return children
            case .link(_, let children): return children
            case .image(_, let children): return children
            case .htmlStyle(_, let children): return children
            case .inlineMath: return []
            default: return []
            }
        }
        set {
            switch self {
            case .emphasis: self = .emphasis(children: newValue)
            case .strong: self = .strong(children: newValue)
            case .strikethrough: self = .strikethrough(children: newValue)
            case .link(let destination, _): self = .link(destination: destination, children: newValue)
            case .image(let source, _): self = .image(source: source, children: newValue)
            case .htmlStyle(let style, _): self = .htmlStyle(style, children: newValue)
            default: break
            }
        }
    }
}

// BEGIN InlineHTMLTags
/// [FEAT-261019-02] A small whitelist of inline HTML that models put in
/// markdown, mostly inside table cells, where plain markdown has no line break.
/// Spec and test cases shared with Android / Windows:
/// src/shared/markdown/html-tags.md.
///
/// cmark already splits inline HTML into `.html` nodes holding one tag each
/// ("<br>", "<b>", "</b>"), siblings of the text around them. This pass works
/// on those nodes only:
/// - `<br>` `<br/>` `<br />` (any case) become `.lineBreak`.
/// - An opening style tag with a matching closing tag in the SAME sibling list
///   wraps what lies between them: b/strong -> strong, i/em -> emphasis,
///   s/del/strike -> strikethrough, code -> code, u/sub/sup -> htmlStyle.
/// - Everything else stays an `.html` node and is shown as written: an
///   unclosed or stray tag (a stream cut after "<b>"), a tag with attributes,
///   any tag outside the whitelist.
/// Code spans and fenced code never produce `.html` nodes, so their text is
/// untouched. No parsing happens for text without "<" (`MarkdownContent`
/// checks before calling), and a sibling list without `.html` is returned as is.
enum InlineHTMLTags {
    enum Tag: Equatable {
        case lineBreak
        case open(String)
        case close(String)
    }

    static let styleTags: Set<String> = ["b", "strong", "i", "em", "u", "s", "del", "strike", "code", "sub", "sup"]

    /// Whether `markdown` has a "<" at all. memchr, not `utf8.contains`: the
    /// byte-by-byte loop took 0.16 ms on a 60k-character reply, about 3% of
    /// parsing it, for every reply with no tag in it.
    static func mayContainTag(_ markdown: String) -> Bool {
        var text = markdown
        return text.withUTF8 { buf in
            guard let base = buf.baseAddress else { return false }
            return memchr(base, Int32(UInt8(ascii: "<")), buf.count) != nil
        }
    }

    /// The whitelisted meaning of one inline HTML node, or nil to show it as is.
    /// Only bare tags count: `<b class="x">` and `<b/>` are not whitelisted.
    static func classify(_ raw: String) -> Tag? {
        let b = Array(raw.utf8)
        guard b.count >= 3, b.count <= 16, b[0] == UInt8(ascii: "<"), b[b.count - 1] == UInt8(ascii: ">") else { return nil }
        let end = b.count - 1
        var k = 1
        let closing = b[k] == UInt8(ascii: "/")
        if closing { k += 1 }
        let nameStart = k
        while k < end, (b[k] | 0x20) >= UInt8(ascii: "a"), (b[k] | 0x20) <= UInt8(ascii: "z") { k += 1 }
        guard k > nameStart else { return nil }
        let name = String(decoding: b[nameStart..<k], as: UTF8.self).lowercased()
        while k < end, b[k] == UInt8(ascii: " ") || b[k] == UInt8(ascii: "\t") || b[k] == UInt8(ascii: "\n") { k += 1 }
        let selfClosing = k < end && b[k] == UInt8(ascii: "/")
        if selfClosing { k += 1 }
        guard k == end else { return nil }
        if name == "br" { return closing ? nil : .lineBreak }
        guard styleTags.contains(name), !selfClosing else { return nil }
        return closing ? .close(name) : .open(name)
    }

    static func apply(_ blocks: [BlockNode]) -> [BlockNode] {
        blocks.map(apply)
    }

    static func apply(_ block: BlockNode) -> BlockNode {
        switch block {
        case .paragraph(let content): return .paragraph(content: apply(content))
        case .heading(let level, let content): return .heading(level: level, content: apply(content))
        case .blockquote(let children): return .blockquote(children: apply(children))
        case .bulletedList(let isTight, let items):
            return .bulletedList(isTight: isTight, items: items.map { RawListItem(children: apply($0.children)) })
        case .numberedList(let isTight, let start, let items):
            return .numberedList(isTight: isTight, start: start, items: items.map { RawListItem(children: apply($0.children)) })
        case .taskList(let isTight, let items):
            return .taskList(isTight: isTight, items: items.map {
                RawTaskListItem(isCompleted: $0.isCompleted, children: apply($0.children))
            })
        case .table(let alignments, let rows):
            return .table(columnAlignments: alignments, rows: rows.map { row in
                RawTableRow(cells: row.cells.map { RawTableCell(content: apply($0.content)) })
            })
        case .codeBlock, .htmlBlock, .thematicBreak, .mathBlock:
            return block
        }
    }

    /// One sibling list, after the lists nested in it.
    static func apply(_ inlines: [InlineNode]) -> [InlineNode] {
        var nested = inlines
        var changed = false
        for i in nested.indices {
            var node = nested[i]
            let children = node.children
            guard !children.isEmpty else { continue }
            let applied = apply(children)
            if applied != children {
                node.children = applied
                nested[i] = node
                changed = true
            }
        }
        let list = changed ? nested : inlines
        guard list.contains(where: { if case .html = $0 { return true } else { return false } }) else { return list }
        // Each node is classified once; pairing then compares tags only, so
        // a run of unclosed openers costs no re-parsing.
        let tags = list.map { node -> Tag? in
            if case .html(let raw) = node { return classify(raw) }
            return nil
        }
        return transform(list[...], tags)
    }

    /// `tags[i]` is the whitelisted meaning of `list[i]` (same indices).
    private static func transform(_ list: ArraySlice<InlineNode>, _ tags: [Tag?]) -> [InlineNode] {
        var out: [InlineNode] = []
        out.reserveCapacity(list.count)
        var i = list.startIndex
        var afterBreak = false
        while i < list.endIndex {
            let node = list[i]
            // cmark keeps the newline after "<br>" as a soft break, which
            // would start the next line with a space.
            if afterBreak, case .softBreak = node { afterBreak = false; i += 1; continue }
            afterBreak = false
            guard let tag = tags[i] else {
                out.append(node); i += 1; continue
            }
            switch tag {
            case .lineBreak:
                out.append(.lineBreak)
                afterBreak = true
            case .close:
                out.append(node)
            case .open(let name):
                if let close = matchingClose(name, in: list, tags, after: i) {
                    out.append(wrap(name, list[(i + 1)..<close], tags))
                    i = close + 1
                    continue
                }
                out.append(node)
            }
            i += 1
        }
        return out
    }

    /// Index of the closing tag for the opener at `opener`, counting nested
    /// openers of the same name.
    private static func matchingClose(_ name: String, in list: ArraySlice<InlineNode>, _ tags: [Tag?], after opener: Int) -> Int? {
        var depth = 0
        var j = opener + 1
        while j < list.endIndex {
            if let tag = tags[j] {
                if tag == .open(name) {
                    depth += 1
                } else if tag == .close(name) {
                    if depth == 0 { return j }
                    depth -= 1
                }
            }
            j += 1
        }
        return nil
    }

    private static func wrap(_ name: String, _ inner: ArraySlice<InlineNode>, _ tags: [Tag?]) -> InlineNode {
        switch name {
        case "b", "strong": return .strong(children: transform(inner, tags))
        case "i", "em": return .emphasis(children: transform(inner, tags))
        case "s", "del", "strike": return .strikethrough(children: transform(inner, tags))
        case "u": return .htmlStyle(.underline, children: transform(inner, tags))
        case "sub": return .htmlStyle(.subscript, children: transform(inner, tags))
        case "sup": return .htmlStyle(.superscript, children: transform(inner, tags))
        // Code is literal: tags inside it stay as written.
        default: return .code(literalText(inner))
        }
    }

    private static func literalText<C: Collection>(_ nodes: C) -> String where C.Element == InlineNode {
        nodes.map { node -> String in
            switch node {
            case .text(let t), .code(let t), .html(let t), .inlineMath(let t): return t
            case .softBreak: return " "
            case .lineBreak: return "\n"
            case .emphasis(let ch), .strong(let ch), .strikethrough(let ch),
                 .link(_, let ch), .image(_, let ch), .htmlStyle(_, let ch):
                return literalText(ch)
            }
        }.joined()
    }
}
// END InlineHTMLTags

// MARK: - MarkdownContent (minimal replacement for MarkdownUI.MarkdownContent)

struct MarkdownContent: Hashable {
    let blocks: [BlockNode]

    init(_ markdown: String) {
        let (cleaned, mathSpans) = MarkdownMathExtractor.extract(from: markdown)
        var parsed = [BlockNode](markdown: cleaned)
        // [FEAT-261019-02] Whitelisted inline HTML. Text without "<" has no
        // tag, and skips the pass entirely.
        if InlineHTMLTags.mayContainTag(cleaned) {
            parsed = InlineHTMLTags.apply(parsed)
        }
        if mathSpans.isEmpty {
            self.blocks = parsed
        } else {
            self.blocks = MarkdownMathExtractor.restore(blocks: parsed, spans: mathSpans)
        }
    }

    init(blocks: [BlockNode]) {
        self.blocks = blocks
    }
}

// MARK: - Math Extraction

/// Extracts LaTeX math from markdown before cmark parsing, then restores math nodes in the AST.
enum MarkdownMathExtractor {
    struct MathSpan {
        let placeholder: String
        let latex: String
        let isBlock: Bool
    }

    /// Extract math expressions, replacing them with placeholders.
    /// Returns the cleaned markdown and the list of extracted spans.
    static func extract(from markdown: String) -> (String, [MathSpan]) {
        var spans: [MathSpan] = []
        var result = ""
        let chars = Array(markdown)
        let count = chars.count
        var i = 0

        // [issue #117-3] Positions that live inside a fenced block or an inline
        // code span. The main loop below already refuses to *open* a formula
        // inside code, but the closing-delimiter searches used to be blind
        // scans: one bare `$$` in prose would happily pair with a `$$` sitting
        // inside a later ``` fence and swallow every paragraph in between —
        // including the fence's own opening line, which then left the closing
        // ``` to start a *new* fence and turn the rest of the document into a
        // code block. Precomputing the mask once keeps the searches O(n) and
        // lets every finder reject a closer that isn't in the same plain-text
        // region as its opener.
        let codeMask = buildCodeMask(chars: chars)

        // Track code fences and inline code to skip them
        var inFencedCode = false
        var fenceChar: Character = "`"
        var fenceLen = 0

        while i < count {
            // Check for fenced code blocks (``` or ~~~)
            if !inFencedCode && (i == 0 || chars[i - 1] == "\n" || (i > 0 && chars[i - 1] == "\r")) {
                let fc = chars[i]
                if fc == "`" || fc == "~" {
                    var fl = 0
                    var j = i
                    while j < count && chars[j] == fc { fl += 1; j += 1 }
                    if fl >= 3 {
                        inFencedCode = true
                        fenceChar = fc
                        fenceLen = fl
                        // Copy the fence line
                        while i < count && chars[i] != "\n" {
                            result.append(chars[i]); i += 1
                        }
                        if i < count { result.append(chars[i]); i += 1 } // newline
                        continue
                    }
                }
            }

            if inFencedCode {
                // Look for closing fence
                if (i == 0 || chars[i - 1] == "\n") && chars[i] == fenceChar {
                    var fl = 0
                    var j = i
                    while j < count && chars[j] == fenceChar { fl += 1; j += 1 }
                    if fl >= fenceLen {
                        inFencedCode = false
                        // Copy through the rest of the fence line
                        while i < count && chars[i] != "\n" {
                            result.append(chars[i]); i += 1
                        }
                        if i < count { result.append(chars[i]); i += 1 }
                        continue
                    }
                }
                result.append(chars[i]); i += 1
                continue
            }

            // Skip inline code spans
            if chars[i] == "`" {
                var backtickLen = 0
                var j = i
                while j < count && chars[j] == "`" { backtickLen += 1; j += 1 }
                // Find matching closing backticks
                var found = false
                var k = j
                while k <= count - backtickLen {
                    var matchLen = 0
                    while k + matchLen < count && chars[k + matchLen] == "`" { matchLen += 1 }
                    if matchLen == backtickLen {
                        // Copy everything from i through k + matchLen - 1
                        for idx in i..<(k + matchLen) {
                            result.append(chars[idx])
                        }
                        i = k + matchLen
                        found = true
                        break
                    }
                    if matchLen > 0 { k += matchLen } else { k += 1 }
                }
                if found { continue }
                // No matching close — just output the backticks
                for idx in i..<j { result.append(chars[idx]) }
                i = j
                continue
            }

            // Escaped dollar sign
            if chars[i] == "\\" && i + 1 < count && chars[i + 1] == "$" {
                result.append(chars[i]); result.append(chars[i + 1])
                i += 2
                continue
            }

            // Check for \[ ... \] (display math)
            if chars[i] == "\\" && i + 1 < count && chars[i + 1] == "[" {
                if let end = findClosingBracket(chars: chars, from: i + 2, close: "\\]", codeMask: codeMask) {
                    let latex = stripBlockquoteMarkers(String(chars[(i + 2)..<end]))
                    let placeholder = "\u{FFFC}MATH\(spans.count)\u{FFFC}"
                    spans.append(MathSpan(placeholder: placeholder, latex: latex, isBlock: true))
                    result.append(placeholder)
                    i = end + 2 // skip past \]
                    continue
                }
            }

            // Check for \( ... \) (inline math)
            if chars[i] == "\\" && i + 1 < count && chars[i + 1] == "(" {
                if let end = findClosingBracket(chars: chars, from: i + 2, close: "\\)", codeMask: codeMask) {
                    let latex = String(chars[(i + 2)..<end])
                    let placeholder = "\u{FFFC}MATH\(spans.count)\u{FFFC}"
                    spans.append(MathSpan(placeholder: placeholder, latex: latex, isBlock: false))
                    result.append(placeholder)
                    i = end + 2
                    continue
                }
            }

            // Check for $$ ... $$ (display math)
            if chars[i] == "$" && i + 1 < count && chars[i + 1] == "$" {
                if let end = findDoubleDollar(chars: chars, from: i + 2, codeMask: codeMask) {
                    let latex = stripBlockquoteMarkers(String(chars[(i + 2)..<end]))
                    // [issue #117-3] A model that forgets to close `$$`, or prose
                    // that merely mentions `$$`, used to pair with whatever `$$`
                    // came next and swallow the paragraphs in between into one
                    // giant "formula" that fails to parse and renders as an
                    // unbounded wall of text. Display math is legitimately
                    // multi-line, so we can't just ban newlines — instead
                    // require the captured body to still look like a formula.
                    if isPlausibleDisplayMath(latex) {
                        let placeholder = "\u{FFFC}MATH\(spans.count)\u{FFFC}"
                        spans.append(MathSpan(placeholder: placeholder, latex: latex, isBlock: true))
                        result.append(placeholder)
                        i = end + 2
                        continue
                    }
                }
            }

            // Check for $ ... $ (inline math)
            // [T-math-dollar-rules] `${NAME}` and `$NAME` are shell variables,
            // not openers (rules 2 and 3 above `variableNameLength`).
            if chars[i] == "$" && i + 1 < count && chars[i + 1] != "$" && chars[i + 1] != " "
                && !opensVariable(chars: chars, at: i) {
                if let end = findSingleDollar(chars: chars, from: i + 1, codeMask: codeMask) {
                    let latex = String(chars[(i + 1)..<end])
                    // Heuristic: skip plain currency like $5, $10.
                    // [T-ios-table-cell-katex-false-positive] Also skip a span
                    // that is really a table-cell artifact: a row like
                    // `| 月付 | $20|$ **3** |` lets the `$` at `$20` pair with a
                    // later `$` and capture `20|` (a number + the column pipe)
                    // as a fake formula — rendered serif-italic with the bold
                    // `**3**` lost. See isTablePipeArtifact for the rule
                    // (whitespace-adjacent or unbalanced bars), which preserves
                    // real absolute-value formulas like $|x|$ / $\|v\|$.
                    if looksLikeMath(latex) && !isTablePipeArtifact(latex) {
                        let placeholder = "\u{FFFC}MATH\(spans.count)\u{FFFC}"
                        spans.append(MathSpan(placeholder: placeholder, latex: latex, isBlock: false))
                        result.append(placeholder)
                        i = end + 1
                        continue
                    }
                }
            }

            result.append(chars[i])
            i += 1
        }

        return (result, spans)
    }

    /// Restore math nodes in the parsed AST by replacing placeholder text nodes.
    static func restore(blocks: [BlockNode], spans: [MathSpan]) -> [BlockNode] {
        let placeholderMap = Dictionary(uniqueKeysWithValues: spans.map { ($0.placeholder, $0) })
        return blocks.map { restoreBlock($0, placeholderMap: placeholderMap) }
    }

    // MARK: - Private Helpers

    /// Strip blockquote markers from a multi-line math body.
    ///
    /// Math is extracted before block-level parsing, so a display formula
    /// written inside a blockquote carries the continuation lines' `> `
    /// markers straight into the LaTeX string:
    ///
    ///     > $$
    ///     > E = mc^2
    ///     > $$
    ///
    /// used to yield latex `"\n> E = mc^2\n> "` and render a literal `>`.
    /// Only strip when *every* non-blank line after the first carries a
    /// `^ {0,3}> ?` marker — that proves the whole span really sits inside a
    /// quote, and protects legitimate formula content that merely starts a
    /// line with `>` (comparison / matrix rows).
    /// Single-line spans contain no newline and return untouched.
    static func stripBlockquoteMarkers(_ latex: String) -> String {
        guard latex.contains("\n") else { return latex }

        // The opening `$$`/`\[` is consumed by the caller, so the first
        // segment is the remainder of the marker line and never carries a
        // marker of its own — validate and strip only lines 2…n.
        var lines = latex.components(separatedBy: "\n")
        var sawMarker = false
        for idx in 1..<lines.count {
            let line = lines[idx]
            var cursor = line.startIndex
            var spaces = 0
            while cursor < line.endIndex, line[cursor] == " ", spaces < 3 {
                cursor = line.index(after: cursor)
                spaces += 1
            }
            guard cursor < line.endIndex else { continue } // blank line: neutral
            guard line[cursor] == ">" else { return latex } // a bare line — not a quote
            sawMarker = true
            cursor = line.index(after: cursor)
            if cursor < line.endIndex, line[cursor] == " " { cursor = line.index(after: cursor) }
            lines[idx] = String(line[cursor...])
        }
        guard sawMarker else { return latex }
        return lines.joined(separator: "\n")
    }

    /// [issue #117-3] Mark every character that sits inside a fenced code block
    /// or an inline code span, so closing-delimiter searches can refuse to pair
    /// across a code boundary.
    ///
    /// The scan mirrors the fence / backtick handling in `extract` exactly —
    /// same "fence must start a line and be >= 3 chars" rule, same
    /// "closing run must be at least as long as the opening run" rule, same
    /// backtick-run matching for inline spans — so a delimiter the main loop
    /// considers "inside code" is precisely the one this mask marks. Fence
    /// lines and the backticks themselves are marked too: a `$$` fused to a
    /// fence marker belongs to the code region either way.
    private static func buildCodeMask(chars: [Character]) -> [Bool] {
        let count = chars.count
        var mask = [Bool](repeating: false, count: count)
        var i = 0
        var inFencedCode = false
        var fenceChar: Character = "`"
        var fenceLen = 0

        while i < count {
            let atLineStart = (i == 0 || chars[i - 1] == "\n" || chars[i - 1] == "\r")

            if !inFencedCode && atLineStart && (chars[i] == "`" || chars[i] == "~") {
                let fc = chars[i]
                var fl = 0
                var j = i
                while j < count && chars[j] == fc { fl += 1; j += 1 }
                if fl >= 3 {
                    inFencedCode = true
                    fenceChar = fc
                    fenceLen = fl
                    while i < count && chars[i] != "\n" { mask[i] = true; i += 1 }
                    if i < count { mask[i] = true; i += 1 }
                    continue
                }
            }

            if inFencedCode {
                if atLineStart && chars[i] == fenceChar {
                    var fl = 0
                    var j = i
                    while j < count && chars[j] == fenceChar { fl += 1; j += 1 }
                    if fl >= fenceLen {
                        inFencedCode = false
                        while i < count && chars[i] != "\n" { mask[i] = true; i += 1 }
                        if i < count { mask[i] = true; i += 1 }
                        continue
                    }
                }
                mask[i] = true
                i += 1
                continue
            }

            if chars[i] == "`" {
                var backtickLen = 0
                var j = i
                while j < count && chars[j] == "`" { backtickLen += 1; j += 1 }
                var found = false
                var k = j
                while k <= count - backtickLen {
                    var matchLen = 0
                    while k + matchLen < count && chars[k + matchLen] == "`" { matchLen += 1 }
                    if matchLen == backtickLen {
                        for idx in i..<(k + matchLen) { mask[idx] = true }
                        i = k + matchLen
                        found = true
                        break
                    }
                    if matchLen > 0 { k += matchLen } else { k += 1 }
                }
                if found { continue }
                // Unmatched backtick run: not a code span, leave it unmasked.
                i = j
                continue
            }

            i += 1
        }
        return mask
    }

    private static func findClosingBracket(chars: [Character], from start: Int, close: String, codeMask: [Bool]) -> Int? {
        let closeChars = Array(close)
        var i = start
        while i <= chars.count - closeChars.count {
            var match = true
            for j in 0..<closeChars.count {
                if chars[i + j] != closeChars[j] { match = false; break }
            }
            if match && !codeMask[i] { return i }
            i += 1
        }
        return nil
    }

    private static func findDoubleDollar(chars: [Character], from start: Int, codeMask: [Bool]) -> Int? {
        var i = start
        while i < chars.count - 1 {
            if chars[i] == "$" && chars[i + 1] == "$" && !codeMask[i] { return i }
            i += 1
        }
        return nil
    }

    private static func findSingleDollar(chars: [Character], from start: Int, codeMask: [Bool]) -> Int? {
        var i = start
        while i < chars.count {
            if chars[i] == "\\" && i + 1 < chars.count { i += 2; continue } // skip escaped
            // [T-math-dollar-rules] rule 1: the dollar of an amount or of a
            // variable starts that, it does not end a formula
            // (`$5-$10`, `$HOME/bin:$PATH`).
            if chars[i] == "$" && !codeMask[i] && startsAmountOrVariable(chars: chars, at: i) { return nil }
            if chars[i] == "$" && (i == 0 || chars[i - 1] != " ") && !codeMask[i] { return i }
            // Rule 4: after a blank it opens the next thing. What began with
            // a digit ends there, as the amount it was: in "$10 and $x+1$"
            // the formula is x+1.
            if chars[i] == "$" && !codeMask[i] && start < chars.count && isASCIIDigit(chars[start]) { return nil }
            if chars[i] == "\n" { return nil } // single-line only
            i += 1
        }
        return nil
    }

    // MARK: Amounts and shell variables
    //
    // [T-math-dollar-rules] (user decision 2026-10-13; the Windows port has the
    // same rules in minis-markdown/src/math.rs and both run one list of test
    // vectors — MathExtractorDollarRulesTests.swift.)
    //
    // A dollar is also money and a shell's variable mark. Four rules keep those
    // out of the formulas; everything else is the extraction as it was.
    //  1. A `$` followed by a digit (`$10`), by `{NAME}` or by an upper-case
    //     name (`$HOME`) never *closes* a formula - it begins something.
    //  2. `${NAME}` never opens a formula.
    //  3. `$NAME` (upper case, two characters or more) does not open one when
    //     the name is followed by what follows a variable - the end of the
    //     line, one of `/ : ; , . " ' ) ]`, or a blank and then a word. It
    //     still does when a formula goes on: `$AB$`, `$PV = nRT$`,
    //     `$AB \parallel CD$`.
    //  4. What opens with `$` and a digit (`$2x+1=5$` is a formula, `$10` an
    //     amount) does not reach past a later `$` that stands after a blank.
    // A `$` followed by a digit may still open a formula: an amount on its own
    // was never one (`looksLikeMath`).

    private static func isASCIIDigit(_ ch: Character) -> Bool {
        ch.isASCII && ch.isNumber
    }

    private static func isASCIIUpper(_ ch: Character) -> Bool {
        ch.isASCII && ch.isUppercase
    }

    private static func isASCIILower(_ ch: Character) -> Bool {
        ch.isASCII && ch.isLowercase
    }

    /// The length of an upper-case variable name at `from`, 0 when there is
    /// none: two or more of `A-Z 0-9` starting with a letter, then any number
    /// of `_WORD` parts that each start with a letter (`HOME`, `MY_VAR`,
    /// `XDG_CONFIG_HOME`), with no lower-case letter after it (`$NaCl`).
    ///
    /// An underscore is also a subscript, so the name stops short of one that
    /// is followed by a digit, and a single letter is no name:
    /// `$X_1, X_2$`, `$H_0: \mu = 0$`, `$P_1 V_1 = P_2 V_2$` are formulas (the
    /// first version counted `_` and digits into the name and took all three
    /// for variables).
    private static func variableNameLength(chars: [Character], from: Int) -> Int {
        func upper(_ i: Int) -> Bool { i < chars.count && isASCIIUpper(chars[i]) }
        func part(_ i: Int) -> Bool { i < chars.count && (isASCIIUpper(chars[i]) || isASCIIDigit(chars[i])) }
        guard upper(from) else { return 0 }
        var len = 1
        while part(from + len) { len += 1 }
        if len < 2 { return 0 }
        while from + len < chars.count && chars[from + len] == "_" && upper(from + len + 1) {
            len += 2
            while part(from + len) { len += 1 }
        }
        // What follows continues the word (`NaCl`) or is a subscript (`AB_1`):
        // a formula's, not a variable's.
        let continued = from + len < chars.count && isASCIILower(chars[from + len])
        let subscripted = from + len < chars.count && chars[from + len] == "_"
        return (continued || subscripted) ? 0 : len
    }

    /// `{NAME}` at `from`, any case: `[A-Za-z_][A-Za-z0-9_]*` in braces - and
    /// not followed by `^` or `_`, which make it a formula's group
    /// (`${a}^{2}+{b}^{2}$`, `${x}^2$`).
    private static func isBracedVariable(chars: [Character], from: Int) -> Bool {
        guard from < chars.count, chars[from] == "{" else { return false }
        var name = 0
        while from + 1 + name < chars.count {
            let ch = chars[from + 1 + name]
            guard ch.isASCII && (ch.isLetter || ch.isNumber) || ch == "_" else { break }
            name += 1
        }
        guard name > 0, !isASCIIDigit(chars[from + 1]) else { return false }
        guard from + 1 + name < chars.count, chars[from + 1 + name] == "}" else { return false }
        let after = from + 2 + name
        return !(after < chars.count && (chars[after] == "^" || chars[after] == "_"))
    }

    /// Rule 1: the `$` at `at` begins an amount or a variable.
    private static func startsAmountOrVariable(chars: [Character], at: Int) -> Bool {
        if at + 1 < chars.count && isASCIIDigit(chars[at + 1]) { return true }
        return isBracedVariable(chars: chars, from: at + 1) || variableNameLength(chars: chars, from: at + 1) > 0
    }

    /// Rules 2 and 3: the `$` at `at` is a variable's, not a formula's opener.
    private static func opensVariable(chars: [Character], at: Int) -> Bool {
        if isBracedVariable(chars: chars, from: at + 1) { return true }
        let len = variableNameLength(chars: chars, from: at + 1)
        if len == 0 { return false }
        let after = at + 1 + len
        guard after < chars.count else { return true }
        let ch = chars[after]
        if ch.isNewline { return true }
        if ["/", ":", ";", ",", ".", "\"", "'", ")", "]"].contains(ch) { return true }
        if ch == " " || ch == "\t" {
            var k = after
            while k < chars.count && (chars[k] == " " || chars[k] == "\t") { k += 1 }
            guard k < chars.count else { return true }
            return chars[k].isLetter || chars[k].isNumber || chars[k].isNewline
        }
        return false
    }

    /// [issue #117-3] Guard against a `$$` opener pairing with a far-away `$$`
    /// and capturing prose. Only applied to the multi-line case: a single-line
    /// `$$…$$` is unambiguous and always accepted, so ordinary formulas — the
    /// overwhelming majority — are untouched by this rule.
    ///
    /// A real multi-line display formula is dense with LaTeX machinery
    /// (`\frac`, `\begin{aligned}`, `^`, `_`, `&`, `\\`), while a runaway
    /// capture is mostly sentences and blank lines. Two cheap signals separate
    /// them: a blank line means a paragraph break (never valid *inside* one
    /// formula), and the body must carry at least one LaTeX glyph.
    private static func isPlausibleDisplayMath(_ content: String) -> Bool {
        guard content.contains("\n") else { return true } // single-line: always fine

        // An *interior* blank line is a paragraph break — a formula never spans
        // one. The newlines hugging the delimiters in the conventional
        //     $$
        //     E = mc^2
        //     $$
        // layout are not blank lines in this sense, so trim the edges first.
        let body = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty { return false }
        let hasBlankLine = body
            .components(separatedBy: "\n")
            .contains { $0.trimmingCharacters(in: .whitespaces).isEmpty }
        if hasBlankLine { return false }

        let latexGlyphs: Set<Character> = ["\\", "^", "_", "{", "}", "&", "=", "∫", "∑", "∏", "√"]
        return content.contains { latexGlyphs.contains($0) }
    }

    /// Heuristic: content looks like LaTeX rather than prose or currency.
    ///
    /// [issue #117-1] The old rule was "has a math glyph, or is longer than 2
    /// characters", which rejected the single- and double-letter variables that
    /// dominate real math (`$x$`, `$n$`, `$xy$`) — the literal dollar-wrapped
    /// text then leaked into the rendered output. Ported from the Android
    /// T208 fix (`MarkdownParser.kt`) so both platforms accept the same spans.
    private static func looksLikeMath(_ content: String) -> Bool {
        if content.isEmpty { return false }
        let mathChars: Set<Character> = ["\\", "^", "_", "{", "}", "∫", "∑", "∏", "√", "+", "-", "=", "<", ">"]
        for ch in content {
            if mathChars.contains(ch) { return true }
        }
        // Currency heuristic: `$5和$10`, `$1,000,$2,000` lead with a digit. Skip,
        // unless the whole span is a number with an optional variable: `$2$`,
        // `$0.5$`, `$2x$`. Paired dollars around exactly that are not money, and
        // an amount in a sentence does not survive the check (`$5元`, `$5 or $6`).
        guard let first = content.first, let last = content.last else { return false }
        if first.isNumber { return isNumberWithVariable(content) }
        if first.isWhitespace || last.isWhitespace { return false }
        // Short, unbroken alphanumeric runs are variables: `x`, `n`, `xy`, `R_0`.
        if content.count <= 30 && content.allSatisfy({ $0.isLetter || $0.isNumber }) { return true }
        return content.count > 2
    }

    /// `2`, `0.5`, `2x`, `3ab`: digits, at most one decimal part, ASCII letters.
    private static func isNumberWithVariable(_ content: String) -> Bool {
        let scalars = Array(content.unicodeScalars)
        var i = 0
        func skipDigits() { while i < scalars.count, ("0"..."9").contains(scalars[i]) { i += 1 } }
        skipDigits()
        if i < scalars.count, scalars[i] == ".", i + 1 < scalars.count, ("0"..."9").contains(scalars[i + 1]) {
            i += 1
            skipDigits()
        }
        return scalars[i...].allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0) }
    }

    /// [T-ios-table-cell-katex-false-positive] True when a candidate inline-math
    /// span is really a markdown table-cell artifact (a `$` that paired across
    /// `|` column separators) rather than a formula. Two signals, both of which
    /// a real formula avoids:
    ///   1. An unescaped pipe with whitespace on a side — the table column
    ///      separator is written ` | ` / `| ` / ` |`. Real LaTeX keeps pipes
    ///      flush against operands.
    ///   2. An ODD number of unescaped pipes — absolute-value / norm bars always
    ///      come in balanced pairs (`|x|`, `\frac{|a|}{|b|}`), so an odd count
    ///      (e.g. `20|`, `240|`) is a stray column separator, not math.
    /// Escaped `\|` (LaTeX norm) is never counted as a bare pipe.
    private static func isTablePipeArtifact(_ content: String) -> Bool {
        let chars = Array(content)
        var bareCount = 0
        for (idx, ch) in chars.enumerated() where ch == "|" {
            if idx > 0 && chars[idx - 1] == "\\" { continue }   // escaped norm bar
            bareCount += 1
            let prevIsSpace = idx > 0 && chars[idx - 1].isWhitespace
            let nextIsSpace = idx + 1 < chars.count && chars[idx + 1].isWhitespace
            if prevIsSpace || nextIsSpace { return true }
        }
        return bareCount % 2 == 1
    }

    private static func restoreBlock(_ block: BlockNode, placeholderMap: [String: MathSpan]) -> BlockNode {
        switch block {
        case .paragraph(let content):
            let restored = restoreInlines(content, placeholderMap: placeholderMap)
            // If paragraph contains only a single block-math placeholder, promote to mathBlock
            if restored.count == 1, case .inlineMath(let latex) = restored[0] {
                if let span = placeholderMap.values.first(where: { $0.latex == latex && $0.isBlock }) {
                    return .mathBlock(content: span.latex)
                }
            }
            // Check for mathBlock in a paragraph that has only whitespace + the math
            let nonWhitespace = restored.filter {
                switch $0 {
                case .text(let t): return !t.trimmingCharacters(in: .whitespaces).isEmpty
                case .softBreak, .lineBreak: return false
                default: return true
                }
            }
            if nonWhitespace.count == 1, case .inlineMath(let latex) = nonWhitespace[0] {
                if let span = placeholderMap.values.first(where: { $0.latex == latex && $0.isBlock }) {
                    return .mathBlock(content: span.latex)
                }
            }
            return .paragraph(content: restored)
        case .heading(let level, let content):
            return .heading(level: level, content: restoreInlines(content, placeholderMap: placeholderMap))
        case .blockquote(let children):
            return .blockquote(children: children.map { restoreBlock($0, placeholderMap: placeholderMap) })
        case .bulletedList(let isTight, let items):
            return .bulletedList(isTight: isTight, items: items.map {
                RawListItem(children: $0.children.map { restoreBlock($0, placeholderMap: placeholderMap) })
            })
        case .numberedList(let isTight, let start, let items):
            return .numberedList(isTight: isTight, start: start, items: items.map {
                RawListItem(children: $0.children.map { restoreBlock($0, placeholderMap: placeholderMap) })
            })
        case .taskList(let isTight, let items):
            return .taskList(isTight: isTight, items: items.map {
                RawTaskListItem(isCompleted: $0.isCompleted, children: $0.children.map { restoreBlock($0, placeholderMap: placeholderMap) })
            })
        case .table(let alignments, let rows):
            return .table(columnAlignments: alignments, rows: rows.map { row in
                RawTableRow(cells: row.cells.map { cell in
                    RawTableCell(content: restoreInlines(cell.content, placeholderMap: placeholderMap))
                })
            })
        default:
            return block
        }
    }

    private static func restoreInlines(_ inlines: [InlineNode], placeholderMap: [String: MathSpan]) -> [InlineNode] {
        inlines.flatMap { restoreInline($0, placeholderMap: placeholderMap) }
    }

    private static func restoreInline(_ node: InlineNode, placeholderMap: [String: MathSpan]) -> [InlineNode] {
        switch node {
        case .text(let text):
            return splitTextWithPlaceholders(text, placeholderMap: placeholderMap)
        case .emphasis(let children):
            return [.emphasis(children: children.flatMap { restoreInline($0, placeholderMap: placeholderMap) })]
        case .strong(let children):
            return [.strong(children: children.flatMap { restoreInline($0, placeholderMap: placeholderMap) })]
        case .strikethrough(let children):
            return [.strikethrough(children: children.flatMap { restoreInline($0, placeholderMap: placeholderMap) })]
        case .link(let dest, let children):
            return [.link(destination: dest, children: children.flatMap { restoreInline($0, placeholderMap: placeholderMap) })]
        case .image(let src, let children):
            return [.image(source: src, children: children.flatMap { restoreInline($0, placeholderMap: placeholderMap) })]
        case .htmlStyle(let style, let children):
            return [.htmlStyle(style, children: children.flatMap { restoreInline($0, placeholderMap: placeholderMap) })]
        default:
            return [node]
        }
    }

    private static func splitTextWithPlaceholders(_ text: String, placeholderMap: [String: MathSpan]) -> [InlineNode] {
        var result: [InlineNode] = []
        var remaining = text

        while !remaining.isEmpty {
            // Find the next placeholder
            var earliest: (range: Range<String.Index>, span: MathSpan)?
            for (placeholder, span) in placeholderMap {
                if let range = remaining.range(of: placeholder) {
                    if earliest == nil || range.lowerBound < earliest!.range.lowerBound {
                        earliest = (range, span)
                    }
                }
            }

            guard let match = earliest else {
                result.append(.text(remaining))
                break
            }

            // Text before the placeholder
            let before = String(remaining[remaining.startIndex..<match.range.lowerBound])
            if !before.isEmpty {
                result.append(.text(before))
            }

            // The math node
            result.append(.inlineMath(match.span.latex))

            remaining = String(remaining[match.range.upperBound...])
        }

        return result
    }
}

// MARK: - cmark parsing glue

extension Array where Element == BlockNode {
    init(markdown: String) {
        let blocks = UnsafeNode.parseMarkdown(markdown) { document in
            document.children.compactMap(BlockNode.init(unsafeNode:))
        }
        self.init(blocks ?? .init())
    }
}

extension BlockNode {
    fileprivate init?(unsafeNode: UnsafeNode) {
        switch unsafeNode.nodeType {
        case .blockquote:
            self = .blockquote(children: unsafeNode.children.compactMap(BlockNode.init(unsafeNode:)))
        case .list:
            if unsafeNode.children.contains(where: \.isTaskListItem) {
                self = .taskList(
                    isTight: unsafeNode.isTightList,
                    items: unsafeNode.children.map(RawTaskListItem.init(unsafeNode:))
                )
            } else {
                switch unsafeNode.listType {
                case CMARK_BULLET_LIST:
                    self = .bulletedList(
                        isTight: unsafeNode.isTightList,
                        items: unsafeNode.children.map(RawListItem.init(unsafeNode:))
                    )
                case CMARK_ORDERED_LIST:
                    self = .numberedList(
                        isTight: unsafeNode.isTightList,
                        start: unsafeNode.listStart,
                        items: unsafeNode.children.map(RawListItem.init(unsafeNode:))
                    )
                default:
                    fatalError("cmark reported a list node without a list type.")
                }
            }
        case .codeBlock:
            self = .codeBlock(fenceInfo: unsafeNode.fenceInfo, content: unsafeNode.literal ?? "")
        case .htmlBlock:
            self = .htmlBlock(content: unsafeNode.literal ?? "")
        case .paragraph:
            self = .paragraph(content: unsafeNode.children.compactMap(InlineNode.init(unsafeNode:)))
        case .heading:
            self = .heading(
                level: unsafeNode.headingLevel,
                content: unsafeNode.children.compactMap(InlineNode.init(unsafeNode:))
            )
        case .table:
            self = .table(
                columnAlignments: unsafeNode.tableAlignments,
                rows: unsafeNode.children.map(RawTableRow.init(unsafeNode:))
            )
        case .thematicBreak:
            self = .thematicBreak
        default:
            assertionFailure("Unhandled node type '\(unsafeNode.nodeType)' in BlockNode.")
            return nil
        }
    }
}

extension RawListItem {
    fileprivate init(unsafeNode: UnsafeNode) {
        guard unsafeNode.nodeType == .item else {
            fatalError("Expected a list item but got a '\(unsafeNode.nodeType)' instead.")
        }
        self.init(children: unsafeNode.children.compactMap(BlockNode.init(unsafeNode:)))
    }
}

extension RawTaskListItem {
    fileprivate init(unsafeNode: UnsafeNode) {
        guard unsafeNode.nodeType == .taskListItem || unsafeNode.nodeType == .item else {
            fatalError("Expected a list item but got a '\(unsafeNode.nodeType)' instead.")
        }
        self.init(
            isCompleted: unsafeNode.isTaskListItemChecked,
            children: unsafeNode.children.compactMap(BlockNode.init(unsafeNode:))
        )
    }
}

extension RawTableRow {
    fileprivate init(unsafeNode: UnsafeNode) {
        guard unsafeNode.nodeType == .tableRow || unsafeNode.nodeType == .tableHead else {
            fatalError("Expected a table row but got a '\(unsafeNode.nodeType)' instead.")
        }
        self.init(cells: unsafeNode.children.map(RawTableCell.init(unsafeNode:)))
    }
}

extension RawTableCell {
    fileprivate init(unsafeNode: UnsafeNode) {
        guard unsafeNode.nodeType == .tableCell else {
            fatalError("Expected a table cell but got a '\(unsafeNode.nodeType)' instead.")
        }
        self.init(content: unsafeNode.children.compactMap(InlineNode.init(unsafeNode:)))
    }
}

extension InlineNode {
    fileprivate init?(unsafeNode: UnsafeNode) {
        switch unsafeNode.nodeType {
        case .text: self = .text(unsafeNode.literal ?? "")
        case .softBreak: self = .softBreak
        case .lineBreak: self = .lineBreak
        case .code: self = .code(unsafeNode.literal ?? "")
        case .html: self = .html(unsafeNode.literal ?? "")
        case .emphasis:
            self = .emphasis(children: unsafeNode.children.compactMap(InlineNode.init(unsafeNode:)))
        case .strong:
            self = .strong(children: unsafeNode.children.compactMap(InlineNode.init(unsafeNode:)))
        case .strikethrough:
            self = .strikethrough(children: unsafeNode.children.compactMap(InlineNode.init(unsafeNode:)))
        case .link:
            self = .link(
                destination: unsafeNode.url ?? "",
                children: unsafeNode.children.compactMap(InlineNode.init(unsafeNode:))
            )
        case .image:
            self = .image(
                source: unsafeNode.url ?? "",
                children: unsafeNode.children.compactMap(InlineNode.init(unsafeNode:))
            )
        default:
            assertionFailure("Unhandled node type '\(unsafeNode.nodeType)' in InlineNode.")
            return nil
        }
    }
}

// MARK: - UnsafeNode helpers

private typealias UnsafeNode = UnsafeMutablePointer<cmark_node>

extension UnsafeNode {
    fileprivate var nodeType: NodeType {
        let typeString = String(cString: cmark_node_get_type_string(self))
        guard let nodeType = NodeType(rawValue: typeString) else {
            fatalError("Unknown node type '\(typeString)' found.")
        }
        return nodeType
    }

    fileprivate var children: UnsafeNodeSequence {
        .init(cmark_node_first_child(self))
    }

    fileprivate var literal: String? {
        cmark_node_get_literal(self).map(String.init(cString:))
    }

    fileprivate var url: String? {
        cmark_node_get_url(self).map(String.init(cString:))
    }

    fileprivate var isTaskListItem: Bool {
        self.nodeType == .taskListItem
    }

    fileprivate var listType: cmark_list_type {
        cmark_node_get_list_type(self)
    }

    fileprivate var listStart: Int {
        Int(cmark_node_get_list_start(self))
    }

    fileprivate var isTaskListItemChecked: Bool {
        cmark_gfm_extensions_get_tasklist_item_checked(self)
    }

    fileprivate var isTightList: Bool {
        cmark_node_get_list_tight(self) != 0
    }

    fileprivate var fenceInfo: String? {
        cmark_node_get_fence_info(self).map(String.init(cString:))
    }

    fileprivate var headingLevel: Int {
        Int(cmark_node_get_heading_level(self))
    }

    fileprivate var tableColumns: Int {
        Int(cmark_gfm_extensions_get_table_columns(self))
    }

    fileprivate var tableAlignments: [RawTableColumnAlignment] {
        (0..<self.tableColumns).map { column in
            let ascii = cmark_gfm_extensions_get_table_alignments(self)[column]
            let scalar = UnicodeScalar(ascii)
            let character = Character(scalar)
            return .init(rawValue: character) ?? .none
        }
    }

    fileprivate static func parseMarkdown<ResultType>(
        _ markdown: String,
        body: (UnsafeNode) throws -> ResultType
    ) rethrows -> ResultType? {
        cmark_gfm_core_extensions_ensure_registered()

        // [T-strikethrough-syntax] Require a DOUBLE tilde for strikethrough.
        // cmark-gfm's strikethrough extension accepts a SINGLE `~` as a
        // delimiter by default, so prose using `~` as a range separator
        // (e.g. "msg 41797~42810", "6月14日~6月16日") was incorrectly struck
        // through. CMARK_OPT_STRIKETHROUGH_DOUBLE_TILDE makes only `~~text~~`
        // trigger strikethrough; a lone `~` stays literal — matching GFM.
        let parser = cmark_parser_new(CMARK_OPT_DEFAULT | CMARK_OPT_STRIKETHROUGH_DOUBLE_TILDE)
        defer { cmark_parser_free(parser) }

        let extensionNames: Set<String>

        if #available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *) {
            extensionNames = ["autolink", "strikethrough", "tagfilter", "tasklist", "table"]
        } else {
            extensionNames = ["autolink", "strikethrough", "tagfilter", "tasklist"]
        }

        for extensionName in extensionNames {
            guard let syntaxExtension = cmark_find_syntax_extension(extensionName) else {
                continue
            }
            cmark_parser_attach_syntax_extension(parser, syntaxExtension)
        }

        cmark_parser_feed(parser, markdown, markdown.utf8.count)

        guard let document = cmark_parser_finish(parser) else {
            return nil
        }

        defer { cmark_node_free(document) }
        return try body(document)
    }
}

// MARK: - NodeType enum

private enum NodeType: String {
    case document
    case blockquote = "block_quote"
    case list
    case item
    case codeBlock = "code_block"
    case htmlBlock = "html_block"
    case customBlock = "custom_block"
    case paragraph
    case heading
    case thematicBreak = "thematic_break"
    case text
    case softBreak = "softbreak"
    case lineBreak = "linebreak"
    case code
    case html = "html_inline"
    case customInline = "custom_inline"
    case emphasis = "emph"
    case strong
    case link
    case image
    case inlineAttributes = "attribute"
    case none = "NONE"
    case unknown = "<unknown>"

    // Extensions
    case strikethrough
    case table
    case tableHead = "table_header"
    case tableRow = "table_row"
    case tableCell = "table_cell"
    case taskListItem = "tasklist"
}

// MARK: - UnsafeNodeSequence

private struct UnsafeNodeSequence: Sequence {
    struct Iterator: IteratorProtocol {
        private var node: UnsafeNode?

        init(_ node: UnsafeNode?) {
            self.node = node
        }

        mutating func next() -> UnsafeNode? {
            guard let node else { return nil }
            defer { self.node = cmark_node_next(node) }
            return node
        }
    }

    private let node: UnsafeNode?

    init(_ node: UnsafeNode?) {
        self.node = node
    }

    func makeIterator() -> Iterator {
        .init(self.node)
    }
}
