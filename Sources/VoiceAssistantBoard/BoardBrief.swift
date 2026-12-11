import Foundation

/// Today's daily brief (the Idea Board revamp, phase 4): what the day holds, from the board alone. `text` is the
/// template, 2 to 4 short sentences that are good by themselves: what's overdue, the must-dos, what's due later today,
/// what else is on Today, and the Inbox. The local brain may phrase the same facts more warmly (`BoardAI.briefPrompt`),
/// but the template is what's shown and said whenever it isn't loaded, and what "Hey Jarvis, what's on today" says.
public struct BoardBrief: Hashable, Sendable {
    /// A note the brief names: its title and due time.
    public struct Note: Hashable, Sendable {
        public var title: String
        public var due: Date?

        public init(title: String, due: Date? = nil) {
            self.title = title
            self.due = due
        }
    }

    /// The day it's about.
    public var day: BoardDay
    /// Open notes whose due time has passed, earliest first.
    public var overdue: [Note]
    /// Today's must-dos that aren't overdue.
    public var mustDo: [Note]
    /// Due later today (not must-dos), earliest first.
    public var dueToday: [Note]
    /// Everything else on Today.
    public var planned: [Note]
    /// Notes waiting in the Inbox.
    public var inbox: Int
    /// The next note due after today, when Today is empty.
    public var next: Note?

    public init(
        day: BoardDay, overdue: [Note] = [], mustDo: [Note] = [], dueToday: [Note] = [], planned: [Note] = [],
        inbox: Int = 0, next: Note? = nil
    ) {
        self.day = day
        self.overdue = overdue
        self.mustDo = mustDo
        self.dueToday = dueToday
        self.planned = planned
        self.inbox = inbox
        self.next = next
    }

    /// The brief of the board as `views` sees it now.
    public init(_ views: BoardViews) {
        let today = views.todaySections()
        let note = { (entry: BoardEntry) in Note(title: entry.item.text, due: entry.item.due) }
        let overdue = (today.mustDo + today.rest).filter(views.isOverdue).sorted {
            ($0.item.due ?? .distantPast) < ($1.item.due ?? .distantPast)
        }

        let late = Set(overdue.map(\.id))
        let rest = today.rest.filter { !late.contains($0.id) }
        self.init(
            day: views.day, overdue: overdue.map(note), mustDo: today.mustDo.filter { !late.contains($0.id) }.map(note),
            dueToday: rest.filter { $0.item.due != nil }.map(note),
            planned: rest.filter { $0.item.due == nil }.map(note),
            inbox: views.inbox().count, next: views.upcoming().first?.entries.first.map(note))
    }

    /// Nothing on Today at all.
    public var isClear: Bool { overdue.isEmpty && mustDo.isEmpty && dueToday.isEmpty && planned.isEmpty }

    /// The brief as the template writes it: at most 4 sentences, at least 2. Times on `timeZone`'s wall clock
    /// ("6:30 PM"); titles quoted, long ones cut ("Fill in the passport form for…").
    public func text(timeZone: TimeZone) -> String {
        sentences(timeZone: timeZone).joined(separator: " ")
    }

    /// The template's sentences, in order.
    public func sentences(timeZone: TimeZone) -> [String] {
        var said: [String] = []
        if let first = overdue.first {
            said.append(
                overdue.count == 1
                    ? "\(Self.quote(first.title)) is overdue."
                    : "\(overdue.count) things are overdue, starting with \(Self.quote(first.title)).")
        }

        if !mustDo.isEmpty {
            switch mustDo.count {
            case 1: said.append("Your must-do is \(Self.quote(mustDo[0].title)).")
            case 2: said.append("Your must-dos are \(Self.quote(mustDo[0].title)) and \(Self.quote(mustDo[1].title)).")
            default: said.append("You have \(mustDo.count) must-dos, starting with \(Self.quote(mustDo[0].title)).")
            }
        }

        if let first = dueToday.first {
            let at = first.due.map { " at " + Self.time($0, timeZone) } ?? ""
            let more = overdue.isEmpty && mustDo.isEmpty ? "" : " more"
            switch dueToday.count {
            case 1:
                said.append("\(Self.quote(first.title)) is due\(at).")
            case 2:
                let second = dueToday[1]
                let then = second.due.map { " at " + Self.time($0, timeZone) } ?? ""
                said.append(
                    "2\(more) are due today: \(Self.quote(first.title))\(at) and \(Self.quote(second.title))\(then).")
            default:
                said.append("\(dueToday.count)\(more) are due today, the next \(Self.quote(first.title))\(at).")
            }
        }

        if !planned.isEmpty {
            let other = said.isEmpty ? "" : " other"
            if planned.count == 1 {
                said.append(
                    said.isEmpty
                        ? "Today you planned \(Self.quote(planned[0].title))."
                        : "1\(other) note is on Today: \(Self.quote(planned[0].title)).")
            } else {
                said.append(
                    said.isEmpty
                        ? "Today you planned \(planned.count) things, starting with \(Self.quote(planned[0].title))."
                        : "\(planned.count)\(other) notes are on Today.")
            }
        }

        if said.isEmpty {
            said.append("Nothing is planned for today.")
            if let next {
                let when = next.due.map { " on " + Self.day($0, timeZone) } ?? ""
                said.append("Next up is \(Self.quote(next.title))\(when).")
            }
        }

        // The Inbox, when there's something in it, on a clear day, or for a second sentence; at most 4 in all, so
        // the other notes on Today give way first.
        if inbox > 0 {
            if said.count >= 4 {
                said.remove(at: said.count - 1)
            }

            said.append(inbox == 1 ? "Your Inbox has 1 note to sort." : "Your Inbox has \(inbox) notes to sort.")
        } else if said.count < 2 || isClear {
            said.append("Your Inbox is clear.")
        }

        return Array(said.prefix(4))
    }

    /// The facts the brain is given to phrase, one per line, each as the template would say it.
    public func facts(timeZone: TimeZone) -> [String] {
        var lines: [String] = []
        for note in overdue {
            let was = note.due.map { ", was due " + Self.day($0, timeZone) + " " + Self.time($0, timeZone) } ?? ""
            lines.append("Overdue: \(Self.quote(note.title))" + was)
        }

        for note in mustDo {
            lines.append("Must-do today: \(Self.quote(note.title))")
        }

        for note in dueToday {
            let at = note.due.map { " at " + Self.time($0, timeZone) } ?? ""
            lines.append("Due today: \(Self.quote(note.title))" + at)
        }

        for note in planned {
            lines.append("On today's list: \(Self.quote(note.title))")
        }

        if isClear, let next {
            let on = next.due.map { " on " + Self.day($0, timeZone) } ?? ""
            lines.append("Nothing planned today. Next up: \(Self.quote(next.title))" + on)
        } else if isClear {
            lines.append("Nothing planned today.")
        }

        lines.append(inbox == 0 ? "Inbox: empty" : "Inbox: \(inbox) note\(inbox == 1 ? "" : "s") to sort")
        return lines
    }

    /// A title in curly quotes, cut at a word to about 40 characters.
    static func quote(_ title: String) -> String {
        let flat = title.split(whereSeparator: { $0.isNewline }).joined(separator: " ")
        guard flat.count > 40 else { return "“\(flat)”" }
        var cut = String(flat.prefix(40))
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > 20 {
            cut = String(cut[..<space])
        }

        return "“\(cut.trimmingCharacters(in: .whitespaces))…”"
    }

    /// "6:30 PM".
    public static func time(_ date: Date, _ timeZone: TimeZone) -> String {
        format(date, "h:mm a", timeZone)
    }

    /// "Mon 30 Nov".
    public static func day(_ date: Date, _ timeZone: TimeZone) -> String {
        format(date, "EEE d MMM", timeZone)
    }

    private static func format(_ date: Date, _ pattern: String, _ timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}
