import AppKit
import Combine
import SwiftUI
import ThumbFreeCore
import VoiceAssistantBoard
import VoiceAssistantCore

/// The idea board's page (the Idea Board revamp, phase 2): the smart lists in an inner sidebar (Inbox, Today, Upcoming,
/// Anytime, Someday, Ideas & Brainstorms, Done & Archive) with their counts, a search over everything that says why a
/// note matched, a filter, and the open list as rows (List) or as columns by stage or kind (Board). A row can be
/// selected, ticked, triaged from the Inbox, put on Today, pinned, archived, dragged to another column or list, and
/// opened in place to edit its title, notes, kind, due time, stage and pin. Every change goes straight to the board,
/// which saves it, and the page follows the board whoever changed it (a voice command, a reminder card's Snooze).
///
/// What the page shows is worked out here from `BoardViews`, so the tests read the same rows the views draw; the keys
/// are mapped to commands by `command(for:modifiers:field:inbox:)`, which is pure too.
@MainActor
public final class BoardModel: ObservableObject {
    /// Rows under each other, or columns side by side (⌘1 / ⌘2).
    public enum Mode: String, CaseIterable, Sendable {
        case list
        case board
    }

    /// What the board's columns are.
    public enum Grouping: String, CaseIterable, Sendable {
        case stage
        case kind
    }

    /// The Inbox's triage choices, in the order of the bar on each Inbox row, with their single keys.
    public enum Triage: String, CaseIterable, Sendable {
        case task
        case idea
        case brainstorm
        case today
        case someday
        case archive

        public var title: String {
            switch self {
            case .task: return "Task"
            case .idea: return "Idea"
            case .brainstorm: return "Brainstorm"
            case .today: return "Today"
            case .someday: return "Someday"
            case .archive: return "Archive"
            }
        }

        /// The key that does it while an Inbox row is selected (A: an Anytime task); Archive is ⌘⌫.
        public var key: Character? {
            switch self {
            case .task: return "a"
            case .idea: return "i"
            case .brainstorm: return "b"
            case .today: return "t"
            case .someday: return "s"
            case .archive: return nil
            }
        }
    }

    /// How long Snooze puts a note's due time off: the reminder cards' choices.
    public typealias Snooze = ReminderSnooze

    /// What a key does on the page.
    public enum Command: Equatable, Sendable {
        case up
        case down
        case toggleDone
        case today
        case mustDo
        case pin
        case archive
        case edit
        case close
        case search
        case add
        case showList
        case showBoard
        case triage(Triage)
    }

    /// A key, as the page reads it.
    public enum Key: Equatable, Sendable {
        case up
        case down
        case space
        case enter
        case escape
        case delete
        case character(Character)
    }

    public struct Modifiers: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let command = Modifiers(rawValue: 1)
        public static let shift = Modifiers(rawValue: 2)
        public static let option = Modifiers(rawValue: 4)
        public static let control = Modifiers(rawValue: 8)
    }

    /// The page's text boxes, for the keyboard focus. `other` is one the page doesn't know (a date's text).
    public enum Field: Hashable, Sendable {
        case search
        case add
        case title
        case notes
        case other
    }

    /// A request to put the keyboard in a box (⌘F, ⌘N, opening a note); `token` makes each one new.
    public struct FocusRequest: Equatable, Sendable {
        public let field: Field?
        public let token: Int
    }

    /// The brain's waiting suggestion for a note, as its chip says it.
    public struct Suggestion: Equatable, Sendable {
        /// "Task · Today · “Book Goa flights”".
        public let summary: String
        /// A split's parts, each of which can be accepted on its own.
        public let parts: [String]
        /// A summary to add to the note's notes, shown in full so it can be judged before it's accepted.
        public var notes: String? = nil
    }

    /// Today's daily brief as its card shows it.
    public struct BriefCard: Equatable, Sendable {
        public let text: String
        /// Under it: who wrote it and when ("Written by the AI brain · 9:05 AM").
        public let note: String
        /// The brain is wording it again.
        public var working = false
    }

    /// A note as its row (or card) shows it.
    public struct Row: Equatable, Identifiable, Sendable {
        public let id: String
        public let title: String
        public let kind: BoardKind
        public let stage: BoardStage
        public let done: Bool
        public let archived: Bool
        public let pinned: Bool
        public let mustDo: Bool
        /// On Today (its chip shows outside the Today list).
        public let onToday: Bool
        /// "Today, 5:00 PM", "Tomorrow, 9:00 AM", "Fri, 5 Dec, 9:00 AM" (just the time where the list says the day).
        public let due: String?
        public let overdue: Bool
        /// Its reminder came due while Jarvis wasn't running or the Mac was asleep, so its card came late.
        public let missed: Bool
        /// Said, not typed: by voice or dictation.
        public let fromVoice: Bool
        public let hasNotes: Bool
        /// In search results: where the note is ("Inbox", "Done").
        public let place: String?
        /// In search results, when it wasn't the title that matched: "Notes: …flights to Goa…".
        public let match: String?
        public let suggestion: Suggestion?
        /// The brain is summarizing it.
        public var summarizing = false
        /// An Inbox row: it has the triage bar.
        public let triage: Bool
        /// What VoiceOver reads.
        public let accessibility: String

        public var isTask: Bool { kind == .task }
        /// Open again by ticking or unarchiving.
        public var isClosed: Bool { done || archived }
    }

    /// A part of a list with its own heading (Today's Must do and Overdue, a day of Upcoming).
    public struct Section: Equatable, Identifiable, Sendable {
        public enum Tone: Sendable {
            case plain
            case mustDo
            case overdue
            case day
        }

        public let id: String
        public let title: String?
        public let tone: Tone
        public var rows: [Row]
    }

    /// What a board column holds, and what dropping a note on it does.
    public enum ColumnKey: Hashable, Sendable {
        case stage(BoardStage)
        case kind(BoardKind)
    }

    public struct Column: Equatable, Identifiable, Sendable {
        public let id: ColumnKey
        public let title: String
        public let rows: [Row]
    }

    /// How long a list stays lit for "show my reminders", and how long it takes to ease back (milliseconds).
    nonisolated static let glowSeconds: TimeInterval = 1.8
    nonisolated static let glowFade = 900

    @Published public private(set) var list: BoardSmartList = .inbox
    /// What's typed in the search box: while it isn't blank, the page shows what matches across every list.
    @Published public var query = "" {
        didSet {
            if query != oldValue {
                lingering = [:]
                refresh()
            }
        }
    }

    @Published public var filter = BoardFilter.all {
        didSet {
            if filter != oldValue {
                lingering = [:]
                refresh()
            }
        }
    }

    @Published public var mode = Mode.list {
        didSet {
            if mode != oldValue {
                refresh()
            }
        }
    }

    @Published public var grouping = Grouping.stage {
        didSet {
            if grouping != oldValue {
                refresh()
            }
        }
    }

    /// The selected row.
    @Published public private(set) var selection: String?
    /// The note open in place, and its title and notes as they're being edited.
    @Published public private(set) var editing: String?
    @Published public var editText = ""
    @Published public var editNotes = ""
    /// What's typed in the list's Add box.
    @Published public var adding = ""
    /// Today's "Plan your day": Anytime's notes, to pull in.
    @Published public var planning = false {
        didSet {
            if planning != oldValue {
                refresh()
            }
        }
    }

    /// The list "show my reminders" lights up in the sidebar, for a moment.
    @Published public private(set) var glowing: BoardSmartList?
    /// The box that has the keyboard (the page tells), and the last request to move it.
    @Published public var focused: Field?
    @Published public private(set) var focusRequest: FocusRequest?

    /// Today's daily brief (`BoardAssistant`): 2 to 4 sentences over Today. Nil: no card.
    @Published public var brief: BriefCard?
    /// The Ideas & Brainstorms list's summary, waiting for Accept or Reject.
    @Published public var ideasSummary: String?
    /// The Ideas & Brainstorms list is being summarized.
    @Published public private(set) var summarizingIdeas = false
    /// The weekly review's sheet, while it's open.
    @Published public private(set) var review: WeeklyReviewModel?

    @Published public private(set) var sections: [Section] = []
    @Published public private(set) var columns: [Column] = []
    @Published public private(set) var counts = BoardViews([], now: Date(), timeZone: .current).counts
    /// Plan your day's rows (Anytime's open notes) while it's open.
    @Published public private(set) var planRows: [Row] = []

    public let keys: KeyNames
    public let timeZone: TimeZone

    /// The board's AI (suggestions, summaries, the daily brief); nil: none (no brief card, no Summarize).
    public let ai: BoardAssistant?
    private let board: BoardStore
    private let report: @MainActor (String) -> Void
    private let clock: () -> Date
    private let after: @MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void
    private let timeFormat: DateFormatter
    private let dayFormat: DateFormatter
    /// Rows ticked off here, or open in place, stay where they were until the list changes: section and place.
    private var lingering: [String: (section: String, index: Int)] = [:]
    private var glows = 0
    private var focusTokens = 0
    private var aiChanges: AnyCancellable?

    /// - Parameters:
    ///   - board: The idea board.
    ///   - keys: The dictation key, which the empty lists name.
    ///   - report: Says what went wrong when a change can't be saved (Windows' "Something went wrong" balloon).
    ///   - clock: Now, for Today, Upcoming and what's overdue.
    ///   - timeZone: The wall clock the days and times are on.
    ///   - locale: How times and days are written.
    ///   - after: Runs something on the main thread after a while: the glow's end (tests run it when they like).
    ///   - ai: The board's AI; nil: none.
    public init(
        board: BoardStore, keys: KeyNames, report: @escaping @MainActor (String) -> Void = { _ in },
        clock: @escaping () -> Date = { Date() }, timeZone: TimeZone = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent,
        after: @escaping @MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void =
            BoardModel.afterOnMain,
        ai: BoardAssistant? = nil
    ) {
        self.board = board
        self.ai = ai
        self.keys = keys
        self.report = report
        self.clock = clock
        self.timeZone = timeZone
        self.after = after
        let time = DateFormatter()
        time.locale = locale
        time.timeZone = timeZone
        time.dateStyle = .none
        time.timeStyle = .short
        timeFormat = time
        let day = DateFormatter()
        day.locale = locale
        day.timeZone = timeZone
        day.setLocalizedDateFormatFromTemplate("EEEdMMM")
        dayFormat = day
        board.onChange { [weak self] in
            // The board tells on the thread that changed it.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.refresh()
                }
            }
        }

        aiChanges = ai?.objectWillChange.sink { [weak self] _ in
            // Before the change: read it once it's made.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.followAI()
                }
            }
        }

        refresh()
        if counts.inbox == 0 {
            list = .today
            refresh()
        }

        followAI()
    }

    /// The search box isn't blank: the page shows what it found.
    public var searching: Bool { !DotNet.trim(query).isEmpty }

    /// The rows in the order ↑ and ↓ go through them.
    public var rows: [Row] {
        mode == .board ? columns.flatMap(\.rows) : sections.flatMap(\.rows)
    }

    /// The note open in place, as it is now.
    public var editingEntry: BoardEntry? { editing.flatMap { board.entry($0) } }

    /// The Add box's placeholder; nil where there's none (Done & Archive, and while searching).
    public var addPlaceholder: String? {
        guard !searching else { return nil }
        switch list {
        case .inbox: return "Add to Inbox…"
        case .today: return "Add to Today…"
        case .upcoming: return "Add a reminder with a time (“pay the rent Friday 9 am”)…"
        case .anytime: return "Add to Anytime…"
        case .someday: return "Add to Someday…"
        case .ideas: return "Add an idea…"
        case .done: return nil
        }
    }

    // MARK: Lists, search and refresh

    /// A list from the sidebar: the search empties, the note open in place is saved and closed.
    public func show(_ list: BoardSmartList) {
        finishEdit(save: true)
        lingering = [:]
        if !DotNet.trim(query).isEmpty {
            query = ""
        }

        planning = false
        selection = nil
        self.list = list
        refresh()
        if list == .today {
            ai?.ensureBrief()
            followAI()
        }
    }

    /// The page came on screen: Today's brief, the first time today.
    public func appeared() {
        if list == .today {
            ai?.ensureBrief()
            followAI()
        }
    }

    /// The board as a voice command opens it ("show my board", "show my reminders"; Windows' `ShowBoard`): the list
    /// that answers it (`smartList(for:views:)`), lit up for a moment.
    @discardableResult
    public func open(_ boardList: BoardList?) -> BoardSmartList {
        let chosen = Self.smartList(for: boardList, views: views())
        show(chosen)
        highlight(chosen)
        return chosen
    }

    /// The smart list a voice command's list opens at: the whole board at the Inbox while it has notes (else Today);
    /// reminders at Today while something there has a time (else Upcoming, when it has notes); the to-do list at Today
    /// while it has notes (else Anytime); ideas and brainstorms at Ideas & Brainstorms.
    public nonisolated static func smartList(for list: BoardList?, views: BoardViews) -> BoardSmartList {
        switch list {
        case nil:
            return views.inbox().isEmpty ? .today : .inbox
        case .reminders?:
            if views.today().contains(where: { $0.item.due != nil }) || views.upcoming().isEmpty {
                return .today
            }

            return .upcoming
        case .todo?:
            return views.today().isEmpty && !views.anytime().isEmpty ? .anytime : .today
        case .ideas?, .brainstorm?:
            return .ideas
        }
    }

    /// Lights up `list` in the sidebar (Windows' `Highlight`): the accent colour at once, easing back after 1.8
    /// seconds, over 900 ms.
    public func highlight(_ list: BoardSmartList) {
        glows += 1
        let glow = glows
        glowing = list
        after(Self.glowSeconds) { [weak self] in
            guard let self, self.glows == glow else { return }
            withAnimation(Motion.animation(BoardModel.glowFade)) {
                self.glowing = nil
            }
        }
    }

    /// Draws the page again from what the board holds now. A selected row that left the list hands the selection to
    /// the row that took its place.
    public func refresh() {
        let before = rows.map(\.id)
        let place = selection.flatMap { before.firstIndex(of: $0) }
        let views = self.views()
        counts = views.counts
        sections = makeSections(views)
        columns = makeColumns(views)
        planRows = planning && list == .today && !searching ? views.anytime().map { row($0, views) } : []
        if let id = editing, board.entry(id) == nil {
            editing = nil
        }

        let ids = rows.map(\.id)
        if let id = selection, !ids.contains(id) {
            selection = ids.isEmpty ? nil : ids[min(place ?? 0, ids.count - 1)]
        }
    }

    /// The smart lists as of the page's clock.
    func views() -> BoardViews { BoardViews(board.entries, now: clock(), timeZone: timeZone) }

    // MARK: Selection and keys

    public func select(_ id: String?) {
        if let editing, editing != id {
            finishEdit(save: true)
        }

        selection = id
    }

    /// Moves the selection `by` rows (from nothing, ↓ picks the first and ↑ the last).
    public func moveSelection(by step: Int) {
        let ids = rows.map(\.id)
        guard !ids.isEmpty else { return }
        guard let id = selection, let at = ids.firstIndex(of: id) else {
            select(step > 0 ? ids.first : ids.last)
            return
        }

        select(ids[min(max(at + step, 0), ids.count - 1)])
    }

    public func requestFocus(_ field: Field?) {
        focusTokens += 1
        focusRequest = FocusRequest(field: field, token: focusTokens)
    }

    /// What a key does on the page, or nil to leave it to whatever has the keyboard. While a box has it (`field`),
    /// only ⌘F, ⌘N, ⌘1, ⌘2 and Esc are the page's, and ↑ and ↓ in the search and Add boxes (they go through the rows).
    /// Without a box: ↑ ↓ select, Space ticks, ⏎ opens in place, Esc closes, ⌘T Today, ⌘⇧T must-do, ⌘P pin,
    /// ⌘⌫ archive; and in the Inbox, the triage keys (A task, I idea, B brainstorm, T Today, S Someday).
    public nonisolated static func command(
        for key: Key, modifiers: Modifiers, field: Field?, inbox: Bool
    ) -> Command? {
        if modifiers.contains(.option) || modifiers.contains(.control) {
            return nil
        }

        let shift = modifiers.contains(.shift)
        if modifiers.contains(.command) {
            switch key {
            case .character("f") where !shift: return .search
            case .character("n") where !shift: return .add
            case .character("1") where !shift: return .showList
            case .character("2") where !shift: return .showBoard
            default: break
            }

            guard field == nil else { return nil }
            switch key {
            case .character("t"): return shift ? .mustDo : .today
            case .character("p") where !shift: return .pin
            case .delete where !shift: return .archive
            default: return nil
            }
        }

        if let field {
            switch (key, field) {
            case (.escape, _): return .close
            case (.up, .search), (.up, .add): return shift ? nil : .up
            case (.down, .search), (.down, .add): return shift ? nil : .down
            default: return nil
            }
        }

        if shift {
            return nil
        }

        switch key {
        case .up: return .up
        case .down: return .down
        case .space: return .toggleDone
        case .enter: return .edit
        case .escape: return .close
        case .delete: return nil
        case .character(let typed):
            guard inbox else { return nil }
            return Triage.allCases.first { $0.key == typed }.map { .triage($0) }
        }
    }

    /// Does what a key says; false when it did nothing (the key goes on to whatever else wants it).
    @discardableResult
    public func perform(_ command: Command) -> Bool {
        switch command {
        case .search:
            requestFocus(.search)
            return true
        case .add:
            guard addPlaceholder != nil else { return false }
            requestFocus(.add)
            return true
        case .showList:
            mode = .list
            return true
        case .showBoard:
            mode = .board
            return true
        case .up:
            moveSelection(by: -1)
            return true
        case .down:
            moveSelection(by: 1)
            return true
        case .close:
            if editing != nil {
                finishEdit(save: true)
                requestFocus(nil)
            } else if focused != nil {
                if focused == .search && !DotNet.trim(query).isEmpty {
                    query = ""
                }

                requestFocus(nil)
            } else if planning {
                planning = false
            } else if searching {
                query = ""
            } else if selection != nil {
                selection = nil
            } else {
                return false
            }

            return true
        default:
            break
        }

        guard let id = selection, let entry = board.entry(id) else { return false }
        // A row put on (or taken off) Today stays in its place until the list changes, so it can be undone.
        if command == .today || command == .mustDo {
            hold(id)
        }

        switch command {
        case .toggleDone:
            setDone(id, !entry.item.done)
        case .today:
            if entry.extras.stage == .today {
                setStage(id, .anytime)
            } else {
                moveToToday(id)
            }
        case .mustDo:
            setMustDo(id, !(entry.extras.stage == .today && entry.extras.mustDo))
        case .pin:
            setPinned(id, !entry.extras.pinned)
        case .archive:
            if entry.extras.stage == .archived {
                unarchive(id)
            } else {
                archive(id)
            }
        case .edit:
            if editing == id {
                finishEdit(save: true)
            } else {
                beginEdit(id)
            }
        case .triage(let choice):
            guard entry.extras.stage == .inbox else { return false }
            triage(id, choice)
        default:
            return false
        }

        return true
    }

    // MARK: Changes

    /// The Add box's text goes in the open list: the Inbox; Today (a task, from today); Upcoming (a reminder at the
    /// time it names, or tomorrow at 9 AM); Anytime or Someday (a task); Ideas & Brainstorms (an idea). Typed, so its
    /// source is `typed`. The new note is selected and the box empties; nothing happens while it's blank.
    public func add() {
        let text = DotNet.trim(adding)
        guard !text.isEmpty, addPlaceholder != nil else { return }
        adding = ""
        var added: BoardItem?
        change {
            let typed = { (stage: BoardStage) in BoardCapture(stage: stage, source: .typed) }
            switch list {
            case .inbox:
                added = try board.capture(.ideas, text, due: nil, as: typed(.inbox))
            case .today:
                let item = try board.capture(.todo, text, due: nil, as: typed(.anytime))
                try board.moveToToday(item.id)
                added = item
            case .upcoming:
                let now = clock()
                let parsed = ReminderTime.parse(text, now: now, timeZone: timeZone)
                let task = DotNet.trim(parsed.task).isEmpty ? text : parsed.task
                let due = parsed.due ?? Self.tomorrowMorning(now, timeZone)
                added = try board.capture(.reminders, task, due: due, as: typed(.anytime))
            case .anytime:
                added = try board.capture(.todo, text, due: nil, as: typed(.anytime))
            case .someday:
                added = try board.capture(.todo, text, due: nil, as: typed(.someday))
            case .ideas:
                added = try board.capture(.ideas, text, due: nil, as: typed(.anytime))
            case .done:
                break
            }
        }

        refresh()
        if let added, rows.contains(where: { $0.id == added.id }) {
            selection = added.id
        }
    }

    /// Ticks a note off or opens it again. Ticked here, it stays in its place (struck through) until the list changes.
    public func setDone(_ id: String, _ done: Bool) {
        if done {
            hold(id)
        }

        change { try board.setDone(id, done) }
        refresh()
    }

    /// An Inbox triage choice: a task, an idea or a brainstorm goes to Anytime; Today, Someday and Archive move it.
    /// The row leaves the Inbox and the next one is selected.
    public func triage(_ id: String, _ choice: Triage) {
        change {
            switch choice {
            case .task:
                try board.setKind(id, .task)
                try board.setStage(id, .anytime)
            case .idea:
                try board.setKind(id, .idea)
                try board.setStage(id, .anytime)
            case .brainstorm:
                try board.setKind(id, .brainstorm)
                try board.setStage(id, .anytime)
            case .today:
                try board.moveToToday(id)
            case .someday:
                try board.setStage(id, .someday)
            case .archive:
                try board.archive(id)
            }
        }

        refresh()
    }

    public func moveToToday(_ id: String, mustDo: Bool = false) {
        change { try board.moveToToday(id, mustDo: mustDo) }
        refresh()
    }

    /// In Today's Must do or not (putting it on Today first).
    public func setMustDo(_ id: String, _ mustDo: Bool) {
        change { try board.moveToToday(id, mustDo: mustDo) }
        refresh()
    }

    public func setStage(_ id: String, _ stage: BoardStage) {
        change {
            switch stage {
            case .today: try board.moveToToday(id)
            case .archived: try board.archive(id)
            default: try board.setStage(id, stage)
            }
        }

        refresh()
    }

    public func setKind(_ id: String, _ kind: BoardKind) {
        change { try board.setKind(id, kind) }
        refresh()
    }

    public func setPinned(_ id: String, _ pinned: Bool) {
        change { try board.setPinned(id, pinned) }
        refresh()
    }

    public func archive(_ id: String) {
        change { try board.archive(id) }
        refresh()
    }

    public func unarchive(_ id: String) {
        change { try board.unarchive(id) }
        refresh()
    }

    /// Sets or (with nil) clears the note's due time; it may remind again.
    public func setDue(_ id: String, _ due: Date?) {
        change {
            guard var item = board.items.first(where: { $0.id == id }), item.due != due else { return }
            item.due = due
            item.notified = false
            try board.update(item)
        }

        refresh()
    }

    /// Puts the note's due time off (and lets it remind again): 10 minutes or an hour from now, or tomorrow at 9 AM
    /// (which takes it off Today).
    public func snooze(_ id: String, _ choice: Snooze) {
        let until = Self.until(choice, now: clock(), timeZone: timeZone)
        change { try board.snooze(id, until: until) }
        refresh()
    }

    /// When a snooze choice ends.
    public nonisolated static func until(_ choice: Snooze, now: Date, timeZone: TimeZone) -> Date {
        choice.until(now, timeZone: timeZone)
    }

    public func delete(_ id: String) {
        if editing == id {
            editing = nil
        }

        lingering[id] = nil
        change { try board.remove(id) }
        refresh()
    }

    /// The brain's suggestion, accepted (`parts`: which of a split's parts; all by default) or rejected.
    public func acceptSuggestion(_ id: String, parts: IndexSet? = nil) {
        change { _ = try board.acceptSuggestion(id, parts: parts) }
        refresh()
    }

    public func rejectSuggestion(_ id: String) {
        change { try board.rejectSuggestion(id) }
        refresh()
    }

    // MARK: The board's AI

    /// The brain can be asked for a summary (it's on and installed).
    public var canSummarize: Bool { ai?.canSummarize ?? false }

    /// Summarize on a brainstorm: the brain's summary comes back as its suggestion, to add to its notes.
    public func summarize(_ id: String) {
        ai?.summarize(id)
        followAI()
    }

    /// Summarize on Ideas & Brainstorms: a summary of them all, as a card to accept.
    public func summarizeIdeas() {
        ai?.summarizeIdeas()
        followAI()
    }

    /// The list's summary, accepted (a new brainstorm with it as notes) or rejected.
    public func acceptIdeasSummary() {
        change { _ = try ai?.acceptIdeasSummary() }
        ideasSummary = nil
        refresh()
    }

    public func rejectIdeasSummary() {
        ai?.rejectIdeasSummary()
        ideasSummary = nil
    }

    /// The brief's Regenerate.
    public func regenerateBrief() {
        ai?.regenerateBrief()
        followAI()
    }

    /// Reads what the board's AI has now: the brief's card, the list's summary, what's being summarized.
    func followAI() {
        guard let ai else { return }
        brief = ai.brief.map { made in
            let time = timeFormat.string(from: made.at)
            return BriefCard(
                text: made.text, note: (made.byBrain ? "Written by the AI brain · " : "From your board · ") + time,
                working: ai.briefing)
        }

        ideasSummary = ai.ideasSummary
        summarizingIdeas = ai.summarizing.contains(BoardAssistant.ideasKey)
        refresh()
    }

    // MARK: The weekly review

    /// Opens the weekly review's sheet (the sidebar's Weekly review, "Hey Jarvis, weekly review"), at its first step.
    public func startWeeklyReview() {
        finishEdit(save: true)
        if review == nil {
            review = WeeklyReviewModel(
                board: board, clock: clock, timeZone: timeZone,
                detail: { [weak self] (entry: BoardEntry, views: BoardViews) in self?.reviewDetail(entry, views) },
                close: { [weak self] in self?.endWeeklyReview() })
        }
    }

    public func endWeeklyReview() {
        review = nil
        refresh()
    }

    /// A note's line in the weekly review: its kind and due time ("Task · Today, 6:30 PM · overdue"); in the Inbox,
    /// when it came in ("Added Today, 4:00 PM · by voice").
    private func reviewDetail(_ entry: BoardEntry, _ views: BoardViews) -> String {
        if entry.extras.stage == .inbox {
            // What it is isn't decided yet: when it came in.
            let added = "Added " + Self.dayAndTime(entry.item.created, views, timeFormat, dayFormat, timeZone)
            let voice = entry.extras.source == .voice || entry.extras.source == .dictation
            return added + (voice ? " · by voice" : "")
        }

        var parts = [Self.name(entry.extras.kind)]
        if let due = entry.item.due {
            parts.append(Self.dayAndTime(due, views, timeFormat, dayFormat, timeZone))
            if views.isOverdue(entry) {
                parts.append("overdue")
            }
        }

        if entry.extras.stage == .today {
            parts.append(entry.extras.mustDo ? "Must do" : "On Today")
        }

        return parts.joined(separator: " · ")
    }

    // MARK: Editing in place

    /// Opens a note in place (⏎, a double-click, Edit), with its title and notes; one open already is saved first.
    /// It stays in its place while it's open, even when a change moves it out of the list.
    public func beginEdit(_ id: String) {
        guard editing != id, let entry = board.entry(id) else { return }
        finishEdit(save: true)
        hold(id)
        editText = entry.item.text
        editNotes = entry.extras.notes ?? ""
        selection = id
        editing = id
        requestFocus(.title)
    }

    /// Closes the note open in place: its title (unless blank) and notes are saved when they changed and `save`.
    public func finishEdit(save: Bool) {
        guard let id = editing else { return }
        editing = nil
        if let entry = board.entry(id) {
            if !entry.item.done {
                lingering[id] = nil
            }

            let title = DotNet.trim(editText)
            if save && !title.isEmpty && title != entry.item.text {
                let edited = editText
                change { try board.setTitle(id, edited) }
            }

            let notes = DotNet.trim(editNotes).isEmpty ? nil : editNotes
            if save && notes != entry.extras.notes {
                change { try board.setNotes(id, notes) }
            }
        }

        refresh()
    }

    // MARK: Dragging

    /// A row's drag began: a note open in place is saved and closed first.
    public func dragBegan(_ id: String) {
        finishEdit(save: true)
    }

    /// What a dragged note carries: its id, as text only this app can read, so another app gets nothing to drop.
    public nonisolated static func dragItem(_ id: String) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerObject(id as NSString, visibility: .ownProcess)
        return provider
    }

    /// Reads the text a drop carries and gives it to `then` on the main thread (nil when it can't be read). False
    /// when there's no text to read.
    public nonisolated static func droppedID(
        _ providers: [NSItemProvider], then: @escaping @MainActor @Sendable (String?) -> Void
    ) -> Bool {
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { (object: NSItemProviderReading?, _: Error?) in
            let id = (object as? NSString).map { String($0) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    then(id)
                }
            }
        }

        return true
    }

    /// A note dropped on a board column: its stage or kind changes. Only a note on the board: false for anything else
    /// (text dragged in from another app).
    @discardableResult
    public func drop(_ id: String?, on column: ColumnKey) -> Bool {
        guard let id, board.entry(id) != nil else { return false }
        switch column {
        case .stage(let stage):
            setStage(id, stage)
        case .kind(let kind):
            setKind(id, kind)
        }

        return true
    }

    /// A note dropped on a sidebar list: it goes there (to the Inbox, Today, Anytime or Someday; Ideas & Brainstorms
    /// makes a task an idea; Done & Archive ticks it). Not onto Upcoming, which goes by due times; only a note on the
    /// board.
    @discardableResult
    public func drop(_ id: String?, on target: BoardSmartList) -> Bool {
        guard let id, target != .upcoming, let entry = board.entry(id) else { return false }
        change {
            switch target {
            case .inbox: try board.setStage(id, .inbox)
            case .today: try board.moveToToday(id)
            case .anytime: try board.setStage(id, .anytime)
            case .someday: try board.setStage(id, .someday)
            case .ideas:
                if entry.extras.kind == .task {
                    try board.setKind(id, .idea)
                }

                if [.inbox, .archived].contains(entry.extras.stage) {
                    try board.setStage(id, .anytime)
                }
            case .done: try board.setDone(id, true)
            case .upcoming: break
            }
        }

        refresh()
        return true
    }

    /// Runs `body` on the main queue after `seconds`.
    public nonisolated static func afterOnMain(
        _ seconds: TimeInterval, _ body: @escaping @MainActor @Sendable () -> Void
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            MainActor.assumeIsolated {
                body()
            }
        }
    }

    // MARK: What's shown

    public nonisolated static func name(_ list: BoardSmartList) -> String {
        switch list {
        case .inbox: return "Inbox"
        case .today: return "Today"
        case .upcoming: return "Upcoming"
        case .anytime: return "Anytime"
        case .someday: return "Someday"
        case .ideas: return "Ideas & Brainstorms"
        case .done: return "Done & Archive"
        }
    }

    public nonisolated static func name(_ stage: BoardStage) -> String {
        switch stage {
        case .inbox: return "Inbox"
        case .today: return "Today"
        case .anytime: return "Anytime"
        case .someday: return "Someday"
        case .archived: return "Archived"
        }
    }

    public nonisolated static func name(_ kind: BoardKind) -> String {
        switch kind {
        case .idea: return "Idea"
        case .brainstorm: return "Brainstorm"
        case .task: return "Task"
        }
    }

    /// Under the list's name: how many, and what's overdue.
    public var subtitle: String {
        if searching {
            let found = rows.count
            return found == 1 ? "1 note found" : "\(found) notes found"
        }

        let shown = rows.count
        let notes = shown == 1 ? "1 note" : "\(shown) notes"
        switch list {
        case .today where counts.overdue > 0: return "\(notes) · \(counts.overdue) overdue"
        case .inbox where shown > 0: return "\(notes) to sort"
        case .done: return shown == 0 ? "Nothing closed yet" : notes
        default: return shown == 0 ? "Nothing here" : notes
        }
    }

    /// What an empty list says, teaching the words that fill it.
    public var empty: (title: String, message: String) {
        let key = keys.dictation
        if searching {
            return ("No matches", "Search looks in titles, notes and the words you said, in every list.")
        }

        if filter != .all {
            return ("Nothing matches the filter", "Clear the filter to see the whole list.")
        }

        switch list {
        case .inbox:
            return (
                "Inbox is clear",
                "Whatever you capture lands here first. Say “Hey Jarvis, note down call the bank”, or tap \(key) "
                    + "and speak with no text box selected.")
        case .today:
            return (
                "Nothing planned for today",
                "Say “Hey Jarvis, remind me to call mom at 5 pm”, or use Plan your day to pull in tasks from Anytime.")
        case .upcoming:
            return ("Nothing scheduled", "Say “Hey Jarvis, remind me to pay the rent on Friday at 9 am”.")
        case .anytime:
            return ("No open tasks", "Say “Hey Jarvis, add renew passport to my to-do list”, or sort the Inbox.")
        case .someday:
            return ("Nothing for someday", "Maybe-later things go here: select one in the Inbox and press S.")
        case .ideas:
            return (
                "No ideas yet", "Tap \(key) and say “Add to my ideas, a voice game for kids”, then tap \(key) again.")
        case .done:
            return ("Nothing done yet", "Tick things off or archive them, and they wait here.")
        }
    }

    private func makeSections(_ views: BoardViews) -> [Section] {
        var shown: [Section]
        if searching {
            let words = DotNet.trim(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
            let hits = views.search(query, filter)
            let found = hits.map { hit in
                row(hit.entry, views, place: Self.place(hit.entry, views), match: match(hit, words))
            }
            shown = [Section(id: "results", title: nil, tone: .plain, rows: found)]
        } else {
            shown = listSections(views)
        }

        // Rows ticked off or open in place stay where they were.
        if !searching {
            let present = Set(shown.flatMap(\.rows).map(\.id))
            for (id, place) in lingering.sorted(by: { $0.value.index < $1.value.index }) where !present.contains(id) {
                guard let entry = views.entries.first(where: { $0.id == id }) else { continue }
                let held = row(entry, views)
                if let at = shown.firstIndex(where: { $0.id == place.section }) {
                    shown[at].rows.insert(held, at: min(place.index, shown[at].rows.count))
                } else if shown.isEmpty {
                    shown = [Section(id: place.section, title: nil, tone: .plain, rows: [held])]
                } else {
                    shown[0].rows.insert(held, at: min(place.index, shown[0].rows.count))
                }
            }
        }

        return shown.filter { !$0.rows.isEmpty }
    }

    private func listSections(_ views: BoardViews) -> [Section] {
        let build = { (entries: [BoardEntry]) in entries.map { self.row($0, views) } }
        switch list {
        case .today:
            let today = views.todaySections(filter)
            let overdue = today.rest.filter(views.isOverdue)
            let rest = today.rest.filter { !views.isOverdue($0) }
            let titled = !today.mustDo.isEmpty || !overdue.isEmpty
            return [
                Section(id: "mustDo", title: "Must do", tone: .mustDo, rows: build(today.mustDo)),
                Section(id: "overdue", title: "Overdue", tone: .overdue, rows: build(overdue)),
                Section(id: "today", title: titled ? "Today" : nil, tone: .plain, rows: build(rest)),
            ]
        case .upcoming:
            return views.upcoming(filter).map { group in
                Section(id: group.day.description, title: dayTitle(group.day), tone: .day, rows: build(group.entries))
            }
        case .ideas:
            let all = views.ideas(filter)
            let ideas = all.filter { $0.extras.kind == .idea }
            let storms = all.filter { $0.extras.kind == .brainstorm }
            let both = !ideas.isEmpty && !storms.isEmpty
            return [
                Section(id: "ideas", title: both ? "Ideas" : nil, tone: .plain, rows: build(ideas)),
                Section(id: "brainstorms", title: both ? "Brainstorms" : nil, tone: .plain, rows: build(storms)),
            ]
        default:
            return [Section(id: list.rawValue, title: nil, tone: .plain, rows: build(views.list(list, filter)))]
        }
    }

    /// The open list (or what the search found) by stage (Inbox, Today, Anytime, Someday, and Archived when there's
    /// any) or by kind.
    private func makeColumns(_ views: BoardViews) -> [Column] {
        let entries = searching ? views.search(query, filter).map(\.entry) : views.list(list, filter)
        switch grouping {
        case .stage:
            var stages: [BoardStage] = [.inbox, .today, .anytime, .someday]
            if entries.contains(where: { $0.extras.stage == .archived }) {
                stages.append(.archived)
            }

            return stages.map { stage in
                Column(
                    id: .stage(stage), title: Self.name(stage),
                    rows: entries.filter { $0.extras.stage == stage }.map { row($0, views) })
            }
        case .kind:
            return BoardKind.allCases.map { kind in
                Column(
                    id: .kind(kind), title: Self.name(kind),
                    rows: entries.filter { $0.extras.kind == kind }.map { row($0, views) })
            }
        }
    }

    private func row(_ entry: BoardEntry, _ views: BoardViews, place: String? = nil, match: String? = nil) -> Row {
        let item = entry.item, extras = entry.extras
        let overdue = views.isOverdue(entry)
        let missed = views.isMissed(entry)
        let due = item.due.map { dueText($0, views) }
        let suggestion = extras.suggestion.flatMap { $0.rejected ? nil : summary($0) }
        let voice = extras.source == .voice || extras.source == .dictation || extras.transcript != nil
        var spoken = [item.text, Self.name(extras.kind)]
        if item.done {
            spoken.append("done")
        } else if extras.stage == .archived {
            spoken.append("archived")
        }

        if let due {
            spoken.append("due \(due)")
        }

        if missed {
            spoken.append("missed")
        } else if overdue {
            spoken.append("overdue")
        }

        if extras.stage == .today && extras.mustDo {
            spoken.append("must do")
        }

        if extras.pinned {
            spoken.append("pinned")
        }

        if voice {
            spoken.append("from voice")
        }

        if let place {
            spoken.append("in \(place)")
        }

        if let match {
            spoken.append(match)
        }

        return Row(
            id: entry.id, title: item.text, kind: extras.kind, stage: extras.stage, done: item.done,
            archived: extras.stage == .archived, pinned: extras.pinned,
            mustDo: extras.stage == .today && extras.mustDo, onToday: extras.stage == .today, due: due,
            overdue: overdue, missed: missed, fromVoice: voice, hasNotes: extras.notes != nil, place: place,
            match: match, suggestion: suggestion, summarizing: ai?.summarizing.contains(entry.id) ?? false,
            triage: !searching && list == .inbox && extras.stage == .inbox && !entry.isClosed,
            accessibility: spoken.joined(separator: ", "))
    }

    /// "Today, 5:00 PM", "Tomorrow, 9:00 AM", "Yesterday, 6:00 PM", "Fri, 5 Dec, 9:00 AM"; just the time in Upcoming
    /// (its heading has the day) and for today's in Today.
    private func dueText(_ due: Date, _ views: BoardViews) -> String {
        let time = timeFormat.string(from: due)
        let day = BoardDay(due, in: timeZone)
        if !searching && (list == .upcoming || (list == .today && day == views.day)) {
            return time
        }

        return Self.dayAndTime(due, views, timeFormat, dayFormat, timeZone)
    }

    /// "Today, 5:00 PM", "Tomorrow, 9:00 AM", "Yesterday, 6:00 PM", "Fri, 5 Dec, 9:00 AM".
    private static func dayAndTime(
        _ due: Date, _ views: BoardViews, _ timeFormat: DateFormatter, _ dayFormat: DateFormatter, _ timeZone: TimeZone
    ) -> String {
        let time = timeFormat.string(from: due)
        let day = BoardDay(due, in: timeZone)
        if day == views.day {
            return "Today, \(time)"
        }

        if day == views.day.next(in: timeZone) {
            return "Tomorrow, \(time)"
        }

        if day.next(in: timeZone) == views.day {
            return "Yesterday, \(time)"
        }

        return "\(dayFormat.string(from: due)), \(time)"
    }

    /// Upcoming's day headings: "Tomorrow", then "Fri, 5 Dec".
    private func dayTitle(_ day: BoardDay) -> String {
        let today = BoardDay(clock(), in: timeZone)
        if day == today.next(in: timeZone) {
            return "Tomorrow"
        }

        return dayFormat.string(from: day.start(in: timeZone).addingTimeInterval(12 * 3600))
    }

    /// Where a search hit is.
    private nonisolated static func place(_ entry: BoardEntry, _ views: BoardViews) -> String {
        if entry.item.done {
            return "Done"
        }

        if entry.extras.stage == .archived {
            return "Archived"
        }

        if views.isToday(entry) {
            return "Today"
        }

        if entry.extras.stage == .inbox {
            return "Inbox"
        }

        if entry.item.due != nil || entry.extras.stage == .today {
            return "Upcoming"
        }

        return name(entry.extras.stage)
    }

    /// Why a search hit matched, when its title doesn't show it: the words around the first match in its notes
    /// ("Notes: …") or in what was said ("Said: “…”").
    private func match(_ hit: BoardSearchHit, _ words: [String]) -> String? {
        if hit.matched.contains(.title) {
            return nil
        }

        if hit.matched.contains(.notes), let notes = hit.entry.extras.notes {
            return "Notes: " + Self.snippet(notes, words)
        }

        if hit.matched.contains(.transcript), let said = hit.entry.extras.transcript {
            return "Said: “" + Self.snippet(said, words) + "”"
        }

        return nil
    }

    /// The words of `text` around the first of `words` in it (ignoring case and accents), on one line.
    nonisolated static func snippet(_ text: String, _ words: [String]) -> String {
        let flat = text.split(whereSeparator: { $0.isNewline }).joined(separator: " ")
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        guard let found = words.compactMap({ flat.range(of: $0, options: options) }).min(by: {
            $0.lowerBound < $1.lowerBound
        }) else { return String(flat.prefix(60)) }

        // About 24 characters before and 40 after, cut at whole words.
        var start = flat.index(found.lowerBound, offsetBy: -24, limitedBy: flat.startIndex) ?? flat.startIndex
        if start > flat.startIndex, let space = flat[start..<found.lowerBound].firstIndex(of: " ") {
            start = flat.index(after: space)
        }

        var end = flat.index(found.upperBound, offsetBy: 40, limitedBy: flat.endIndex) ?? flat.endIndex
        if end < flat.endIndex, let space = flat[found.upperBound..<end].lastIndex(of: " ") {
            end = space
        }

        let lead = start > flat.startIndex ? "…" : ""
        let tail = end < flat.endIndex ? "…" : ""
        return lead + DotNet.trim(String(flat[start..<end])) + tail
    }

    /// The suggestion's chip: what accepting it would do.
    private func summary(_ suggestion: BoardSuggestion) -> Suggestion {
        if let original = suggestion.duplicateOf {
            let text = board.entry(original)?.item.text ?? "another note"
            return Suggestion(summary: "Duplicate of “\(text)”: archive this one", parts: [])
        }

        var parts: [String] = []
        if let kind = suggestion.kind {
            parts.append(Self.name(kind))
        }

        // A time that has passed isn't kept on accept: the note goes on Today, with no time.
        let passed = suggestion.due.map { $0 <= clock() } ?? false
        if let stage = suggestion.stage, !passed {
            parts.append(Self.name(stage))
        }

        if let due = suggestion.due {
            parts.append(passed ? "Today, no time (its time has passed)" : dueText(due, views()))
        }

        if let title = suggestion.title {
            parts.append("“\(title)”")
        }

        if !suggestion.split.isEmpty {
            parts.append("Split into \(suggestion.split.count)")
        }

        if suggestion.notes != nil {
            parts.append(parts.isEmpty ? "Add this summary to the notes" : "Add a summary to the notes")
        }

        return Suggestion(summary: parts.joined(separator: " · "), parts: suggestion.split, notes: suggestion.notes)
    }

    /// Keeps a row where it is until the list changes.
    private func hold(_ id: String) {
        for section in sections {
            if let index = section.rows.firstIndex(where: { $0.id == id }) {
                lingering[id] = (section.id, index)
                return
            }
        }
    }

    /// Under a note open in place: when it was added, and how ("Added Thu, 26 Nov, 4:00 PM · by voice").
    public func info(_ entry: BoardEntry) -> String {
        let created = entry.item.created
        var parts = ["Added \(dayFormat.string(from: created)), \(timeFormat.string(from: created))"]
        switch entry.extras.source {
        case .voice?: parts.append("by voice")
        case .dictation?: parts.append("by dictation")
        case .quickEntry?: parts.append("with quick capture")
        case .typed?, nil: break
        }

        return parts.joined(separator: " · ")
    }

    /// The due time a note gets when one is added to it: tomorrow at 9 AM.
    public func newDue() -> Date { Self.tomorrowMorning(clock(), timeZone) }

    /// Tomorrow at 9 AM on the board's clock: Upcoming's Add box with no time named.
    nonisolated static func tomorrowMorning(_ now: Date, _ timeZone: TimeZone) -> Date {
        ReminderSnooze.tomorrowMorning.until(now, timeZone: timeZone)
    }

    /// Makes a change on the board. When it can't be saved (a full disk, say), the app says so, as Windows' "Something
    /// went wrong" balloon does, and the log has the error's kind; the board keeps the change in memory.
    private func change(_ body: () throws -> Void) {
        do {
            try body()
        } catch {
            Log.error("the board couldn't save a change: \(Log.kind(of: error))")
            report("Something went wrong: \(error.localizedDescription)")
        }
    }
}
