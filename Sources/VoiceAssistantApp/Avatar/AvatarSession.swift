import Foundation

/// What a live avatar session is doing, for the notch and the menu bar: shown wherever you are, not only in the window.
public struct AvatarSessionStatus: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case starting
        /// Conversation mode: anything said is answered.
        case listening
        /// Conversation mode ended after a quiet spell: only "Hey Jarvis …" is answered.
        case waitingForWake
        case thinking
        case acting
        case speaking
    }

    public var phase: Phase
    /// The words heard (thinking), the action (acting) or the reply's start (speaking).
    public var detail: String?
    /// Who's answering: "Local brain" or "Copilot CLI".
    public var source: String?
    /// The microphone's level while listening, the voice's while speaking: 0 to 1.
    public var level: Double

    public init(phase: Phase, detail: String? = nil, source: String? = nil, level: Double = 0) {
        self.phase = phase
        self.detail = detail
        self.source = source
        self.level = level
    }

    /// "Listening", "Say “Hey Jarvis” to talk", "Thinking · Copilot CLI", "Opening VS Code", "Speaking".
    public var label: String {
        switch phase {
        case .starting: return "Starting live session…"
        case .listening: return "Listening"
        case .waitingForWake: return "Say “Hey Jarvis” to talk"
        case .thinking: return source.map { "Thinking · \($0)" } ?? "Thinking"
        case .acting: return "Working on it"
        case .speaking: return "Speaking"
        }
    }

    /// The same status with `level` rounded, so a level that barely moved isn't a change.
    func rounded() -> AvatarSessionStatus {
        var copy = self
        copy.level = (level * 20).rounded() / 20
        return copy
    }
}

/// What the local live session takes as something said to it.
public enum AvatarSpeech {
    /// How long after the last exchange anything said is answered without "Hey Jarvis".
    public static let conversationWindow: TimeInterval = 30

    private static let fillers: Set<String> = [
        "um", "umm", "uh", "uhh", "hmm", "hm", "mm", "mmm", "mhm", "ah", "oh", "er", "erm", "huh", "you", "the", "and",
    ]

    private static let wakePhrases = [
        "hey jarvis", "hi jarvis", "hello jarvis", "ok jarvis", "okay jarvis", "a jarvis", "hey jervis", "hey javis",
        "jarvis",
    ]

    /// `text` without the speech model's sound labels ("[BLANK_AUDIO]", "(music)", "*sighs*"); nil when nothing worth
    /// answering is left: no words, or only a filler such as "Uh…" or "Um.".
    public static func meaningful(_ text: String) -> String? {
        var cleaned = text
        for pattern in [#"\[[^\]]*\]"#, #"\([^)]*\)"#, #"\*[^*]*\*"#] {
            cleaned = cleaned.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }

        cleaned = cleaned.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let words = normalized(cleaned)
        guard !words.isEmpty, !fillers.contains(words) else { return nil }
        return cleaned
    }

    /// The words said after a wake phrase at the start ("Hey Jarvis, open Notes" → "open Notes"; "" for the wake
    /// phrase alone); nil when `text` doesn't start with one.
    public static func afterWakePhrase(_ text: String) -> String? {
        for phrase in wakePhrases {
            if let rest = remainder(of: text, after: phrase) {
                return rest
            }
        }

        return nil
    }

    /// The rest of `text` after `phrase`'s words at its start, whatever the case and the punctuation between them
    /// ("Hey, Jarvis, open Notes." after "hey jarvis" → "open Notes"); nil when it doesn't start with them.
    static func remainder(of text: String, after phrase: String) -> String? {
        func inWord(_ character: Character) -> Bool { character.isLetter || character.isNumber || character == "'" }
        var index = text.startIndex
        for word in phrase.split(separator: " ") {
            while index < text.endIndex, !inWord(text[index]) {
                index = text.index(after: index)
            }

            let start = index
            while index < text.endIndex, inWord(text[index]) {
                index = text.index(after: index)
            }

            guard text[start..<index].lowercased() == word else { return nil }
        }

        let edges = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        return String(text[index...]).trimmingCharacters(in: edges)
    }

    private static let actionVerbs: Set<String> = [
        "open", "launch", "close", "quit", "minimize", "minimise", "maximize", "maximise", "hide", "show", "go", "move",
        "click", "press", "tap", "type", "switch", "scroll", "play", "pause", "resume", "stop", "mute", "unmute",
        "search", "find", "select", "copy", "paste", "cut", "delete", "send", "reply", "take", "capture", "navigate",
        "create", "make", "add", "start", "turn", "save", "print", "zoom", "enter", "exit", "full", "fullscreen",
        "bring", "put", "drag", "rename", "empty", "refresh", "reload", "back", "forward", "new", "next", "previous",
        "set", "change", "increase", "decrease", "raise", "lower", "volume", "skip", "focus", "write", "compose",
        "download", "upload", "share", "sort", "arrange", "restart", "lock",
    ]

    /// `command` (a request with its politeness taken off: `AvatarToolBridge.command(from:)`) starts with something
    /// to do on the Mac ("minimize the App Store", "go to Downloads"), so Jarvis plans it rather than chatting.
    public static func looksLikeAction(_ command: String) -> Bool {
        guard let first = normalized(command).split(separator: " ").first else { return false }
        return actionVerbs.contains(String(first))
    }

    /// Lowercase words separated by single spaces, without punctuation.
    static func normalized(_ text: String) -> String {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
