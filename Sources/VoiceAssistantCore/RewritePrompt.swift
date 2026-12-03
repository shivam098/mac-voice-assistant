import Foundation
import ThumbFreeCore

/// What the AI brain is told to rewrite the selected text (`BrainModel.rewrite`): a short system prompt and the
/// instruction with the text, answered in free text, not with a plan. Kept apart from `BrainPrompt`, the plan prompt
/// that was measured on Windows.
public enum RewritePrompt {
    static let system =
        "You rewrite the user's text as their instruction asks. Reply with the rewritten text only: no quotes around "
        + "it, no title, no explanation, and nothing before or after it. Keep the meaning, names, numbers, links and "
        + "the language, unless the instruction asks to change them. Keep line breaks, paragraphs and lists where they "
        + "still fit."

    /// The conversation for rewriting `text` as `instruction` asks.
    public static func messages(_ text: String, _ instruction: String) -> [ChatTurn] {
        [
            ChatTurn(role: "system", content: system),
            ChatTurn(role: "user", content: "Instruction: \(instruction)\n\nText:\n\(text)"),
        ]
    }

    /// The rewrite of `original` as the model gave it, without what models put around it: a thinking block, white
    /// space (at the ends, and at the ends of lines, as Markdown's line breaks), a first line such as "Here is the
    /// rewritten text:", and quotes around the whole. What `original` has itself, such a line or quotes, is kept.
    public static func rewritten(_ reply: String, original: String) -> String {
        var text = reply
        if let end = text.range(of: "</think>") {
            text = String(text[end.upperBound...])
        }

        text = trimmedLines(text)
        if let firstBreak = text.firstIndex(of: "\n"), !Self.introduces(original) {
            if introduces(String(text[..<firstBreak])) {
                text = DotNet.trim(String(text[text.index(after: firstBreak)...]))
            }
        }

        let source = DotNet.trim(original)
        for (open, close) in [("\"", "\""), ("\u{201C}", "\u{201D}"), ("'", "'")]
        where quoted(text, open, close) && !quoted(source, open, close) {
            text = DotNet.trim(String(text.dropFirst().dropLast()))
        }

        return text
    }

    /// "Here is the rewritten text:", "Here's a shorter version:": a line that introduces what follows.
    private static func introduces(_ text: String) -> Bool {
        let line = DotNet.trim(String(text.prefix { $0 != "\n" })).lowercased()
        return line.hasSuffix(":") && (line.hasPrefix("here is") || line.hasPrefix("here's"))
    }

    /// The whole text is between `open` and `close`, with neither inside.
    private static func quoted(_ text: String, _ open: String, _ close: String) -> Bool {
        text.count > 1 && text.hasPrefix(open) && text.hasSuffix(close)
            && !text.dropFirst().dropLast().contains { String($0) == open || String($0) == close }
    }

    /// Without white space at its ends and at the end of each line.
    private static func trimmedLines(_ text: String) -> String {
        let lines = DotNet.replace(text, "\r\n", "\n").split(separator: "\n", omittingEmptySubsequences: false)
        let trimmed = lines.map { line -> String in
            var line = Substring(line)
            while let last = line.last, last == " " || last == "\t" {
                line = line.dropLast()
            }

            return String(line)
        }

        return DotNet.trim(trimmed.joined(separator: "\n"))
    }
}

/// The brain's model can't rewrite text (`BrainModel.rewrite`'s default).
public struct BrainRewriteUnsupported: Error {
    public init() {}
}

/// The rewrite didn't fit: the text and its rewrite are more than the model's context, or the reply was cut off.
/// Nothing of it is typed.
public struct BrainRewriteTooLong: Error {
    public init() {}
}
