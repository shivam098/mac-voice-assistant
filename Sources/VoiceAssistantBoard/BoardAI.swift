import Foundation

/// What the board asks the local AI brain, and how its replies are read (the Idea Board revamp, phase 4). The brain
/// only ever suggests: a reply becomes a `BoardSuggestion` the owner accepts or rejects, a summary to accept, or the
/// daily brief's wording. Replies are read defensively, since a small model on this Mac writes them: anything that
/// isn't what was asked for, or names a value the board doesn't know, is left out, and a reply with nothing usable
/// gives nil. Pure: the app sends the prompts (`BrainModel.converse`) and keeps the results.
public enum BoardAI {
    /// A request for the brain: its instructions, the request, and how long the reply may be.
    public struct Prompt: Hashable, Sendable {
        public var system: String
        public var user: String
        public var maxTokens: Int
    }

    /// The most open notes the suggestion prompt lists for duplicates.
    public static let duplicateCandidates = 30
    /// The longest title or split part kept.
    public static let maxTitle = 120
    /// The most parts a split may have.
    public static let maxParts = 6
    /// The longest summary kept.
    public static let maxSummary = 1200

    // MARK: Suggestions for a captured note

    /// What to ask about `entry`, just captured in the Inbox: what it is, when, a tidier title, whether it's several
    /// things, and whether it repeats one of `others` (the board's other open notes; the newest are listed, numbered,
    /// and `candidates` gives the ids by number, 1 first).
    public static func suggestionPrompt(
        for entry: BoardEntry, among others: [BoardEntry], now: Date, timeZone: TimeZone
    ) -> (prompt: Prompt, candidates: [String]) {
        let listed = others.filter { $0.id != entry.id && !$0.isClosed }
            .sorted { $0.item.created > $1.item.created }
            .prefix(duplicateCandidates)
        let system = """
            You sort notes for a personal to-do and idea board. Reply with one JSON object and nothing else.
            Keys, all optional; leave out any you aren't sure of:
            "title": a short, clear title (only if the note's own words are unclear or too long),
            "kind": "task", "idea" or "brainstorm",
            "stage": "today", "anytime" or "someday",
            "due": when it's due, as said ("tomorrow 5 pm", "Friday 9 am"), only if the note names a time,
            "split": a list of 2 to 6 short titles, only if the note is clearly several separate tasks,
            "duplicateOf": the number of an existing note that says the same thing.
            Reply {} when the note is fine as it is.
            """
        var user = "Today is \(BoardBrief.day(now, timeZone)), \(BoardBrief.time(now, timeZone)).\n"
        user += "New note: \(oneLine(entry.item.text, 300))\n"
        if let notes = entry.extras.notes {
            user += "Its notes: \(oneLine(notes, 300))\n"
        }

        if !listed.isEmpty {
            user += "Existing notes:\n"
            for (index, other) in listed.enumerated() {
                user += "\(index + 1). \(oneLine(other.item.text, 100))\n"
            }
        }

        return (Prompt(system: system, user: user, maxTokens: 200), listed.map(\.id))
    }

    /// The brain's reply to `suggestionPrompt`, as a suggestion for `entry`; nil when it suggests nothing usable.
    /// Read from the first JSON object in the reply (a model may wrap it in a code fence or a sentence): a title is
    /// kept when it's one line, at most `maxTitle` characters and not the note's own; a kind or stage only when it's
    /// one the board has (the stage Today, Anytime or Someday); a due time when it reads as a time to come within a
    /// year, and only for a task; a split of 2 to `maxParts` distinct parts (then no title, as the first part is
    /// it); a duplicate only when it's the number (or id) of one of `candidates` (then nothing else, as accepting it
    /// archives the note). A suggestion that would change nothing is nil.
    public static func parseSuggestion(
        _ reply: String, for entry: BoardEntry, candidates: [String], now: Date, timeZone: TimeZone
    ) -> BoardSuggestion? {
        guard let object = jsonObject(in: reply) else { return nil }
        if let original = duplicate(object["duplicateOf"], candidates), original != entry.id {
            return BoardSuggestion(duplicateOf: original)
        }

        var suggestion = BoardSuggestion()
        suggestion.kind = (object["kind"] as? String).flatMap(kind)
        suggestion.stage = (object["stage"] as? String).flatMap(stage)
        suggestion.split = parts(object["split"])
        if suggestion.split.isEmpty, let title = title(object["title"]),
           fold(title) != fold(entry.item.text) {
            suggestion.title = title
        }

        if (suggestion.kind ?? entry.extras.kind) == .task, let due = due(object["due"], now: now, timeZone: timeZone),
           due != entry.item.due {
            suggestion.due = due
        }

        // An Inbox note's kind is still a guess: naming it files the note, in Anytime unless a stage is named, as the
        // triage bar's Task, Idea and Brainstorm do. Otherwise only what changes the note is kept.
        let files = suggestion.kind != nil || suggestion.due != nil
        if entry.extras.stage == .inbox && suggestion.stage == nil && files {
            suggestion.stage = .anytime
        }

        if suggestion.stage == entry.extras.stage {
            suggestion.stage = nil
        }

        if suggestion.kind == entry.extras.kind && entry.extras.stage != .inbox {
            suggestion.kind = nil
        }

        let changes = suggestion.title != nil || suggestion.kind != nil || suggestion.stage != nil
            || suggestion.due != nil || !suggestion.split.isEmpty
        return changes ? suggestion : nil
    }

    // MARK: Brainstorm summaries

    /// What to ask for a summary of `entries`: one brainstorm (its title, notes and what was said), or the Ideas &
    /// Brainstorms list (each title, with its notes cut short).
    public static func summaryPrompt(for entries: [BoardEntry]) -> Prompt {
        let system = """
            You summarize notes from a personal idea board. Write plain text, no headings or JSON: one or two \
            sentences on the main thread, then up to 5 short lines starting with "- " for the key points or next \
            steps. Use only what the notes say.
            """
        var user: String
        if entries.count == 1, let entry = entries.first {
            user = "Brainstorm: \(oneLine(entry.item.text, 300))\n"
            if let notes = entry.extras.notes {
                user += "Notes:\n\(String(notes.prefix(2000)))\n"
            }

            if let said = entry.extras.transcript, fold(said) != fold(entry.item.text) {
                user += "As said: \(oneLine(said, 1000))\n"
            }
        } else {
            user = "Ideas and brainstorms:\n"
            for entry in entries.prefix(40) {
                user += "- \(oneLine(entry.item.text, 150))"
                if let notes = entry.extras.notes {
                    user += " (\(oneLine(notes, 150)))"
                }

                user += "\n"
            }
        }

        return Prompt(system: system, user: user, maxTokens: 320)
    }

    /// The brain's summary, tidied: code fences, a "Summary:" label and blank lines dropped, at most `maxSummary`
    /// characters (cut at a line or sentence). Nil for nothing, or for something that isn't prose (JSON).
    public static func parseSummary(_ reply: String) -> String? {
        var text = stripFences(reply)
        text = DotNet.trim(text)
        for label in ["summary:", "**summary:**", "**summary**:"]
        where fold(String(text.prefix(label.count))) == label {
            text = DotNet.trim(String(text.dropFirst(label.count)))
        }

        let lines = text.split(whereSeparator: { $0.isNewline }).map { DotNet.trim(String($0)) }.filter { !$0.isEmpty }
        text = lines.joined(separator: "\n")
        guard !text.isEmpty, !text.hasPrefix("{"), !text.hasPrefix("[") else { return nil }
        if text.count > maxSummary {
            let cut = String(text.prefix(maxSummary))
            let end = [cut.lastIndex(of: "\n"), cut.lastIndex(of: ".")].compactMap { $0 }.max()
            text = end.map { String(cut[...$0]) }.map { DotNet.trim($0) } ?? cut + "…"
        }

        return text
    }

    // MARK: The daily brief

    /// What to ask for the daily brief's wording: the template's facts, to say in 2 to 4 warm sentences.
    public static func briefPrompt(_ brief: BoardBrief, timeZone: TimeZone) -> Prompt {
        let system = """
            You write a short morning brief for one person from their to-do board. Write 2 to 4 plain sentences \
            addressed to them ("you"), mentioning only the facts given, most urgent first. No greeting, no lists, no \
            advice, no emoji.
            """
        let noon = brief.day.start(in: timeZone).addingTimeInterval(12 * 3600)
        let user = "Facts for \(BoardBrief.day(noon, timeZone)):\n"
            + brief.facts(timeZone: timeZone).map { "- " + $0 }.joined(separator: "\n")
        return Prompt(system: system, user: user, maxTokens: 160)
    }

    /// The brain's wording of the brief, or nil when it can't be trusted: not 1 to 5 sentences of plain text of at most
    /// 500 characters, or it names a number the facts don't have (a count or a time it made up).
    public static func parseBrief(_ reply: String, _ brief: BoardBrief, timeZone: TimeZone) -> String? {
        var text = DotNet.trim(stripFences(reply))
        text = DotNet.trim(text, ["\"", "“", "”", " "])
        let flat = text.split(whereSeparator: { $0.isNewline }).map { DotNet.trim(String($0)) }.filter { !$0.isEmpty }
        text = flat.joined(separator: " ")
        guard !text.isEmpty, text.count <= 500, !text.contains("{"), !text.hasPrefix("-"), !text.hasPrefix("*")
        else { return nil }

        let sentences = text.split(whereSeparator: { ".!?".contains($0) }).filter { !DotNet.trim(String($0)).isEmpty }
        guard (1...5).contains(sentences.count) else { return nil }
        let known = numbers(brief.facts(timeZone: timeZone).joined(separator: " ") + " "
            + brief.text(timeZone: timeZone) + " \(brief.day.day) \(brief.day.year)")
        guard numbers(text).isSubset(of: known) else { return nil }
        return text
    }

    // MARK: Reading replies

    /// The first JSON object in `reply` (a model may put a sentence or a code fence around it), as a dictionary.
    static func jsonObject(in reply: String) -> [String: Any]? {
        let units = Array(reply.utf8)
        var start = units.firstIndex(of: UInt8(ascii: "{"))
        while let open = start {
            var depth = 0
            var inString = false
            var escaped = false
            var end: Int?
            for i in open..<units.count {
                let byte = units[i]
                if inString {
                    if escaped {
                        escaped = false
                    } else if byte == UInt8(ascii: "\\") {
                        escaped = true
                    } else if byte == UInt8(ascii: "\"") {
                        inString = false
                    }

                    continue
                }

                if byte == UInt8(ascii: "\"") {
                    inString = true
                } else if byte == UInt8(ascii: "{") {
                    depth += 1
                } else if byte == UInt8(ascii: "}") {
                    depth -= 1
                    if depth == 0 {
                        end = i
                        break
                    }
                }
            }

            if let end,
               let object = try? JSONSerialization.jsonObject(with: Data(units[open...end])) as? [String: Any] {
                return object
            }

            start = units[(open + 1)...].firstIndex(of: UInt8(ascii: "{"))
        }

        return nil
    }

    private static func kind(_ text: String) -> BoardKind? {
        switch fold(DotNet.trim(text)) {
        case "task", "todo", "to-do", "to do", "reminder": return .task
        case "idea": return .idea
        case "brainstorm", "brain storm": return .brainstorm
        default: return nil
        }
    }

    private static func stage(_ text: String) -> BoardStage? {
        switch fold(DotNet.trim(text)) {
        case "today": return .today
        case "anytime", "any time": return .anytime
        case "someday", "some day", "later", "maybe": return .someday
        default: return nil
        }
    }

    private static func title(_ value: Any?) -> String? {
        guard let text = value as? String, !text.contains(where: \.isNewline) else { return nil }
        let title = BoardStore.tidy(text)
        return title.isEmpty || title.count > maxTitle ? nil : title
    }

    private static func parts(_ value: Any?) -> [String] {
        guard let list = value as? [Any] else { return [] }
        var seen = Set<String>()
        var parts: [String] = []
        for case let part? in list.map(title) where seen.insert(fold(part)).inserted {
            parts.append(part)
        }

        return (2...maxParts).contains(parts.count) && parts.count == list.count ? parts : []
    }

    /// A due time as the model wrote it: ISO 8601 ("2026-12-04T17:00", with or without its offset or seconds, or a
    /// space for the T), or words ("tomorrow 5 pm"). Only a time after `now` and within a year.
    private static func due(_ value: Any?, now: Date, timeZone: TimeZone) -> Date? {
        guard let text = (value as? String).map({ DotNet.trim($0) }), !text.isEmpty else { return nil }
        let found = DateTimeOffset(iso: text.replacingOccurrences(of: " ", with: "T"), localZone: timeZone)?.date
            ?? wallClock(text, timeZone)
            ?? BoardGrammar.timeOnly(text, now: now, timeZone: timeZone)
        guard let due = found, due > now, due < now.addingTimeInterval(366 * 86_400) else { return nil }
        return due
    }

    private static func wallClock(_ text: String, _ timeZone: TimeZone) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        for pattern in ["yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss"] {
            formatter.dateFormat = pattern
            if let date = formatter.date(from: text) {
                return date
            }
        }

        return nil
    }

    private static func duplicate(_ value: Any?, _ candidates: [String]) -> String? {
        let number: Int?
        if let given = value as? NSNumber, CFGetTypeID(given) != CFBooleanGetTypeID() {
            // Read as a double and bounded first: converting a huge or fractional number isn't safe.
            let double = given.doubleValue
            let whole = double.rounded() == double && double >= 1 && double <= Double(candidates.count)
            number = whole ? Int(double) : nil
        } else if let text = (value as? String).map({ DotNet.trim($0, [" ", "#", "."]) }) {
            if candidates.contains(text) {
                return text
            }

            number = Int(text)
        } else {
            number = nil
        }

        // No range built from the count (there may be no candidates at all: the first note), and no arithmetic before
        // the number is known to be positive (Int.min - 1 traps).
        guard let number, number > 0, candidates.indices.contains(number - 1) else { return nil }
        return candidates[number - 1]
    }

    private static func stripFences(_ reply: String) -> String {
        reply.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !DotNet.trim(String($0)).hasPrefix("```") }
            .joined(separator: "\n")
    }

    /// The text on one line, cut to `limit` characters.
    private static func oneLine(_ text: String, _ limit: Int) -> String {
        let flat = text.split(whereSeparator: { $0.isNewline }).map { DotNet.trim(String($0)) }.joined(separator: " ")
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    /// The numbers in `text` ("6:30" is 6 and 30).
    private static func numbers(_ text: String) -> Set<String> {
        var found = Set<String>()
        var digits = ""
        for character in text + " " {
            if character.isASCII && character.isNumber {
                digits.append(character)
            } else if !digits.isEmpty {
                found.insert(String(Int(digits) ?? 0))
                digits = ""
            }
        }

        return found
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}
