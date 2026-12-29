import Foundation

/// Shared inline-Markdown formatter for macOS floating notification banners, toast cards,
/// and notification center rows so raw `**bold**`, `` `code` ``, and `[label](url)` syntax
/// never leaks verbatim into UI text.
public enum InlineMarkdown {
    private static let linkRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\[([^\]]+)\]\(([^)\s]+(?:\s+"[^"]*")?)\)"#,
        options: []
    )

    private static let headingPrefixRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?m)^\s{0,3}#{1,6}\s+"#,
        options: []
    )

    /// Rewrites `[label](url)` into clean `label` text and strips Markdown heading prefixes
    /// so narrow notification cards stay readable without dumping raw `t3-thread://` or `file://` URLs.
    public static func stripLinksAndHeadings(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        var out = raw
        if let linkRegex {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = linkRegex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "$1")
        }
        if let headingPrefixRegex {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = headingPrefixRegex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "")
        }
        return out
    }

    /// Parses inline Markdown (`**bold**`, `*italic*`, `` `code` ``) after replacing `[label](url)`
    /// links with `label`, with a safe plain-text fallback that strips dangling emphasis markers.
    public static func attributed(from raw: String) -> AttributedString {
        guard !raw.isEmpty else { return AttributedString() }
        let cleaned = stripDanglingEmphasis(stripLinksAndHeadings(raw))
        if let parsed = try? AttributedString(
            markdown: cleaned,
            options: .init(
                interpretedSyntax: .inlineOnlyPreservingWhitespace,
                failurePolicy: .returnPartiallyParsedIfPossible
            )
        ) {
            return parsed
        }
        let fallback = cleaned
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
        return AttributedString(fallback)
    }

    private static func stripDanglingEmphasis(_ text: String) -> String {
        var result = text
        let boldCount = result.components(separatedBy: "**").count - 1
        if boldCount % 2 != 0 {
            result = result.replacingOccurrences(of: "**", with: "")
        }
        let tickCount = result.filter { $0 == "`" }.count
        if tickCount % 2 != 0 {
            result = result.replacingOccurrences(of: "`", with: "")
        }
        return result
    }
}
