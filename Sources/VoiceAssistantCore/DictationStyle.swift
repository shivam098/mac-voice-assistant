import ThumbFreeCore

/// Developer dictation: "camel case user name" types "userName", "pascal case http client" "HttpClient", "snake case
/// max retry count" "max_retry_count" and "kebab case main nav bar" "main-nav-bar". The words up to the next
/// punctuation mark or line break take the casing. Only in a code editor, a terminal or the GitHub Copilot app
/// (`DictationTarget.code`): elsewhere "camel case" is more likely talked about than meant.
public enum CodeCasing {
    private static let command = NetRegex(
        #"\b(camel|pascal|snake|kebab|kabob)[ -]?case\b[,:]?[ ]+([\p{L}\p{N}']+(?:[ ][\p{L}\p{N}']+)*)"#, .ignoreCase)

    public static func apply(_ text: String) -> String {
        guard let first = command.match(text) else { return text }
        let cased = command.replace(text) { identifier($0.group(1), $0.group(2)) }

        // A dictation that's only a name ends without the full stop the recognizer gave it.
        let name = identifier(first.group(1), first.group(2))
        return first.range.lowerBound == text.startIndex && cased == name + "." ? name : cased
    }

    static func identifier(_ casing: String, _ words: String) -> String {
        let parts = words.split(separator: " ").map { DotNet.lowerInvariant(DotNet.replace(String($0), "'", "")) }
            .filter { !$0.isEmpty }
        switch DotNet.lowerInvariant(casing) {
        case "camel": return (parts.first ?? "") + parts.dropFirst().map(DotNet.upperFirst).joined()
        case "pascal": return parts.map(DotNet.upperFirst).joined()
        case "snake": return parts.joined(separator: "_")
        default: return parts.joined(separator: "-")
        }
    }
}

/// Casual style in chat apps (`DictationTarget.chat`, on unless Settings turns it off): a message ends without its
/// full stop ("Sounds good, see you at 5"). Questions and exclamations keep their marks, and an ellipsis, a last word
/// with a dot of its own ("5 p.m.") and a list keep theirs.
public enum ChatStyle {
    /// `text` without the full stop that ends it; nil when nothing would change.
    public static func withoutFinalFullStop(_ text: String) -> String? {
        guard text.hasSuffix("."), !text.hasSuffix(".."), !text.unicodeScalars.contains("\n") else { return nil }
        let body = String(text.dropLast())
        let lastWord = body.split(separator: " ").last.map(String.init) ?? ""
        return lastWord.isEmpty || lastWord.contains(".") ? nil : body
    }
}
