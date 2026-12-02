import Foundation

/// What a note is, whichever list Windows keeps it in: Ideas → idea, Brainstorm → brainstorm, Todo and Reminders →
/// task.
public enum BoardKind: String, CaseIterable, Sendable {
    case idea
    case brainstorm
    case task

    public init(_ list: BoardList) {
        switch list {
        case .ideas: self = .idea
        case .brainstorm: self = .brainstorm
        case .todo, .reminders: self = .task
        }
    }

    /// The board.json list a note of this kind goes in, so the Windows app and "show my ideas" still find it: a task
    /// with a due time is a reminder; one already on Todo or Reminders keeps its list otherwise.
    public func list(current: BoardList, due: Date?) -> BoardList {
        switch self {
        case .idea: return .ideas
        case .brainstorm: return .brainstorm
        case .task:
            if due != nil {
                return .reminders
            }

            return current == .reminders || current == .todo ? current : .todo
        }
    }
}

/// Where a note is in the Inbox → Today / Anytime / Someday flow. Done is the note's own `done` flag, not a stage: a
/// done note keeps the stage it had.
public enum BoardStage: String, CaseIterable, Sendable {
    /// Captured but not looked at yet (dictation with no text box, "note down …", anything without a list named).
    case inbox
    /// On today's plan since `todayDate`; stays there, day after day, until it's done or moved.
    case today
    /// Triaged and open, with no particular day.
    case anytime
    /// Maybe later.
    case someday
    /// Put away without being done.
    case archived
}

/// How a note came in.
public enum BoardSource: String, CaseIterable, Sendable {
    /// A spoken command ("Hey Jarvis, remind me …").
    case voice
    /// Push-to-talk dictation that went to the board (it named a list, or there was no text box).
    case dictation
    /// Typed on the board.
    case typed
    /// The quick-capture panel.
    case quickEntry
}

/// A local calendar day ("2026-12-03"), as Today and Upcoming count days: on the wall clock of a time zone.
public struct BoardDay: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let year: Int
    public let month: Int
    public let day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    /// The day `date` falls on in `timeZone`.
    public init(_ date: Date, in timeZone: TimeZone) {
        let parts = Self.calendar(timeZone).dateComponents([.year, .month, .day], from: date)
        self.init(year: parts.year ?? 1, month: parts.month ?? 1, day: parts.day ?? 1)
    }

    /// "yyyy-MM-dd"; nil for anything else.
    public init?(_ text: String) {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1...12).contains(month), (1...31).contains(day)
        else { return nil }

        self.init(year: year, month: month, day: day)
    }

    /// "yyyy-MM-dd".
    public var description: String {
        func two(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
        return "\(String(repeating: "0", count: max(0, 4 - String(year).count)))\(year)-\(two(month))-\(two(day))"
    }

    /// Midnight at the start of this day in `timeZone` (or the first moment after it, where the clocks skip midnight).
    public func start(in timeZone: TimeZone) -> Date {
        Self.calendar(timeZone).date(from: DateComponents(year: year, month: month, day: day))
            ?? Date(timeIntervalSince1970: 0)
    }

    /// The day after.
    public func next(in timeZone: TimeZone) -> BoardDay {
        let calendar = Self.calendar(timeZone)
        let noon = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))
            ?? start(in: timeZone)
        return BoardDay(calendar.date(byAdding: .day, value: 1, to: noon) ?? noon, in: timeZone)
    }

    public static func < (a: BoardDay, b: BoardDay) -> Bool {
        (a.year, a.month, a.day) < (b.year, b.month, b.day)
    }

    static func calendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }
}

/// What the local brain suggests for a note, waiting for the owner to accept or reject it (it's never applied
/// silently). Every part is optional: only what's set is changed on accept.
public struct BoardSuggestion: Hashable, Sendable {
    public var title: String?
    public var kind: BoardKind?
    public var stage: BoardStage?
    public var due: Date?
    /// One note that's really several: their titles. Accepting splits it.
    public var split: [String]
    /// The id of a note this one repeats. Accepting archives this one.
    public var duplicateOf: String?
    /// Text to add to the note's notes (a brainstorm's summary).
    public var notes: String?
    /// The owner said no: kept so the same note isn't suggested for again.
    public var rejected: Bool

    public init(
        title: String? = nil, kind: BoardKind? = nil, stage: BoardStage? = nil, due: Date? = nil, split: [String] = [],
        duplicateOf: String? = nil, notes: String? = nil, rejected: Bool = false
    ) {
        self.title = title
        self.kind = kind
        self.stage = stage
        self.due = due
        self.split = split
        self.duplicateOf = duplicateOf
        self.notes = notes
        self.rejected = rejected
    }
}

/// Everything the Mac keeps about a note beyond what board.json holds (which must stay as the Windows app writes it).
/// Saved in board-extras.json next to board.json, by the note's id.
public struct BoardExtras: Hashable, Sendable {
    /// Always the kind of the note's list (`BoardKind(list)`): the store keeps them in step.
    public var kind: BoardKind
    public var stage: BoardStage
    /// The day the note was put on Today (set while `stage` is `.today`). Today shows it from that day on.
    public var todayDate: BoardDay?
    /// In Today's must-do section.
    public var mustDo: Bool
    public var pinned: Bool
    /// The long-form body.
    public var notes: String?
    /// The words as heard, when it was captured by voice or dictation.
    public var transcript: String?
    public var source: BoardSource?
    public var suggestion: BoardSuggestion?
    /// When it was done or archived (for the Done list's order and the weekly review); nil while open.
    public var closedAt: Date?
    /// Its reminder came due while Jarvis wasn't running (or the Mac was asleep), so its card came late: Today says
    /// so. Cleared when its due time changes.
    public var missed: Bool

    public init(
        kind: BoardKind, stage: BoardStage = .anytime, todayDate: BoardDay? = nil, mustDo: Bool = false,
        pinned: Bool = false, notes: String? = nil, transcript: String? = nil, source: BoardSource? = nil,
        suggestion: BoardSuggestion? = nil, closedAt: Date? = nil, missed: Bool = false
    ) {
        self.kind = kind
        self.stage = stage
        self.todayDate = todayDate
        self.mustDo = mustDo
        self.pinned = pinned
        self.notes = notes
        self.transcript = transcript
        self.source = source
        self.suggestion = suggestion
        self.closedAt = closedAt
        self.missed = missed
    }

    /// The extras of a note that has none: its kind from its list, in `stage`.
    public static func derived(for item: BoardItem, stage: BoardStage) -> BoardExtras {
        BoardExtras(kind: BoardKind(item.list), stage: stage)
    }
}

/// A note with its extras: what the smart lists and the board UI show.
public struct BoardEntry: Hashable, Sendable, Identifiable {
    public var item: BoardItem
    public var extras: BoardExtras

    public init(_ item: BoardItem, _ extras: BoardExtras) {
        self.item = item
        self.extras = extras
    }

    /// A derived entry for a note without extras, in `stage`.
    public init(_ item: BoardItem, stage: BoardStage = .anytime) {
        self.init(item, BoardExtras.derived(for: item, stage: stage))
    }

    public var id: String { item.id }

    /// Done or archived.
    public var isClosed: Bool { item.done || extras.stage == .archived }
}

/// How a capture is filed: in the Inbox, or (when the words named a list or a reminder time) already triaged.
public struct BoardCapture: Hashable, Sendable {
    public var stage: BoardStage
    public var source: BoardSource?
    public var transcript: String?
    public var notes: String?

    public init(
        stage: BoardStage = .inbox, source: BoardSource? = nil, transcript: String? = nil, notes: String? = nil
    ) {
        self.stage = stage
        self.source = source
        self.transcript = transcript
        self.notes = notes
    }
}

/// board-extras.json: `{ "version": 1, "items": { "<id>": { … } } }`, indented, keys sorted, so a diff stays readable.
/// Unset values are left out; times are ISO 8601 with their offset. A value this version doesn't know (a stage added
/// later) is read as missing, so the note gets a derived one, rather than making the file unreadable.
enum BoardExtrasFile {
    struct Unreadable: Error {}

    static func read(_ data: Data, localZone: TimeZone) throws -> [String: BoardExtras] {
        guard BoardFile.isStrictJSON([UInt8](data)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw Unreadable() }

        guard let items = root["items"] as? [String: Any] else {
            if root["items"] == nil || root["items"] is NSNull {
                return [:]
            }

            throw Unreadable()
        }

        var extras: [String: BoardExtras] = [:]
        for (id, value) in items {
            guard let fields = value as? [String: Any] else { continue }
            extras[id] = Self.extras(fields, localZone)
        }

        return extras
    }

    /// The kind read here is a placeholder: the store always sets it from the note's list.
    private static func extras(_ f: [String: Any], _ zone: TimeZone) -> BoardExtras {
        BoardExtras(
            kind: (f["kind"] as? String).flatMap(BoardKind.init(rawValue:)) ?? .idea,
            stage: (f["stage"] as? String).flatMap(BoardStage.init(rawValue:)) ?? .anytime,
            todayDate: (f["todayDate"] as? String).flatMap(BoardDay.init),
            mustDo: bool(f["mustDo"]),
            pinned: bool(f["pinned"]),
            notes: f["notes"] as? String,
            transcript: f["transcript"] as? String,
            source: (f["source"] as? String).flatMap(BoardSource.init(rawValue:)),
            suggestion: (f["suggestion"] as? [String: Any]).map { suggestion($0, zone) },
            closedAt: time(f["closedAt"], zone),
            missed: bool(f["missed"]))
    }

    private static func suggestion(_ f: [String: Any], _ zone: TimeZone) -> BoardSuggestion {
        BoardSuggestion(
            title: f["title"] as? String,
            kind: (f["kind"] as? String).flatMap(BoardKind.init(rawValue:)),
            stage: (f["stage"] as? String).flatMap(BoardStage.init(rawValue:)),
            due: time(f["due"], zone),
            split: (f["split"] as? [Any])?.compactMap { $0 as? String } ?? [],
            duplicateOf: f["duplicateOf"] as? String,
            notes: f["notes"] as? String,
            rejected: bool(f["rejected"]))
    }

    // JSONSerialization reads true/false as NSNumber, which `as? Bool` would also accept from 0 and 1.
    private static func bool(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    private static func time(_ value: Any?, _ zone: TimeZone) -> Date? {
        (value as? String).flatMap { DateTimeOffset(iso: $0, localZone: zone)?.date }
    }

    static func write(_ extras: [String: BoardExtras], zone: TimeZone) -> Data {
        var items: [String: Any] = [:]
        for (id, extra) in extras {
            var f: [String: Any] = ["kind": extra.kind.rawValue, "stage": extra.stage.rawValue]
            f["todayDate"] = extra.todayDate?.description
            if extra.mustDo {
                f["mustDo"] = true
            }

            if extra.pinned {
                f["pinned"] = true
            }

            f["notes"] = extra.notes
            f["transcript"] = extra.transcript
            f["source"] = extra.source?.rawValue
            f["closedAt"] = extra.closedAt.map { DateTimeOffset($0, in: zone).iso }
            if extra.missed {
                f["missed"] = true
            }

            if let s = extra.suggestion {
                var g: [String: Any] = [:]
                g["title"] = s.title
                g["kind"] = s.kind?.rawValue
                g["stage"] = s.stage?.rawValue
                g["due"] = s.due.map { DateTimeOffset($0, in: zone).iso }
                if !s.split.isEmpty {
                    g["split"] = s.split
                }

                g["duplicateOf"] = s.duplicateOf
                g["notes"] = s.notes
                if s.rejected {
                    g["rejected"] = true
                }

                f["suggestion"] = g
            }

            items[id] = f
        }

        let root: [String: Any] = ["version": 1, "items": items]
        // Only strings, numbers, booleans, arrays and dictionaries: this can't fail.
        return (try? JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    /// Where the first run of the revamped board keeps a copy of board.json: board-backup-2026-12-03.json, next to it.
    static func backupPath(for boardPath: String, on day: BoardDay) -> String {
        let folder = (boardPath as NSString).deletingLastPathComponent
        return (folder as NSString).appendingPathComponent("board-backup-\(day).json")
    }
}
