import Foundation

/// [FEAT-261105-15] Default exclusions inside a handed-off session directory.
///
/// Matched by path only (never by reading the file), case-insensitively,
/// against the path relative to the session directory. A file a message
/// references is never excluded: the chat would show a broken attachment.
enum HandoffExclusion {
    struct Match: Equatable {
        let reason: String
        let pattern: String
    }

    static let secretPatterns = [
        "**/.env", "**/.env.*", "**/*.pem", "**/*.key", "**/*.p12", "**/*.pfx",
        "**/id_rsa*", "**/id_ed25519*", "**/.ssh/**", "**/.netrc", "**/.npmrc",
        "**/.pypirc", "**/.git-credentials", "**/*token*.json", "**/.aws/credentials",
        "**/.config/gh/hosts.yml",
    ]
    static let regenerablePatterns = [
        "**/node_modules/**", "**/.venv/**", "**/__pycache__/**", "**/.git/objects/**",
    ]

    private static let compiled: [(NSRegularExpression, Match)] =
        secretPatterns.map { (regex($0), Match(reason: "secret_pattern", pattern: $0)) }
        + regenerablePatterns.map { (regex($0), Match(reason: "regenerable", pattern: $0)) }

    /// `**/` = zero or more directories, `*` = within one segment, a trailing
    /// `/**` = everything below.
    static func regex(_ pattern: String) -> NSRegularExpression {
        var out = "^"
        var i = pattern.startIndex
        while i < pattern.endIndex {
            let rest = pattern[i...]
            if rest.hasPrefix("**/") {
                out += "(?:[^/]+/)*"
                i = pattern.index(i, offsetBy: 3)
            } else if rest == "/**" {
                out += "/.*"
                i = pattern.endIndex
            } else if pattern[i] == "*" {
                out += "[^/]*"
                i = pattern.index(after: i)
            } else {
                out += NSRegularExpression.escapedPattern(for: String(pattern[i]))
                i = pattern.index(after: i)
            }
        }
        out += "$"
        return try! NSRegularExpression(pattern: out, options: [.caseInsensitive])
    }

    static func match(_ path: String, referenced: Set<String> = []) -> Match? {
        guard !referenced.contains(path) else { return nil }
        let range = NSRange(path.startIndex..., in: path)
        return compiled.first { $0.0.firstMatch(in: path, range: range) != nil }?.1
    }

    /// A directory is skipped whole when anything inside it would be (for the
    /// `/**` patterns), unless a referenced file lives below it.
    static func matchDirectory(_ path: String, referenced: Set<String> = []) -> Match? {
        let prefix = path + "/"
        guard !referenced.contains(where: { $0.hasPrefix(prefix) }) else { return nil }
        return match(prefix + "\u{1}child")
            .flatMap { $0.pattern.hasSuffix("/**") ? $0 : nil }
    }
}
