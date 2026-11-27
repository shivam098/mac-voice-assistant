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

    /// The rewrite as the model gave it, without what models put around it: a thinking block, white space, a line
    /// such as "Here is the rewritten text:", and quotes around the whole.
    public static func rewritten(_ reply: String) -> String {
        var text = reply
        if let end = text.range(of: "</think>") {
            text = String(text[end.upperBound...])
        }

        text = DotNet.trim(text)
        if let firstBreak = text.firstIndex(of: "\n") {
            let firstLine = DotNet.trim(String(text[..<firstBreak])).lowercased()
            if firstLine.hasSuffix(":") && (firstLine.hasPrefix("here is") || firstLine.hasPrefix("here's")) {
                text = DotNet.trim(String(text[text.index(after: firstBreak)...]))
            }
        }

        for (open, close) in [("\"", "\""), ("\u{201C}", "\u{201D}"), ("'", "'")]
        where text.count > 1 && text.hasPrefix(open) && text.hasSuffix(close)
            && !text.dropFirst().dropLast().contains(where: { String($0) == open || String($0) == close }) {
            text = DotNet.trim(String(text.dropFirst().dropLast()))
        }

        return text
    }
}

/// The brain's model can't rewrite text (`BrainModel.rewrite`'s default).
public struct BrainRewriteUnsupported: Error {
    public init() {}
}
