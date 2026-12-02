import Foundation

/// What's said about a note just captured: take it back, or (a reminder) move its time.
public enum BoardFollowUp: Hashable, Sendable {
    /// "Undo that", "scratch that", "delete it": remove the note just captured.
    case undo
    /// "No, 6 pm", "make it Friday", "change it to tomorrow at 9": the reminder's corrected time.
    case reschedule(Date)
    /// A corrected day or part of a day whose time has passed ("make it this evening" at 7 pm, `passed`): the
    /// reminder goes on Today with no time, rather than popping up at once.
    case todayNoTime(passed: Date)
    /// A corrected clock time that has passed ("no, make it 9 am today" at noon): refused, the reminder stays.
    case passed(Date)
}

/// The follow-ups to a capture (the Idea Board revamp's "Reminders you can trust"): an undo within
/// `BoardStore.undoWindow`, and a correction of the reminder just set within `BoardStore.correctionWindow`. The host
/// decides whether a capture is recent enough; this only reads the words.
extension BoardGrammar {
    /// What `spoken` asks of the note just captured, or nil when it isn't about it. A correction needs `due` (the
    /// reminder's time now): without one only an undo is understood.
    public static func followUp(
        _ spoken: String, due: Date?, now: Date, timeZone: TimeZone = .autoupdatingCurrent
    ) -> BoardFollowUp? {
        if isUndo(spoken) {
            return .undo
        }

        guard let due else { return nil }
        return correction(spoken, from: due, now: now, timeZone: timeZone)
    }

    /// What a correction of a reminder due at `due` does (`correctedDue`), now: moves it to a time to come; or, when
    /// the corrected time has already passed, puts it on Today with no time if no clock time was said ("make it this
    /// evening", "make it today") or refuses it if one was ("today at 9 am"). Nil when `spoken` isn't a correction.
    public static func correction(
        _ spoken: String, from due: Date, now: Date, timeZone: TimeZone = .autoupdatingCurrent
    ) -> BoardFollowUp? {
        guard let corrected = correctedDue(spoken, from: due, now: now, timeZone: timeZone) else { return nil }
        if corrected > now {
            return .reschedule(corrected)
        }

        return hasClockTime(spoken) ? .passed(corrected) : .todayNoTime(passed: corrected)
    }

    /// "Undo", "undo that", "no, scratch that", "delete it", "remove the last note", "take that back".
    public static func isUndo(_ spoken: String) -> Bool {
        undo.isMatch(DotNet.replace(DotNet.trim(spoken), "\u{2019}", with: "'"))
    }

    /// The reminder's new time when `spoken` corrects it: it starts "no" / "actually" / "sorry" or "make it" /
    /// "change it to" / "move it to", and the rest is only a time (`ReminderTime`). What isn't said is kept: "no, 6 pm"
    /// keeps the day (and "at 6" stays in the evening when the reminder was); "make it Friday" keeps the time of day.
    /// A day and a time, or "in 20 minutes", is used as said. A time of day that has passed is the next day's. The
    /// result isn't compared with `now` otherwise ("make it this evening" at 7 pm is 6 pm today): `correction` does.
    public static func correctedDue(
        _ spoken: String, from due: Date, now: Date, timeZone: TimeZone = .autoupdatingCurrent
    ) -> Date? {
        let text = DotNet.replace(DotNet.trim(spoken), "\u{2019}", with: "'")
        guard let m = correction.match(text), m["lead"] != nil || m["verb"] != nil,
              var when = m["when"].map({ DotNet.trim($0, [" ", ",", ".", "!", ":", ";"]) }), !when.isEmpty
        else { return nil }

        if bareHour.isMatch(when) {
            when = "at " + when // "no, 6" is "at 6"
        }

        guard let saidDue = timeOnly(when, now: now, timeZone: timeZone) else { return nil }
        if relative.isMatch(when) {
            return saidDue
        }

        let hasDay = dayWords.isMatch(when), hasTime = timeWords.isMatch(when)
        if hasDay == hasTime {
            // Both said (or neither recognised, which ReminderTime then decided): as said.
            return saidDue
        }

        let calendar = BoardDay.calendar(timeZone)
        let original = calendar.dateComponents([.hour, .minute], from: due)
        if hasDay {
            // "Make it Friday": that day, at the reminder's time.
            let day = BoardDay(saidDue, in: timeZone)
            return calendar.date(from: DateComponents(
                year: day.year, month: day.month, day: day.day, hour: original.hour, minute: original.minute))
        }

        // "No, 6 pm": the reminder's day at that time.
        let dayStart = BoardDay(due, in: timeZone).start(in: timeZone)
        let time = ReminderTime.parse(when, now: dayStart, timeZone: timeZone).due ?? saidDue
        var parts = calendar.dateComponents([.hour, .minute], from: time)
        if let hour = parts.hour, (1...11).contains(hour), (original.hour ?? 0) >= 12, !meridiem.isMatch(when) {
            parts.hour = hour + 12 // "at 6" for a 5 pm reminder is 6 pm
        }

        let day = BoardDay(due, in: timeZone)
        guard var result = calendar.date(from: DateComponents(
            year: day.year, month: day.month, day: day.day, hour: parts.hour, minute: parts.minute))
        else { return nil }
        if result <= now {
            result = calendar.date(byAdding: .day, value: 1, to: result) ?? result
        }

        return result
    }

    /// The time `text` says when it says only a time ("tomorrow 5 pm", "Friday", "in 20 minutes", "at 6", a bare
    /// "6"), as `ReminderTime` reads it; nil for anything else. Quick Entry's "When?" field reads it the same way.
    public static func timeOnly(_ text: String, now: Date, timeZone: TimeZone = .autoupdatingCurrent) -> Date? {
        var when = DotNet.trim(DotNet.replace(text, "\u{2019}", with: "'"), [" ", ",", ".", "!", ":", ";"])
        if bareHour.isMatch(when) {
            when = "at " + when
        }

        let said = ReminderTime.parse(when, now: now, timeZone: timeZone)
        // What may be left once the time is taken out: nothing, or a joining word ("for Friday").
        let rest = DotNet.trim(said.task, [" ", ",", ".", "!"])
        guard let due = said.due, rest.isEmpty || joiningWord.isMatch(rest) else { return nil }
        return due
    }

    /// Whether `text` names a time on the clock ("5 pm", "at 9", "17:30", "noon"), not just a day or a part of one
    /// ("today", "this evening"): a reminder whose time has passed is only kept as said when the time was explicit.
    public static func hasClockTime(_ text: String) -> Bool {
        clockTime.isMatch(DotNet.replace(text, "\u{2019}", with: "'"))
    }

    // MARK: Patterns

    private static let wordStart = DotNetRegex.wordStart, wordEnd = DotNetRegex.wordEnd

    private static let undo = DotNetRegex(
        lead + #"(?:(?:no|oops|oh\s+no|wait|sorry)[\s,.!]+)*"#
            + #"(?:undo(?:\s+(?:that|it|this|the\s+last\s+(?:one|capture|note|reminder)|last\s+capture))?"#
            + #"|(?:scratch|delete|remove|cancel|forget)\s+(?:that|it|this|the\s+last\s+(?:one|capture|note|reminder))"#
            + #"|take\s+(?:that|it)\s+back)[\s.!]*$"#,
        ignoreCase: true)

    private static let correction = DotNetRegex(
        lead + #"(?<lead>(?:(?:no|nope|actually|sorry|oops|wait|i\s+mean|i\s+meant)[\s,.!:;\-–—]+)+)?"#
            + #"(?<verb>(?:make|change|move|set|switch|push|put|update)\s+(?:it|that|this|the\s+(?:reminder|time))"#
            + #"(?:\s+(?:to|for|at|on|till|until))?\s+)?"#
            + #"(?<when>[^\n]+?)(?:[\s,]+(?:instead|then|please))?[\s.!]*$"#,
        ignoreCase: true)

    private static let bareHour = DotNetRegex(#"^[0-9]{1,2}(?:[.:][0-9]{2})?$"#)

    private static let joiningWord = DotNetRegex(#"^(?:to|for|on|at|it)$"#, ignoreCase: true)

    private static let relative = DotNetRegex(
        wordStart + #"(?:(?:in|after)\s+half\s+an?\s+hour|(?:in|after)\s+[^\n]*?"#
            + #"(?:minutes?|mins?|hours?|hrs?|days?|weeks?))"# + wordEnd,
        ignoreCase: true)

    // "This morning / afternoon / evening" name today as well as a time of day, as ReminderTime reads them.
    private static let dayWords = DotNetRegex(
        wordStart + #"(?:today|tomorrow|tonight|this\s+(?:morning|afternoon|evening)|monday|tuesday|wednesday"#
            + #"|thursday|friday|saturday|sunday)"# + wordEnd,
        ignoreCase: true)

    private static let clockTime = DotNetRegex(
        wordStart + #"(?:[0-9]{1,2}(?:[.:][0-9]{2})?\s*(?:am|pm|a\.\s?m|p\.\s?m)|at\s+[0-9]{1,2}|[0-9]{1,2}:[0-9]{2}"#
            + #"|noon|midnight)"# + wordEnd,
        ignoreCase: true)

    private static let timeWords = DotNetRegex(
        wordStart + #"(?:[0-9]{1,2}(?:[.:][0-9]{2})?\s*(?:am|pm|a\.\s?m|p\.\s?m)|at\s+[0-9]{1,2}|[0-9]{1,2}:[0-9]{2}"#
            + #"|noon|midnight|morning|afternoon|evening|night|tonight)"# + wordEnd,
        ignoreCase: true)

    private static let meridiem = DotNetRegex(
        wordStart + #"(?:am|pm|a\.\s?m|p\.\s?m|noon|midnight|morning|afternoon|evening|night|tonight)"# + wordEnd,
        ignoreCase: true)
}
