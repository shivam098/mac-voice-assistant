import Foundation

/// The board's smart lists, as the sidebar shows them.
public enum BoardSmartList: String, CaseIterable, Sendable {
    case inbox
    case today
    case upcoming
    case anytime
    case someday
    case ideas
    case done
}

/// Narrows a list: to some kinds, to pinned notes, to notes with or without a due time. The default lets all through.
public struct BoardFilter: Hashable, Sendable {
    public var kinds: Set<BoardKind>?
    public var pinnedOnly: Bool
    public var hasDue: Bool?

    public init(kinds: Set<BoardKind>? = nil, pinnedOnly: Bool = false, hasDue: Bool? = nil) {
        self.kinds = kinds
        self.pinnedOnly = pinnedOnly
        self.hasDue = hasDue
    }

    public static let all = BoardFilter()

    public func matches(_ entry: BoardEntry) -> Bool {
        (kinds?.contains(entry.extras.kind) ?? true) && (!pinnedOnly || entry.extras.pinned)
            && (hasDue.map { $0 == (entry.item.due != nil) } ?? true)
    }
}

/// Upcoming's notes for one day.
public struct BoardDayGroup: Hashable, Sendable {
    public var day: BoardDay
    public var entries: [BoardEntry]
}

/// Today in its two sections.
public struct BoardTodaySections: Hashable, Sendable {
    public var mustDo: [BoardEntry]
    public var rest: [BoardEntry]
}

/// Where a search found its words.
public enum BoardSearchField: String, CaseIterable, Sendable {
    case title
    case notes
    case transcript
}

public struct BoardSearchHit: Hashable, Sendable {
    public var entry: BoardEntry
    /// The fields that hold at least one of the words searched for.
    public var matched: Set<BoardSearchField>
}

/// How many notes each smart list shows (Upcoming counts notes, not days).
public struct BoardCounts: Hashable, Sendable {
    public var inbox: Int
    public var today: Int
    public var overdue: Int
    /// Of Today's, the reminders that came due while Jarvis wasn't running (`BoardViews.missed`).
    public var missed: Int
    public var upcoming: Int
    public var anytime: Int
    public var someday: Int
    public var ideas: Int
    public var done: Int
}

/// The smart lists, worked out from a snapshot of the board (`BoardStore.views()`): pure, so the UI, the daily brief
/// and the tests read the same thing. Days are `timeZone`'s; `now` decides what's overdue and what's today.
///
/// - Inbox: open notes in the Inbox stage, newest first.
/// - Today: open, not archived, and due by the end of today (overdue included), or put on Today on or before today
///   (unfinished ones carry over). Must-do first, then overdue, then by due time.
/// - Upcoming: open, not archived, due after today (or put on Today for a later day), by day.
/// - Anytime / Someday: open notes in that stage with no due time (one with a due time is in Today or Upcoming).
/// - Ideas & Brainstorms: open ideas and brainstorms that have been triaged (not in the Inbox, not archived).
/// - Done & Archive: done or archived, most recently closed first.
/// - Missed: open reminders whose card came late, because they came due while Jarvis wasn't running or the Mac was
///   asleep (`BoardExtras.missed`), earliest first; they're overdue, so Today shows them too.
///
/// Pinned notes come first within each list (and within Today's sections and each Upcoming day).
public struct BoardViews: Sendable {
    public let entries: [BoardEntry]
    public let now: Date
    public let timeZone: TimeZone

    /// Today, on `timeZone`'s calendar.
    public let day: BoardDay

    private let endOfToday: Date

    public init(_ entries: [BoardEntry], now: Date, timeZone: TimeZone) {
        self.entries = entries
        self.now = now
        self.timeZone = timeZone
        day = BoardDay(now, in: timeZone)
        endOfToday = day.next(in: timeZone).start(in: timeZone)
    }

    public func list(_ list: BoardSmartList, _ filter: BoardFilter = .all) -> [BoardEntry] {
        switch list {
        case .inbox: return inbox(filter)
        case .today: return today(filter)
        case .upcoming: return upcoming(filter).flatMap(\.entries)
        case .anytime: return anytime(filter)
        case .someday: return someday(filter)
        case .ideas: return ideas(filter)
        case .done: return done(filter)
        }
    }

    public func inbox(_ filter: BoardFilter = .all) -> [BoardEntry] {
        sorted(open(filter).filter { $0.extras.stage == .inbox }) { a, b in
            a.item.created != b.item.created ? a.item.created > b.item.created : nil
        }
    }

    public func today(_ filter: BoardFilter = .all) -> [BoardEntry] {
        let sections = todaySections(filter)
        return sections.mustDo + sections.rest
    }

    public func todaySections(_ filter: BoardFilter = .all) -> BoardTodaySections {
        let shown = sorted(open(filter).filter(isToday)) { a, b in
            let x = isOverdue(a), y = isOverdue(b)
            if x != y {
                return x
            }

            return Self.byDue(a, b)
        }

        return BoardTodaySections(
            mustDo: shown.filter(isMustDo), rest: shown.filter { !isMustDo($0) })
    }

    public func upcoming(_ filter: BoardFilter = .all) -> [BoardDayGroup] {
        var byDay: [BoardDay: [BoardEntry]] = [:]
        for entry in open(filter) where !isToday(entry) {
            if let due = entry.item.due, due >= endOfToday {
                byDay[BoardDay(due, in: timeZone), default: []].append(entry)
            } else if entry.extras.stage == .today, let start = entry.extras.todayDate, start > day {
                byDay[start, default: []].append(entry)
            }
        }

        return byDay.keys.sorted().map { day in
            BoardDayGroup(day: day, entries: sorted(byDay[day] ?? [], Self.byDue))
        }
    }

    public func anytime(_ filter: BoardFilter = .all) -> [BoardEntry] {
        sorted(open(filter).filter { $0.extras.stage == .anytime && $0.item.due == nil }) { _, _ in nil }
    }

    public func someday(_ filter: BoardFilter = .all) -> [BoardEntry] {
        sorted(open(filter).filter { $0.extras.stage == .someday && $0.item.due == nil }) { _, _ in nil }
    }

    public func ideas(_ filter: BoardFilter = .all) -> [BoardEntry] {
        sorted(open(filter).filter { $0.extras.kind != .task && $0.extras.stage != .inbox }) { _, _ in nil }
    }

    public func done(_ filter: BoardFilter = .all) -> [BoardEntry] {
        sorted(entries.filter { $0.isClosed && filter.matches($0) }) { a, b in
            switch (a.extras.closedAt, b.extras.closedAt) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.item.created != b.item.created ? a.item.created > b.item.created : nil
            }
        }
    }

    /// Notes (done and archived ones too) whose title, notes or transcript hold every word of `query` (each in any of
    /// them), ignoring case and accents. Open notes first, then pinned, then those found in the title, newest first.
    public func search(_ query: String, _ filter: BoardFilter = .all) -> [BoardSearchHit] {
        let words = Self.fold(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if words.isEmpty {
            return []
        }

        var hits: [(offset: Int, hit: BoardSearchHit)] = []
        for (offset, entry) in entries.enumerated() where filter.matches(entry) {
            let fields: [(BoardSearchField, String)] = [
                (.title, Self.fold(entry.item.text)), (.notes, Self.fold(entry.extras.notes ?? "")),
                (.transcript, Self.fold(entry.extras.transcript ?? "")),
            ]
            guard words.allSatisfy({ word in fields.contains { $0.1.contains(word) } }) else { continue }
            let matched = Set(fields.filter { field in words.contains { field.1.contains($0) } }.map(\.0))
            hits.append((offset, BoardSearchHit(entry: entry, matched: matched)))
        }

        return hits.sorted { a, b in
            let x = a.hit, y = b.hit
            if x.entry.isClosed != y.entry.isClosed {
                return !x.entry.isClosed
            }

            if x.entry.extras.pinned != y.entry.extras.pinned {
                return x.entry.extras.pinned
            }

            let xTitle = x.matched.contains(.title), yTitle = y.matched.contains(.title)
            if xTitle != yTitle {
                return xTitle
            }

            if x.entry.item.created != y.entry.item.created {
                return x.entry.item.created > y.entry.item.created
            }

            return a.offset < b.offset
        }.map(\.hit)
    }

    public var counts: BoardCounts {
        BoardCounts(
            inbox: inbox().count, today: today().count, overdue: today().filter(isOverdue).count,
            missed: missed().count,
            upcoming: upcoming().reduce(0) { $0 + $1.entries.count }, anytime: anytime().count,
            someday: someday().count, ideas: ideas().count, done: done().count)
    }

    /// Open reminders that came due while Jarvis wasn't running (or the Mac was asleep), earliest first: Today says
    /// they were missed.
    public func missed(_ filter: BoardFilter = .all) -> [BoardEntry] {
        sorted(open(filter).filter(isMissed), Self.byDue)
    }

    /// Open, and its reminder came due while Jarvis wasn't running or the Mac was asleep ("missed while Jarvis was
    /// closed"). Snoozing or correcting it clears that.
    public func isMissed(_ entry: BoardEntry) -> Bool {
        entry.extras.missed && !entry.isClosed && entry.item.due != nil
    }

    /// Open, with a due time that has passed.
    public func isOverdue(_ entry: BoardEntry) -> Bool {
        guard let due = entry.item.due else { return false }
        return due < now && !entry.isClosed
    }

    /// Shown in Today.
    public func isToday(_ entry: BoardEntry) -> Bool {
        guard !entry.isClosed else { return false }
        if let due = entry.item.due, due < endOfToday {
            return true
        }

        return entry.extras.stage == .today && (entry.extras.todayDate.map { $0 <= day } ?? true)
    }

    private func isMustDo(_ entry: BoardEntry) -> Bool { entry.extras.stage == .today && entry.extras.mustDo }

    private func open(_ filter: BoardFilter) -> [BoardEntry] {
        entries.filter { !$0.isClosed && filter.matches($0) }
    }

    /// Pinned first, then by `first` (nil when it doesn't decide), then by position on the board (lowest first),
    /// newest first, and board.json's order.
    private func sorted(
        _ shown: [BoardEntry], _ first: (BoardEntry, BoardEntry) -> Bool?
    ) -> [BoardEntry] {
        Array(shown.enumerated()).sorted { a, b in
            let x = a.element, y = b.element
            if x.extras.pinned != y.extras.pinned {
                return x.extras.pinned
            }

            if let decided = first(x, y) {
                return decided
            }

            if x.item.order != y.item.order {
                return x.item.order < y.item.order
            }

            if x.item.created != y.item.created {
                return x.item.created > y.item.created
            }

            return a.offset < b.offset
        }.map(\.element)
    }

    /// Earliest due time first; notes without one after.
    private static func byDue(_ a: BoardEntry, _ b: BoardEntry) -> Bool? {
        switch (a.item.due, b.item.due) {
        case let (x?, y?) where x != y: return x < y
        case (_?, nil): return true
        case (nil, _?): return false
        default: return nil
        }
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}
