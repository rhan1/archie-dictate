import Foundation

/// 1.29.23 (12-03 report): when clean-up fails, the pasted text still loses its standalone
/// uh/um/uhm/er/erm -- nothing else ("like", "you know", "so" stay), and quoted text is untouched.
public enum FillerPass {
    /// A whole lowercase or Capitalized token only: never inside "uh-huh"/"Er's", never "ER"/"UM" (fix pass: Codex + Fable reads).
    private static let word = "(?<![\\w'’-])(?:[Uu]h|[Uu]hm|[Uu]m|[Ee]r|[Ee]rm)(?![\\w'’-])"
    /// In order: a filler that is its own sentence ("Um." / "x. Um. y") goes whole; ", uh," keeps one comma;
    /// a leading "Uh, " goes; ", uh" before an end mark goes; any other "uh " goes.
    private static let rules: [(NSRegularExpression, String)] = [
        ("^\\s*\(word)[.!?…]+(?=\\s|$)\\s*", ""), ("(?<=[.!?…]\\s)\(word)[.!?…]+(?=\\s|$)\\s*", ""),
        (",\\s*\(word)\\s*,", ","), ("^\\s*\(word),?\\s*", ""), (",?\\s*\(word)(?=[.!?;:]|$)", ""), ("\(word),?\\s*", ""),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }
    private static let quoted = try! NSRegularExpression(pattern: "\"[^\"]*\"|“[^”]*”|‘[^’]*’")

    public static func drop(_ text: String) -> (text: String, removed: Int) {
        var out = "", removed = 0, cursor = text.startIndex
        func clean(_ piece: Substring) -> String {
            var s = String(piece)
            for (index, (rule, template)) in rules.enumerated() where (index != 0 && index != 3) || piece.startIndex == text.startIndex {
                let range = NSRange(s.startIndex..., in: s)
                removed += rule.numberOfMatches(in: s, range: range)
                s = rule.stringByReplacingMatches(in: s, range: range, withTemplate: template)
            }
            return s
        }
        for match in quoted.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            out += clean(text[cursor..<range.lowerBound]) + text[range]
            cursor = range.upperBound
        }
        return (out + clean(text[cursor...]), removed)
    }
}
