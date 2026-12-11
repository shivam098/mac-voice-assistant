import XCTest
@testable import VoiceAssistantBoard

/// The smart lists (`BoardViews`), on a fixed clock: Thursday 2026-12-03 10:00 in India (+05:30).
final class BoardViewsTests: XCTestCase {
    private let now = moment(2026, 12, 3, 10)
    private let today = BoardDay(year: 2026, month: 12, day: 3)

    private func note(
        _ text: String, _ list: BoardList = .todo, stage: BoardStage = .anytime, created: Int = 1,
        due: Date? = nil, done: Bool = false, todayDate: BoardDay? = nil, mustDo: Bool = false, pinned: Bool = false,
        notes: String? = nil, transcript: String? = nil, closedAt: Date? = nil, order: Double = 0
    ) -> BoardEntry {
        let item = BoardItem(
            id: text, list: list, text: text, created: moment(2026, 11, created, 9), due: due, done: done, order: order)
        return BoardEntry(item, BoardExtras(
            kind: BoardKind(list), stage: stage, todayDate: todayDate ?? (stage == .today ? today : nil),
            mustDo: mustDo, pinned: pinned, notes: notes, transcript: transcript, closedAt: closedAt))
    }

    private func views(_ entries: [BoardEntry], at date: Date? = nil, in zone: TimeZone = india) -> BoardViews {
        BoardViews(entries, now: date ?? now, timeZone: zone)
    }

    private func texts(_ entries: [BoardEntry]) -> [String] { entries.map(\.item.text) }

    func testInboxIsOpenInboxNotesNewestFirstPinnedOnTop() {
        let v = views([
            note("Old", stage: .inbox, created: 1),
            note("New", stage: .inbox, created: 5),
            note("Pinned", stage: .inbox, created: 2, pinned: true),
            note("Done", stage: .inbox, created: 9, done: true),
            note("Triaged", stage: .anytime, created: 9),
        ])
        XCTAssertEqual(texts(v.inbox()), ["Pinned", "New", "Old"])
    }

    func testTodayHasOverdueDueTodayAndCarriedOverNotesMustDoFirst() {
        let v = views([
            note("Due tonight", .reminders, due: moment(2026, 12, 3, 21)),
            note("Overdue", .reminders, due: moment(2026, 12, 1, 9)),
            note("Due this morning", .reminders, due: moment(2026, 12, 3, 8)),
            note("Carried over", stage: .today, todayDate: BoardDay(year: 2026, month: 11, day: 30)),
            note("Must do", stage: .today, mustDo: true),
            note("Planned", stage: .today),
            note("Tomorrow", .reminders, due: moment(2026, 12, 4, 0, 30)),
            note("Later day", stage: .today, todayDate: BoardDay(year: 2026, month: 12, day: 6)),
            note("Done today", stage: .today, done: true),
            note("Archived overdue", .reminders, stage: .archived, due: moment(2026, 12, 1, 9)),
            note("Anytime", stage: .anytime),
        ])
        let sections = v.todaySections()
        XCTAssertEqual(texts(sections.mustDo), ["Must do"])
        XCTAssertEqual(texts(sections.rest), ["Overdue", "Due this morning", "Due tonight", "Carried over", "Planned"])
        XCTAssertEqual(texts(v.today()), texts(sections.mustDo + sections.rest))
        XCTAssertEqual(v.today().filter(v.isOverdue).count, 2)
        XCTAssertEqual(v.counts.today, 6)
        XCTAssertEqual(v.counts.overdue, 2)
    }

    func testTodayIsTheLocalDay() {
        // 23:30 UTC on 2 Dec is already 3 Dec in India, still 2 Dec in London.
        let late = moment(2026, 12, 2, 23, 30, in: offset(hours: 0))
        let due = moment(2026, 12, 3, 20, in: india)
        let notes = [note("Dinner", .reminders, due: due)]
        XCTAssertEqual(texts(views(notes, at: late, in: india).today()), ["Dinner"])
        XCTAssertEqual(texts(views(notes, at: late, in: offset(hours: 0)).today()), [])
        XCTAssertEqual(views(notes, at: late, in: offset(hours: 0)).upcoming().map(\.day.description), ["2026-12-03"])
    }

    func testUpcomingGroupsFutureNotesByDay() {
        let v = views([
            note("Fri late", .reminders, due: moment(2026, 12, 5, 18)),
            note("Tomorrow", .reminders, due: moment(2026, 12, 4, 9)),
            note("Fri early", .reminders, due: moment(2026, 12, 5, 8)),
            note("Fri pinned", .reminders, due: moment(2026, 12, 5, 20), pinned: true),
            note("Planned Sunday", stage: .today, todayDate: BoardDay(year: 2026, month: 12, day: 6)),
            note("Someday with date", stage: .someday, due: moment(2026, 12, 4, 12)),
            note("Today", .reminders, due: moment(2026, 12, 3, 18)),
            note("Done", .reminders, due: moment(2026, 12, 4, 9), done: true),
        ])
        let groups = v.upcoming()
        XCTAssertEqual(groups.map(\.day.description), ["2026-12-04", "2026-12-05", "2026-12-06"])
        XCTAssertEqual(texts(groups[0].entries), ["Tomorrow", "Someday with date"])
        XCTAssertEqual(texts(groups[1].entries), ["Fri pinned", "Fri early", "Fri late"])
        XCTAssertEqual(texts(groups[2].entries), ["Planned Sunday"])
        XCTAssertEqual(texts(v.list(.upcoming)).count, 6)
    }

    func testAnytimeAndSomedayLeaveDatedNotesToTodayAndUpcoming() {
        let v = views([
            note("Second", stage: .anytime, order: 2),
            note("First", stage: .anytime, order: 1),
            note("Pinned", stage: .anytime, pinned: true, order: 5),
            note("Dated", .reminders, stage: .anytime, due: moment(2026, 12, 8, 9)),
            note("Maybe", stage: .someday),
            note("Maybe dated", stage: .someday, due: moment(2026, 12, 8, 9)),
            note("Inbox", stage: .inbox),
        ])
        XCTAssertEqual(texts(v.anytime()), ["Pinned", "First", "Second"])
        XCTAssertEqual(texts(v.someday()), ["Maybe"])
    }

    func testIdeasAreTriagedIdeasAndBrainstorms() {
        let v = views([
            note("Idea", .ideas),
            note("Storm", .brainstorm, stage: .someday),
            note("Untriaged idea", .ideas, stage: .inbox),
            note("Task", .todo),
            note("Archived idea", .ideas, stage: .archived),
            note("Done idea", .ideas, done: true),
        ])
        XCTAssertEqual(Set(texts(v.ideas())), ["Idea", "Storm"])
    }

    func testDoneAndArchiveMostRecentlyClosedFirst() {
        let v = views([
            note("Done Monday", done: true, closedAt: moment(2026, 11, 30, 9)),
            note("Archived Wednesday", stage: .archived, closedAt: moment(2026, 12, 2, 9)),
            note("Done long ago", done: true),
            note("Open"),
        ])
        XCTAssertEqual(texts(v.done()), ["Archived Wednesday", "Done Monday", "Done long ago"])
    }

    func testSearchLooksInTitleNotesAndTranscriptAndSaysWhere() {
        let v = views([
            note("Book flights", created: 3, notes: "Goa, window seat"),
            note("Call mom", created: 4, transcript: "remind me to call mom about goa"),
            note("Goa packing list", created: 1, done: true),
            note("Café ideas", .ideas, created: 2),
            note("Unrelated", created: 5),
        ])
        let hits = v.search("goa")
        XCTAssertEqual(hits.map(\.entry.item.text), ["Call mom", "Book flights", "Goa packing list"])
        XCTAssertEqual(hits.map(\.matched), [[.transcript], [.notes], [.title]])
        // Every word must be found, each anywhere; case and accents don't matter.
        XCTAssertEqual(v.search("BOOK window").map(\.matched), [[.title, .notes]])
        XCTAssertEqual(v.search("cafe").map(\.entry.item.text), ["Café ideas"])
        XCTAssertEqual(v.search("  "), [])
        XCTAssertEqual(v.search("goa", BoardFilter(kinds: [.idea])), [])
    }

    func testFilters() {
        let v = views([
            note("Idea", .ideas, pinned: true),
            note("Task"),
            note("Reminder", .reminders, due: moment(2026, 12, 9, 9)),
        ])
        XCTAssertEqual(texts(v.anytime(BoardFilter(kinds: [.idea]))), ["Idea"])
        XCTAssertEqual(texts(v.anytime(BoardFilter(pinnedOnly: true))), ["Idea"])
        XCTAssertEqual(texts(v.list(.upcoming, BoardFilter(hasDue: true))), ["Reminder"])
        XCTAssertEqual(texts(v.anytime(BoardFilter(hasDue: false))).count, 2)
        XCTAssertEqual(texts(v.list(.upcoming, BoardFilter(kinds: [.idea]))), [])
    }

    func testTheStoreViewsUseItsClock() throws {
        let clock = now
        let board = try BoardStore(path: nil, clock: { clock }, timeZone: india)
        let item = try board.capture(.ideas, "Idea", due: nil, as: BoardCapture(stage: .inbox))
        XCTAssertEqual(board.views().inbox().map(\.id), [item.id])
        try board.moveToToday(item.id, mustDo: true)
        XCTAssertEqual(board.views().todaySections().mustDo.map(\.id), [item.id])
        XCTAssertEqual(board.views().day, today)
    }

    func testBoardDay() {
        XCTAssertEqual(BoardDay("2026-12-03"), today)
        XCTAssertNil(BoardDay("2026-13-03"))
        XCTAssertNil(BoardDay("3 Dec"))
        XCTAssertEqual(BoardDay(year: 2026, month: 12, day: 31).next(in: india).description, "2027-01-01")
        XCTAssertLessThan(today, BoardDay(year: 2026, month: 12, day: 4))
    }
}
