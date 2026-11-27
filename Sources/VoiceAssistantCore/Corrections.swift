import ThumbFreeCore

/// Learning from corrections: a word Jarvis typed that's then changed in place into another spelling of it
/// ("kubernetis" → "Kubernetes", "github" → "GitHub") may join "Words I use often", once Jarvis has asked.
public enum Corrections {
    /// The word of `typed` that the text before the cursor `now` has in another spelling. `before`, the text before the
    /// cursor when it was typed, must still be there, and `typed` must follow it word for word but one: that one
    /// written differently, close enough to be a correction rather than another word (at most one change in three
    /// letters, or only its case), and like a word list's entry: a name, a brand or jargon, with a capital or a digit,
    /// or at least 6 letters long (not "to" → "too"). Grammar isn't a spelling: a capital given to a sentence's first
    /// word ("the" → "The" after a full stop) or an ending added or dropped ("meeting" → "meetings") doesn't count.
    /// Punctuation around the words doesn't count either. Nil when none, or more than one, changed.
    public static func find(typed: String, before: String, now: String) -> (from: String, to: String)? {
        let before = Insertion.normalizeLineEnds(before) ?? ""
        let now = Insertion.normalizeLineEnds(now) ?? ""
        guard now.unicodeScalars.starts(with: before.unicodeScalars) else { return nil }

        let rest = String(String.UnicodeScalarView(now.unicodeScalars.dropFirst(before.unicodeScalars.count)))
        let said = words(typed).map(\.word)
        let tokens = words(rest)
        let kept = tokens.map(\.word)
        guard !said.isEmpty, kept.count >= said.count else { return nil }

        let changed = said.indices.filter { !DotNet.ordinalEquals(said[$0], kept[$0]) }
        guard changed.count == 1 else { return nil }

        let index = changed[0]
        let from = said[index]
        let to = kept[index]
        let opening = tokens[index].previous ?? before
        let trimmed = DotNet.trimEnd(opening, [" ", "\t"])
        let startsSentence = trimmed.unicodeScalars.last.map { ".!?:\n".unicodeScalars.contains($0) } ?? true
        if startsSentence && DotNet.ordinalEquals(from, DotNet.lowerInvariant(from))
            && DotNet.ordinalEquals(to, DotNet.upperFirst(from)) {
            return nil
        }

        if differsByEnding(DotNet.lowerInvariant(from), DotNet.lowerInvariant(to)) {
            return nil
        }

        let distance = editDistance(DotNet.lowerInvariant(from), DotNet.lowerInvariant(to))
        let named = to.unicodeScalars.contains { $0.properties.isUppercase || DotNet.isDigit($0) } || to.count >= 6
        guard to.count >= 3, named, to.unicodeScalars.contains(where: DotNet.isLetter),
              distance <= max(1, to.count / 3) else { return nil }
        return (from, to)
    }

    /// The words without the punctuation around them ("(kubernetis," → "kubernetis"), each with what's written just
    /// before it: a line break, a word, or punctuation on its own such as a full stop typed by hand; nil for the first
    /// when there's nothing between.
    static func words(_ text: String) -> [(word: String, previous: String?)] {
        var found: [(word: String, previous: String?)] = []
        var previous: String?
        var piece = ""
        var gap = ""
        func take() {
            let word = DotNet.trim(piece, punctuation)
            if !word.isEmpty {
                found.append((word, gap.contains("\n") ? "\n" : previous))
            }

            previous = piece
            piece = ""
            gap = ""
        }

        for character in text {
            if character.isWhitespace {
                if !piece.isEmpty {
                    take()
                }

                gap.append(character)
            } else {
                piece.append(character)
            }
        }

        if !piece.isEmpty {
            take()
        }

        return found
    }

    /// One is the other with an ending: s, es, ed, d or ing.
    static func differsByEnding(_ a: String, _ b: String) -> Bool {
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        guard long.hasPrefix(short) else { return false }
        return ["s", "es", "ed", "d", "ing"].contains(String(long.dropFirst(short.count)))
    }

    private static let punctuation = Set(".,;:!?\"'()[]{}“”‘’«»…".unicodeScalars)

    /// Levenshtein distance, by characters.
    static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }

            previous = current
        }

        return previous[b.count]
    }
}
