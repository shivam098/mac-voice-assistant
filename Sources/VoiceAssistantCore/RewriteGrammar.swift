import Foundation
import ThumbFreeCore

/// What asks the AI brain to rewrite the selected text (the Mac's addition, with `InteractionController.rewrite`):
/// "make this more formal", "make it shorter", "fix the grammar", "rewrite this as an email", "translate it into
/// Hindi", "summarise this", "turn this into a bullet list", "say it more politely". The whole phrase must be the
/// instruction, short, about "this", "it", "that" or the text, so ordinary dictation and conversation aren't taken for
/// one ("make it clear to the team that…", "put it in the fridge", "fix it", "make that two"). It's given to the brain
/// as said (normalized).
public enum RewriteGrammar {
    /// The instruction ("make this more formal"); nil when the phrase isn't one.
    public static func instruction(_ transcript: String) -> String? {
        match(TranscriptText.normalize(TranscriptText.clean(transcript)))
    }

    /// `instruction` for text already normalized (`TranscriptText.normalize`), as voice commands are matched.
    static func match(_ normalized: String) -> String? {
        var words = normalized.split(separator: " ").map(String.init)
        dropPadding(&words)
        guard words.count >= 2, words.count <= maxWords, matches(words) else { return nil }
        return words.joined(separator: " ")
    }

    /// The longest instruction, in words: longer speech is dictation.
    static let maxWords = 16

    private static func matches(_ words: [String]) -> Bool {
        let verb = words[0]
        if verb == "make", let after = object(words, 1) {
            return makesOver(Array(words[after...]))
        }

        if rewriteVerbs.contains(verb) {
            return object(words, 1) != nil || (words.count > 2 && rewriteLinks.contains(words[1]))
        }

        if fixVerbs.contains(verb) {
            let next = ["the", "my", "any", "all"].contains(words[1]) ? 2 : 1
            if next < words.count && mistakes.contains(words[next]) {
                return fixesOnly(Array(words[(next + 1)...]))
            }
        }

        if editVerbs.contains(verb) && object(words, 1) != nil {
            return true
        }

        if particleVerbs.contains(verb), let after = object(words, 1), after < words.count {
            return ["up", "down", "out"].contains(words[after])
        }

        if verb == "translate" {
            let at = object(words, 1) ?? 1
            return at + 1 < words.count && ["to", "into", "in"].contains(words[at])
        }

        if turnVerbs.contains(verb), let after = object(words, 1) {
            return after + 1 < words.count && ["into", "to", "in"].contains(words[after])
        }

        if sayVerbs.contains(verb), let after = object(words, 1), after < words.count {
            return sayHow.contains(words[after])
        }

        return false
    }

    /// After "fix the grammar": nothing, more mistakes ("and spelling"), or what to fix them in ("in this"); never a
    /// sentence going on ("of the names in the list").
    private static func fixesOnly(_ rest: [String]) -> Bool {
        guard let first = rest.first else { return true }
        if first == "and" {
            return rest.dropFirst().allSatisfy { mistakes.contains($0) || $0 == "the" } && rest.count > 1
        }

        return ["in", "of"].contains(first) && object(rest, 1) == rest.count
    }

    /// After "make this": how it should become ("more formal", "shorter", "sound friendlier", "a bullet list",
    /// "into a tweet"), briefly, not something to happen ("make this happen", "make it work") or a sentence going on
    /// ("make it clear to the team that the deadline is Friday").
    private static func makesOver(_ rest: [String]) -> Bool {
        guard let first = rest.first, rest.count <= 6, !rest.contains("that") else { return false }
        if makeWords.contains(first) {
            return true
        }

        if first == "a" || first == "an" {
            return rest.dropFirst().contains { makeNouns.contains($0) }
        }

        // A comparative: "friendlier", "punchier", "snappier".
        return first.count >= 5 && first.hasSuffix("er") && !notComparatives.contains(first)
    }

    /// The index just past "this", "it", "the selected text" … at `at`; nil when there's none there.
    private static func object(_ words: [String], _ at: Int) -> Int? {
        for phrase in objects {
            let end = at + phrase.count
            if end <= words.count && Array(words[at..<end]) == phrase {
                return end
            }
        }

        return nil
    }

    /// "please …", "can you …", "… for me", "… please".
    private static func dropPadding(_ words: inout [String]) {
        var changed = true
        while changed && !words.isEmpty {
            changed = false
            for prefix in [["please"], ["can", "you"], ["could", "you"], ["would", "you"], ["will", "you"], ["jarvis"]]
            where words.starts(with: prefix) {
                words.removeFirst(prefix.count)
                changed = true
            }

            for suffix in [["please"], ["for", "me"]]
            where words.count > suffix.count && words.suffix(suffix.count).elementsEqual(suffix) {
                words.removeLast(suffix.count)
                changed = true
            }
        }
    }

    /// What's rewritten, longest first.
    private static let objects: [[String]] = [
        ["the", "selected", "text"], ["what", "i", "selected"], ["this", "text"], ["that", "text"], ["the", "text"],
        ["my", "text"], ["the", "selection"], ["this", "paragraph"], ["the", "paragraph"], ["this", "sentence"],
        ["the", "sentence"], ["this", "email"], ["the", "email"], ["my", "email"], ["this", "message"],
        ["the", "message"], ["my", "message"], ["this", "reply"], ["the", "reply"], ["this", "note"], ["the", "note"],
        ["this"], ["it"], ["that"], ["these"],
    ].sorted { $0.count > $1.count }

    private static let rewriteVerbs: Set = ["rewrite", "rephrase", "reword", "redo", "rework", "paraphrase", "redraft"]

    /// What may follow a rewrite verb instead of "this": "rewrite as a formal email", "rephrase more politely".
    private static let rewriteLinks: Set = ["as", "in", "to", "into", "so", "for", "more", "less", "with", "without"]

    /// Only with the mistakes they fix: "fix the grammar", never "fix it".
    private static let fixVerbs: Set = ["fix", "correct", "check"]

    private static let mistakes: Set = [
        "grammar", "spelling", "spellings", "punctuation", "typos", "typo", "mistakes", "errors", "wording",
        "capitalisation", "capitalization", "tense", "tone",
    ]

    private static let editVerbs: Set = [
        "proofread", "polish", "improve", "shorten", "summarise", "summarize", "simplify", "expand",
        "condense", "lengthen", "tighten", "clarify", "formalise", "formalize", "soften", "reformat", "restructure",
        "rewrite", "rephrase", "reword", "paraphrase", "bulletize", "bulletise", "proof",
    ]

    /// Verbs with a particle after the text: "clean this up", "tone it down", "sum it up".
    private static let particleVerbs: Set = [
        "clean", "tidy", "tighten", "spruce", "punch", "tone", "sum", "jazz", "smooth", "dumb", "water", "beef",
    ]

    /// "change this to …" is the edit grammar's ("change Monday to Tuesday").
    private static let turnVerbs: Set = ["turn", "convert", "transform"]

    private static let sayVerbs: Set = ["say", "write", "phrase", "word"]

    /// "say it more politely", "write this more simply": how, not where ("put it in the fridge").
    private static let sayHow: Set = [
        "more", "less", "differently", "better", "politely", "formally", "nicely", "professionally", "simply",
        "clearly", "briefly", "shorter", "kindly", "gently", "casually", "concisely",
    ]

    private static let makeWords: Set = [
        "more", "less", "sound", "read", "into", "shorter", "longer", "clearer", "simpler", "friendlier", "politer",
        "nicer", "warmer", "stronger", "better", "crisper", "tighter", "punchier", "smoother", "cleaner", "neater",
        "kinder", "softer", "firmer", "bolder", "formal", "informal", "casual", "professional", "polite", "concise",
        "brief", "friendly", "clear", "simple", "short", "readable", "persuasive", "confident", "positive", "neutral",
        "grammatical", "correct", "proper", "plain", "bullet", "bullets", "bulleted", "numbered", "lowercase",
        "uppercase", "funny", "diplomatic", "assertive", "enthusiastic", "empathetic", "gentle", "direct", "succinct",
        "detailed", "fluent", "natural",
    ]

    /// "make this a bullet list", "make it an email".
    private static let makeNouns: Set = [
        "list", "bullet", "bulleted", "numbered", "email", "tweet", "summary", "paragraph", "table", "haiku", "poem",
        "reply", "message", "letter", "story", "title", "headline", "sentence", "question", "point", "points", "post",
        "oneliner", "liner", "slogan", "outline",
    ]

    /// Words ending in "er" that aren't how text should become.
    private static let notComparatives: Set = [
        "after", "under", "over", "never", "ever", "other", "either", "neither", "rather", "whether", "together",
        "remember", "order", "number", "matter", "answer", "paper", "water", "later", "proper", "member", "computer",
        "customer", "manager", "partner", "letter", "cover", "power", "offer", "folder", "user", "server", "player",
        "register", "enter", "filter", "render", "wonder", "consider", "deliver", "discover", "gather", "transfer",
    ]
}
