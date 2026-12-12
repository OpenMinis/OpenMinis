//
//  MarkdownContentDirection.swift
//  Minis - markdown renderer module (Views/Chat/Markdown)
//
//  Layer: Support - per-paragraph text direction for rendered messages.
//
//  [FEAT-261105-13] A reply in Arabic or Persian reads right-to-left inside
//  the (still left-to-right) chat shell. Each rendered paragraph takes the
//  direction of its first strong character (`ContentDirection.firstStrong`):
//  a right-to-left paragraph gets `baseWritingDirection = .rightToLeft` and
//  right alignment, so its list marker, indent and quote bar move to the
//  right. Left-to-right and undecided paragraphs are NOT touched, so English
//  and Chinese output is attribute-for-attribute what it was before.
//
//  Never right-to-left: code blocks, tables, math, images (attachments - a
//  paragraph holding only an attachment has no text and is skipped), and
//  inline code / bare URLs inside a right-to-left paragraph, which are
//  embedded as left-to-right runs so their slashes and dots stay in place.
//
//  Module map and conventions: Bridge/SelectableMarkdownView.swift.
//

import UIKit

enum MarkdownContentDirection {
    /// Cheap pre-check: without a right-to-left letter there is nothing to do,
    /// and the caller returns its string untouched.
    static func containsRightToLeft(_ string: String) -> Bool {
        string.unicodeScalars.contains { ContentDirection.strongDirection(of: $0) == .rightToLeft }
    }

    /// The direction each paragraph of `text` resolves to, in order. `nil`
    /// means "left alone" (left-to-right, or no text at all). Exposed for tests.
    static func paragraphDirections(of text: NSAttributedString) -> [(range: NSRange, direction: ContentDirection?)] {
        let ns = text.string as NSString
        var out: [(NSRange, ContentDirection?)] = []
        // The last direction a paragraph decided. A paragraph that has text
        // but no strong character yet ("1. ", "— 2024", a bullet whose words
        // are still streaming in) keeps it, so a streaming Arabic list item
        // does not start on the left and jump right when its first letter
        // arrives. Only ever inherits from a paragraph in the same message.
        var inherited: ContentDirection?
        var cursor = 0
        while cursor < ns.length {
            let para = ns.paragraphRange(for: NSRange(location: cursor, length: 0))
            guard para.length > 0 else { break }
            cursor = NSMaxRange(para)
            if let decided = firstStrong(in: text, range: para) {
                inherited = decided
                out.append((para, decided))
            } else if hasVisibleText(ns, para) {
                out.append((para, inherited))
            } else {
                out.append((para, nil))
            }
        }
        return out
    }

    /// Apply right-to-left paragraph styles in place. Returns whether anything changed.
    @discardableResult
    static func apply(to text: NSMutableAttributedString) -> Bool {
        var changed = false
        for (range, direction) in paragraphDirections(of: text) where direction == .rightToLeft {
            makeRightToLeft(text, paragraph: range)
            changed = true
        }
        return changed
    }

    // MARK: - Detection

    /// First strong character of the paragraph, looking past inline code and
    /// bare URLs first (an Arabic sentence that opens with `npm` or a link is
    /// still an Arabic sentence). A paragraph made only of code or a URL
    /// falls back to its own characters, so it stays left-to-right.
    private static func firstStrong(in text: NSAttributedString, range: NSRange) -> ContentDirection? {
        var found: ContentDirection?
        text.enumerateAttributes(in: range, options: []) { attrs, run, stop in
            guard !isLeftToRightToken(attrs, run: run, in: text) else { return }
            let piece = (text.string as NSString).substring(with: run)
            if let d = ContentDirection.firstStrong(in: piece) {
                found = d
                stop.pointee = true
            }
        }
        if let found { return found }
        return ContentDirection.firstStrong(in: (text.string as NSString).substring(with: range))
    }

    private static func hasVisibleText(_ ns: NSString, _ range: NSRange) -> Bool {
        let piece = ns.substring(with: range)
        return piece.unicodeScalars.contains {
            $0 != "\u{FFFC}" && !CharacterSet.whitespacesAndNewlines.contains($0)
        }
    }

    /// Inline code, or a link whose visible text is the URL itself.
    private static func isLeftToRightToken(_ attrs: [NSAttributedString.Key: Any], run: NSRange, in text: NSAttributedString) -> Bool {
        if attrs[.inlineCodeText] != nil || attrs[.inlineCodeBackground] != nil { return true }
        if attrs[.link] != nil {
            let visible = (text.string as NSString).substring(with: run)
            return visible.contains("://") || visible.hasPrefix("www.")
        }
        return false
    }

    // MARK: - Styling

    /// LRE-style embedding, as an attribute (no characters are inserted, so
    /// copy, search offsets and selection are unaffected).
    private static let leftToRightEmbedding: [NSNumber] = [
        NSNumber(value: NSWritingDirection.leftToRight.rawValue | NSWritingDirectionFormatType.embedding.rawValue)
    ]

    private static func makeRightToLeft(_ text: NSMutableAttributedString, paragraph range: NSRange) {
        text.enumerateAttribute(.paragraphStyle, in: range, options: []) { value, run, _ in
            let style = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
                ?? NSMutableParagraphStyle()
            style.baseWritingDirection = .rightToLeft
            style.alignment = .right
            text.addAttribute(.paragraphStyle, value: style, range: run)
        }
        // Keep code and URLs left-to-right inside the right-to-left line.
        text.enumerateAttributes(in: range, options: []) { attrs, run, _ in
            if isLeftToRightToken(attrs, run: run, in: text) {
                text.addAttribute(.writingDirection, value: leftToRightEmbedding, range: run)
            }
        }
        // Plain-text paths and URLs in the prose (`/usr/local/bin`, `/v1`).
        let paragraphText = (text.string as NSString).substring(with: range)
        for token in ContentDirection.leftToRightTokenRanges(in: paragraphText) {
            let absolute = NSRange(location: range.location + token.location, length: token.length)
            text.addAttribute(.writingDirection, value: leftToRightEmbedding, range: absolute)
        }
    }
}
