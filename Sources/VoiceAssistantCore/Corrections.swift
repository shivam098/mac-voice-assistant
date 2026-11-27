import ThumbFreeCore

/// Learning from corrections: a word Jarvis typed that's then changed in place into another spelling of it
/// ("kubernetis" → "Kubernetes", "github" → "GitHub") may join "Words I use often", once Jarvis has asked.
public enum Corrections {
    /// The word of `typed` that the text before the cursor `now` has in another spelling. `before`, the text before the
    /// cursor when it was typed, must still be there, and `typed` must follow it word for word but one: that one
    /// written differently, close enough to be a correction rather than another word (at most one change in three
    /// letters, or only its case), and like a word list's entry: a name, a brand or jargon, with a capital or a digit,
    /// or at least 6 letters long (not "to" → "too"). Punctuation around the words doesn't count. Nil when none, or
    /// more than one, changed.
    public static func find(typed: String, before: String, now: String) -> (from: String, to: String)? {
        let before = Insertion.normalizeLineEnds(before) ?? ""
        let now = Insertion.normalizeLineEnds(now) ?? ""
        guard now.unicodeScalars.starts(with: before.unicodeScalars) else { return nil }

        let rest = String(String.UnicodeScalarView(now.unicodeScalars.dropFirst(before.unicodeScalars.count)))
        let said = words(typed)
        let kept = words(rest)
        guard !said.isEmpty, kept.count >= said.count else { return nil }

        let changed = said.indices.filter { !DotNet.ordinalEquals(said[$0], kept[$0]) }
        guard changed.count == 1 else { return nil }

        let from = said[changed[0]]
        let to = kept[changed[0]]
        let distance = editDistance(DotNet.lowerInvariant(from), DotNet.lowerInvariant(to))
        let named = to.unicodeScalars.contains { $0.properties.isUppercase || DotNet.isDigit($0) } || to.count >= 6
        guard to.count >= 3, named, to.unicodeScalars.contains(where: DotNet.isLetter),
              distance <= max(1, to.count / 3) else { return nil }
        return (from, to)
    }

    /// The words, without the punctuation around them ("(kubernetis," → "kubernetis").
    static func words(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace }).map { DotNet.trim(String($0), punctuation) }
            .filter { !$0.isEmpty }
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
