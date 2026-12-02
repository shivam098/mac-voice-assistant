import Foundation

/// The board's lists, in the order they're shown. The raw values are the names board.json uses.
public enum BoardList: String, CaseIterable, Sendable {
    case ideas = "Ideas"
    case brainstorm = "Brainstorm"
    case todo = "Todo"
    case reminders = "Reminders"

    /// The list with C#'s enum value `number` (Ideas = 0 … Reminders = 3).
    init?(number: Int) {
        guard Self.allCases.indices.contains(number) else { return nil }
        self = Self.allCases[number]
    }
}

/// One note on the board. `due` is set for reminders.
public struct BoardItem: Hashable, Sendable {
    public var id: String
    public var list: BoardList
    public var text: String
    public var created: Date
    public var due: Date?
    public var done: Bool

    /// The reminder popup was shown (so it isn't shown again after a restart).
    public var notified: Bool

    /// Position among the open notes of its list, lowest first (set by dragging; new notes go on top).
    public var order: Double

    /// The defaults are C#'s: a new id, Ideas, no text, created at .NET's zero time, no due time, open, at 0.
    public init(
        id: String = BoardItem.newId(),
        list: BoardList = .ideas,
        text: String = "",
        created: Date = BoardItem.zeroTime,
        due: Date? = nil,
        done: Bool = false,
        notified: Bool = false,
        order: Double = 0
    ) {
        self.id = id
        self.list = list
        self.text = text
        self.created = created
        self.due = due
        self.done = done
        self.notified = notified
        self.order = order
    }

    /// A new id: 32 lower-case hex digits, as C#'s `Guid.NewGuid().ToString("N")`.
    public static func newId() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    /// .NET's `default(DateTimeOffset)`, 0001-01-01T00:00:00Z: the creation time of a note read without one.
    public static let zeroTime = Date(timeIntervalSinceReferenceDate: -63_113_904_000)
}

/// Everything the board can do, for voice commands and the UI alike (C#'s `IBoard`).
public protocol Board: AnyObject {
    var items: [BoardItem] { get }

    @discardableResult
    func add(_ list: BoardList, _ text: String, due: Date?) throws -> BoardItem

    /// Marks the best-matching open item done. Nil if nothing matches well enough.
    @discardableResult
    func completeMatching(_ spoken: String, list: BoardList?) throws -> BoardItem?

    /// Adds a captured note: to the Inbox, or already triaged when the words named where it goes, with how it came in
    /// (`BoardCapture`). A board that keeps no extras just adds it to `list`, which is what this does by default.
    @discardableResult
    func capture(_ list: BoardList, _ text: String, due: Date?, as capture: BoardCapture) throws -> BoardItem

    /// The note captured last (by voice, dictation or Quick Entry, never one typed on the board), if that was at most
    /// `window` seconds ago and it's still there: what "undo that" and "no, 6 pm" act on.
    func recentCapture(within window: TimeInterval) -> BoardRecentCapture?

    /// Removes the note captured last, with its extras, if that was at most `window` seconds ago; nil when there's
    /// none to remove. It can't be undone twice.
    @discardableResult
    func undoLastCapture(within window: TimeInterval) throws -> BoardItem?

    /// Moves the note's due time to `due` and lets it remind again (a correction: "no, 6 pm"). Nil if it's gone.
    @discardableResult
    func reschedule(_ id: String, to due: Date) throws -> BoardItem?

    /// Takes the note's due time away and puts it on Today (a correction to a time of today that has passed). Nil if
    /// it's gone.
    @discardableResult
    func moveToTodayWithoutTime(_ id: String) throws -> BoardItem?
}

/// The note captured last, and when (`Board.recentCapture`).
public struct BoardRecentCapture: Hashable, Sendable {
    public var item: BoardItem
    public var at: Date

    public init(item: BoardItem, at: Date) {
        self.item = item
        self.at = at
    }
}

extension Board {
    @discardableResult
    public func capture(_ list: BoardList, _ text: String, due: Date?, as capture: BoardCapture) throws -> BoardItem {
        try add(list, text, due: due)
    }

    /// A board that keeps no record of captures has nothing to undo or correct.
    public func recentCapture(within window: TimeInterval) -> BoardRecentCapture? { nil }

    @discardableResult
    public func undoLastCapture(within window: TimeInterval) throws -> BoardItem? { nil }

    @discardableResult
    public func reschedule(_ id: String, to due: Date) throws -> BoardItem? { nil }

    @discardableResult
    public func moveToTodayWithoutTime(_ id: String) throws -> BoardItem? { nil }

    @discardableResult
    public func add(_ list: BoardList, _ text: String) throws -> BoardItem { try add(list, text, due: nil) }

    @discardableResult
    public func completeMatching(_ spoken: String) throws -> BoardItem? { try completeMatching(spoken, list: nil) }
}

/// The board, kept in memory and saved as JSON after every change (written to a temporary file, then swapped in, so a
/// crash never leaves a half-written file). Thread-safe; change handlers run outside the lock, which is re-entrant
/// like C#'s `lock`. Saving can fail (a full disk, no permission): then the change stays in memory, the handlers aren't
/// called and the error is thrown, as in C#.
///
/// What the Mac keeps beyond board.json (each note's kind, stage, pin, notes, transcript, suggestion: `BoardExtras`)
/// goes in a second file, board-extras.json, saved the same way after board.json, so board.json stays exactly as the
/// Windows app writes it. Every note has extras: a note without (added on Windows) gets them derived, in the Inbox;
/// extras of notes no longer on the board are dropped. The operations on them are in BoardStore+Library.swift.
public final class BoardStore: Board, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let path: String?
    private let extrasPath: String?
    let clock: () -> Date
    /// The wall clock the board's days and times are on.
    public let timeZone: TimeZone
    private let log: (String) -> Void
    private var stored: [BoardItem] = []
    private var storedExtras: [String: BoardExtras] = [:]
    private var stamps: [String: BoardFile.Stamps] = [:]
    private var handlers: [() -> Void] = []

    /// The note captured last and when (`recentCapture`); cleared when it's undone.
    private var captured: (id: String, at: Date)?

    /// How long "Undo last capture" (the menu item, "undo that") is offered after a capture.
    public static let undoWindow: TimeInterval = 10

    /// How long a reminder just set can be corrected by voice ("no, 6 pm", "make it Friday").
    public static let correctionWindow: TimeInterval = 20

    /// The first run's copy of board.json, while it hasn't been made: tried again before each save.
    private var pendingBackup: (from: String, to: String)?

    /// - Parameters:
    ///   - path: The JSON file; nil keeps the board in memory only (tests).
    ///   - extrasPath: board-extras.json; nil keeps the extras in memory only. With no such file yet (the first run of
    ///     this version), board.json is copied to board-backup-<yyyy-MM-dd>.json next to it (once) and every note gets
    ///     extras derived from its list, in Anytime; an unreadable one is kept aside as board.json's is, and the extras
    ///     are derived again.
    ///   - clock: Now; the system clock by default.
    ///   - timeZone: The zone whose offset new times are written with, as C# writes the PC's local offset, and in which
    ///     a time written without an offset is read. It also names an unreadable file's copy, and decides which day
    ///     "today" is.
    ///   - log: Told what went wrong with board-extras.json or the first run's backup. Those never stop the board from
    ///     opening (the extras can be derived again from board.json): the extras stay in memory and the next change
    ///     tries to save them (and make the backup) again.
    /// - Throws: When board.json exists but can't be read, or an unreadable one can't be copied aside.
    public init(
        path: String?, extrasPath: String? = nil, clock: (() -> Date)? = nil,
        timeZone: TimeZone = .autoupdatingCurrent, log: @escaping (String) -> Void = { _ in }
    ) throws {
        self.path = path
        self.extrasPath = extrasPath
        self.clock = clock ?? { Date() }
        self.timeZone = timeZone
        self.log = log
        var boardRead = false
        var boardUnreadable = false
        if let path, Self.isFile(path) {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            do {
                let file = try BoardFile.read(data, localZone: timeZone)
                stored = file.items
                stamps = file.stamps
                boardRead = true
            } catch {
                // Keep the unreadable file for the user, start a fresh board next to it.
                try Self.keepAside(path, at: self.clock(), in: timeZone)
                boardUnreadable = true
            }
        }

        openExtras(boardRead: boardRead, boardUnreadable: boardUnreadable)
    }

    /// Reads board-extras.json, or derives the extras (the first run: after backing up board.json). Nothing here
    /// throws: a failure is logged, and the extras kept in memory are saved by the next change.
    private func openExtras(boardRead: Bool, boardUnreadable: Bool) {
        var read: [String: BoardExtras]?
        if let extrasPath, Self.isFile(extrasPath) {
            if boardUnreadable {
                // The extras belong to the notes just kept aside: keep a copy with them, as the next save drops them.
                keepExtrasAside(extrasPath, "board.json was unreadable")
            }

            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: extrasPath))
                read = try BoardExtrasFile.read(data, localZone: timeZone)
            } catch {
                log("board-extras.json couldn't be read (\(Self.describe(error))): deriving the extras again")
                if !boardUnreadable {
                    keepExtrasAside(extrasPath, "it was unreadable")
                }
            }
        }

        if let read {
            // A note with no extras came from elsewhere (the Windows app): nobody has looked at it here yet.
            storedExtras = reconciled(stored, read, missing: .inbox)
            return
        }

        storedExtras = reconciled(stored, [:], missing: .anytime)
        guard boardRead, let path, let extrasPath else { return }
        let backup = BoardExtrasFile.backupPath(for: path, on: BoardDay(clock(), in: timeZone))
        if !FileManager.default.fileExists(atPath: backup) {
            pendingBackup = (path, backup)
            backUp()
        }

        do {
            try write(BoardExtrasFile.write(storedExtras, zone: timeZone), to: extrasPath)
        } catch {
            log("board-extras.json couldn't be written (\(Self.describe(error))): the next change saves it")
        }
    }

    private func keepExtrasAside(_ extrasPath: String, _ why: String) {
        do {
            try Self.keepAside(extrasPath, at: clock(), in: timeZone)
        } catch {
            log("board-extras.json couldn't be kept aside (\(why)): \(Self.describe(error))")
        }
    }

    /// Makes the first run's copy of board.json, if it's still to be made; a failure is logged and tried again at the
    /// next change (until board.json itself changes).
    private func backUp() {
        guard let backup = pendingBackup else { return }
        do {
            if !FileManager.default.fileExists(atPath: backup.to) {
                try FileManager.default.copyItem(atPath: backup.from, toPath: backup.to)
            }

            pendingBackup = nil
        } catch {
            log("board.json couldn't be backed up (\(Self.describe(error))): trying again at the next change")
        }
    }

    private static func describe(_ error: Error) -> String {
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }

    private static func isFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    private static func keepAside(_ path: String, at date: Date, in zone: TimeZone) throws {
        let copy = BoardFile.unreadableName(path, at: date, in: zone)
        if FileManager.default.fileExists(atPath: copy) {
            try FileManager.default.removeItem(atPath: copy)
        }

        try FileManager.default.copyItem(atPath: path, toPath: copy)
    }

    /// Calls `handler` after every change, on the thread that made it and outside the lock (C#'s `Changed` event).
    public func onChange(_ handler: @escaping () -> Void) {
        locked { handlers.append(handler) }
    }

    public var items: [BoardItem] { locked { stored } }

    /// Every note with its extras, in board.json's order.
    public var entries: [BoardEntry] {
        locked { stored.map { BoardEntry($0, storedExtras[$0.id] ?? .derived(for: $0, stage: .inbox)) } }
    }

    /// Adds a note to `list`, already triaged (Anytime): the list was chosen.
    @discardableResult
    public func add(_ list: BoardList, _ text: String, due: Date?) throws -> BoardItem {
        try capture(list, text, due: due, as: BoardCapture(stage: .anytime))
    }

    @discardableResult
    public func capture(_ list: BoardList, _ text: String, due: Date?, as capture: BoardCapture) throws -> BoardItem {
        var added: BoardItem?
        try mutate { items, extras in
            // On top of the list, above anything placed by hand.
            let top = items.filter { $0.list == list && !$0.done }.map(\.order).min() ?? 0
            let item = BoardItem(list: list, text: Self.tidy(text), created: clock(), due: due, order: top - 1)
            items.append(item)
            var extra = BoardExtras.derived(for: item, stage: capture.stage == .archived ? .inbox : capture.stage)
            extra.source = capture.source
            extra.transcript = Self.nonBlank(capture.transcript)
            extra.notes = Self.nonBlank(capture.notes)
            extras[item.id] = extra
            added = item
            if let source = capture.source, source != .typed {
                captured = (item.id, clock())
            }
        }

        return added!
    }

    /// Now, on the board's clock.
    public var now: Date { clock() }

    public func recentCapture(within window: TimeInterval) -> BoardRecentCapture? {
        locked {
            guard let captured, let item = stored.first(where: { $0.id == captured.id }) else { return nil }
            let age = clock().timeIntervalSince(captured.at)
            return age >= 0 && age <= window ? BoardRecentCapture(item: item, at: captured.at) : nil
        }
    }

    @discardableResult
    public func undoLastCapture(within window: TimeInterval = BoardStore.undoWindow) throws -> BoardItem? {
        guard let recent = recentCapture(within: window) else { return nil }
        try mutate { items, _ in items.removeAll { $0.id == recent.item.id } }
        locked {
            if captured?.id == recent.item.id {
                captured = nil
            }
        }

        return recent.item
    }

    @discardableResult
    public func reschedule(_ id: String, to due: Date) throws -> BoardItem? {
        try snooze(id, until: due)
        return items.first { $0.id == id }
    }

    @discardableResult
    public func moveToTodayWithoutTime(_ id: String) throws -> BoardItem? {
        try mutate { items, extras in
            guard let index = items.firstIndex(where: { $0.id == id }) else { return }
            items[index].due = nil
            items[index].notified = false
            if extras[id]?.stage != .today {
                extras[id]?.stage = .today
                extras[id]?.todayDate = BoardDay(clock(), in: timeZone)
            }
        }

        return items.first { $0.id == id }
    }

    static func nonBlank(_ text: String?) -> String? {
        guard let text, !DotNet.trim(text).isEmpty else { return nil }
        return text
    }

    /// Puts a note in a list at a position among that list's open notes (0 = top), as when it is dragged there. A done
    /// note just changes list (done notes are shown newest first).
    public func place(_ id: String, in list: BoardList, at index: Int) throws {
        try mutate { items in Self.place(&items, id, in: list, at: index) }
    }

    static func place(_ items: inout [BoardItem], _ id: String, in list: BoardList, at index: Int) {
        guard let at = items.firstIndex(where: { $0.id == id }) else { return }
        items[at].list = list
        let item = items[at]
        if item.done {
            return
        }

        var open = arrange(items.filter { $0.list == list && !$0.done && $0.id != id }, list)
        open.insert(item, at: min(max(index, 0), open.count))
        for (position, note) in open.enumerated() {
            if let j = items.firstIndex(where: { $0.id == note.id }) {
                items[j].order = Double(position)
            }
        }
    }

    /// The order a list's open notes are shown in: by position (newest first among equals); reminders by due time
    /// first (those without one last).
    public static func arrange(_ open: some Sequence<BoardItem>, _ list: BoardList) -> [BoardItem] {
        // A stable sort, as LINQ's OrderBy: notes that tie keep their order.
        Array(open.enumerated()).sorted { a, b in
            let x = a.element, y = b.element
            if list == .reminders && x.due != y.due {
                guard let xDue = x.due else { return false }
                guard let yDue = y.due else { return true }
                return xDue < yDue
            }

            if x.order != y.order {
                return x.order < y.order
            }

            if x.created != y.created {
                return x.created > y.created
            }

            return a.offset < b.offset
        }.map { $0.element }
    }

    /// Replaces the note that has `item`'s id (with its text tidied).
    public func update(_ item: BoardItem) throws {
        try mutate { items in
            if let index = items.firstIndex(where: { $0.id == item.id }) {
                items[index] = item
                items[index].text = Self.tidy(item.text)
            }
        }
    }

    public func remove(_ id: String) throws {
        try mutate { items in items.removeAll { $0.id == id } }
    }

    public func setDone(_ id: String, _ done: Bool) throws {
        try change(id) { $0.done = done }
    }

    /// Changes only the text, so an edit can't undo a tick, move or snooze made while it was open.
    public func setText(_ id: String, _ text: String) throws {
        try change(id) { $0.text = Self.tidy(text) }
    }

    /// Moves a note to the top of another list.
    public func move(_ id: String, to list: BoardList) throws {
        try place(id, in: list, at: 0)
    }

    public func markNotified(_ id: String) throws {
        try change(id) { $0.notified = true }
    }

    /// Marks the reminder shown, and with `missed` that it came due while Jarvis wasn't running or the Mac was asleep
    /// (`BoardExtras.missed`), so Today can say so.
    public func markNotified(_ id: String, missed: Bool) throws {
        try mutate { items, extras in
            guard let index = items.firstIndex(where: { $0.id == id }) else { return }
            items[index].notified = true
            if missed {
                extras[id]?.missed = true
            }
        }
    }

    /// Moves a reminder's due time (snooze) and lets it notify again.
    public func snooze(_ id: String, by interval: TimeInterval) throws {
        try change(id) { item in
            item.due = clock().addingTimeInterval(interval)
            item.notified = false
        }
    }

    /// Reminders whose time has come and that haven't been shown.
    public func dueReminders() -> [BoardItem] {
        items.filter { item in
            guard let due = item.due else { return false }
            return due <= clock() && !item.done && !item.notified
        }
    }

    @discardableResult
    public func completeMatching(_ spoken: String, list: BoardList?) throws -> BoardItem? {
        let match = BoardGrammar.bestMatch(items.filter { !$0.done && (list == nil || $0.list == list) }, spoken)
        if let match {
            try setDone(match.id, true)
        }

        return match
    }

    private static let tidySpaces: Set<Unicode.Scalar> = [" ", "\t", "\r", "\n"]

    /// Notes are short: no stray spaces, a capital first letter, no full stop at the end.
    public static func tidy(_ text: String) -> String {
        let words = text.unicodeScalars.split(whereSeparator: { tidySpaces.contains($0) })
        var tidied = DotNet.trim(words.map { String(String.UnicodeScalarView($0)) }.joined(separator: " "))
        tidied = DotNet.trim(DotNet.trimEnd(tidied, [".", ",", ";", ":"]))
        // C# capitalises the first UTF-16 code unit, so a letter beyond U+FFFF (a surrogate pair) stays as it is.
        guard let first = tidied.unicodeScalars.first, first.value <= 0xFFFF else { return tidied }
        var scalars = String.UnicodeScalarView()
        scalars.append(DotNet.toUpperInvariant(first))
        scalars.append(contentsOf: tidied.unicodeScalars.dropFirst())
        return String(scalars)
    }

    private func change(_ id: String, _ edit: (inout BoardItem) -> Void) throws {
        try mutate { items in
            if let index = items.firstIndex(where: { $0.id == id }) {
                edit(&items[index])
            }
        }
    }

    private func mutate(_ change: (inout [BoardItem]) -> Void) throws {
        try mutate { items, _ in change(&items) }
    }

    /// Changes the notes and their extras and saves them, under the lock; then tells the handlers. The change is made
    /// on copies, so code it runs under the lock (the clock) may read the board meanwhile, as in C#. Afterwards every
    /// note has extras that fit it (`reconciled`), and a note just done or reopened has its `closedAt` set or cleared.
    /// `extrasOnly`: board.json is written only if a note changed (a pin or a stage doesn't touch it).
    func mutate(extrasOnly: Bool = false, _ change: (inout [BoardItem], inout [String: BoardExtras]) -> Void) throws {
        let notify = try locked { () throws -> [() -> Void] in
            var notes = stored
            var extras = storedExtras
            change(&notes, &extras)
            let before = Dictionary(stored.map { ($0.id, $0.done) }, uniquingKeysWith: { first, _ in first })
            for note in notes where before[note.id] != note.done && extras[note.id] != nil {
                // Done just now, or a new note added done; reopened: open again unless it's archived.
                if note.done {
                    let closed = extras[note.id]?.closedAt ?? clock()
                    extras[note.id]?.closedAt = closed
                } else if extras[note.id]?.stage != .archived {
                    extras[note.id]?.closedAt = nil
                }
            }

            let dues = Dictionary(stored.map { ($0.id, $0.due) }, uniquingKeysWith: { first, _ in first })
            for note in notes where extras[note.id]?.missed == true {
                // Snoozed or corrected: it hasn't been missed at its new time.
                if let before = dues[note.id], before != note.due {
                    extras[note.id]?.missed = false
                }
            }

            extras = reconciled(notes, extras, missing: .anytime)
            let boardChanged = notes != stored
            backUp()
            if boardChanged, pendingBackup != nil {
                // The backup is of board.json as it was before this version: once it changes, there's none to make.
                log("board.json changes before it could be backed up: no backup")
                pendingBackup = nil
            }

            stored = notes
            storedExtras = extras
            if boardChanged || !extrasOnly {
                try save()
            }

            try saveExtras()
            return handlers
        }

        for handler in notify {
            handler()
        }
    }

    /// The extras for exactly the notes in `items`: missing ones derived in `missing`, the kind always that of the
    /// note's list, and Today's day and must-do only while the note is on Today.
    private func reconciled(
        _ items: [BoardItem], _ extras: [String: BoardExtras], missing: BoardStage
    ) -> [String: BoardExtras] {
        var kept: [String: BoardExtras] = [:]
        for item in items where kept[item.id] == nil {
            var extra = extras[item.id] ?? .derived(for: item, stage: missing)
            extra.kind = BoardKind(item.list)
            if extra.stage == .today {
                extra.todayDate = extra.todayDate ?? BoardDay(clock(), in: timeZone)
            } else {
                extra.todayDate = nil
                extra.mustDo = false
            }

            kept[item.id] = extra
        }

        return kept
    }

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func save() throws {
        guard let path else { return }
        try write(Data(BoardFile.write(stored, stamps: stamps, zone: timeZone).utf8), to: path)
    }

    private func saveExtras() throws {
        guard let extrasPath else { return }
        try write(BoardExtrasFile.write(storedExtras, zone: timeZone), to: extrasPath)
    }

    /// Writes a temporary file next to `path`, then swaps it in.
    private func write(_ data: Data, to path: String) throws {
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temp = path + ".tmp"
        try data.write(to: URL(fileURLWithPath: temp))
        guard rename(temp, path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
