import AppKit
import SwiftUI
import VoiceAssistantBoard
import VoiceAssistantCore
import XCTest
@testable import VoiceAssistantApp

/// The idea board's page (`BoardModel`): the smart lists and their counts, Today's and Upcoming's sections, the Inbox's
/// triage, the keys, search and filters, the Add box, editing in place, dragging to a column or a list, the brain's
/// suggestions, and the list a voice command opens at.
final class BoardPageTests: XCTestCase {
    /// Times as the Mac writes them, with a plain space before AM and PM.
    private static func plain(_ text: String?) -> String? { text?.replacingOccurrences(of: "\u{202F}", with: " ") }

    /// A board at 4 PM on Thursday 26 November 2026: a note in the Inbox (said by voice), three on Today (a must-do,
    /// an overdue reminder, one due later today), two upcoming, a task, two ideas, one for someday and one done.
    @MainActor
    private static func sample(_ rig: PageRig) throws -> BoardStore {
        let board = try rig.board()
        try board.capture(
            .ideas, "call the bank", due: nil,
            as: BoardCapture(stage: .inbox, source: .voice, transcript: "note down call the bank"))
        try board.add(.reminders, "pay the rent", due: PageRig.date("2026-11-26 15:50"))
        try board.add(.reminders, "call mom", due: PageRig.date("2026-11-26 16:25"))
        let passport = try board.add(.todo, "renew passport")
        try board.moveToToday(passport.id, mustDo: true)
        try board.add(.reminders, "book the dentist", due: PageRig.date("2026-11-27 09:00"))
        try board.add(.reminders, "stretch", due: PageRig.date("2026-11-28 18:00"))
        try board.add(.todo, "buy stamps")
        let sitar = try board.add(.todo, "learn the sitar")
        try board.setStage(sitar.id, .someday)
        let game = try board.add(.ideas, "a voice game")
        try board.setNotes(game.id, "For kids on long drives: a quiz about Goa and its beaches")
        try board.add(.brainstorm, "names for the app")
        let plants = try board.add(.todo, "water the plants")
        try board.setDone(plants.id, true)
        return board
    }

    @MainActor
    func testTheSidebarCountsAndEachListsRowsAndSections() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let model = rig.ideas(try Self.sample(rig))
        XCTAssertEqual(model.list, .inbox, "it opens at the Inbox while it has notes")
        let counts = model.counts
        XCTAssertEqual(
            [counts.inbox, counts.today, counts.overdue, counts.upcoming, counts.someday, counts.ideas],
            [1, 3, 1, 2, 1, 2])
        let inbox = try XCTUnwrap(model.rows.first)
        XCTAssertEqual(inbox.title, "Call the bank")
        XCTAssertTrue(inbox.triage, "an Inbox row has the triage bar")
        XCTAssertTrue(inbox.fromVoice)
        XCTAssertEqual(model.subtitle, "1 note to sort")

        model.show(.today)
        XCTAssertEqual(model.sections.map(\.title), ["Must do", "Overdue", "Today"])
        XCTAssertEqual(
            model.sections.map { $0.rows.map(\.title) }, [["Renew passport"], ["Pay the rent"], ["Call mom"]])
        XCTAssertEqual(model.rows.map { Self.plain($0.due) }, [nil, "3:50 PM", "4:25 PM"], "Today needn't say today")
        XCTAssertEqual(model.rows.map(\.overdue), [false, true, false])
        XCTAssertEqual(model.rows.map(\.mustDo), [true, false, false])
        XCTAssertEqual(model.subtitle, "3 notes · 1 overdue")
        XCTAssertFalse(model.rows.contains { $0.triage })

        model.show(.upcoming)
        XCTAssertEqual(model.sections.map(\.title), ["Tomorrow", "Sat, Nov 28"])
        XCTAssertEqual(model.rows.map { Self.plain($0.due) }, ["9:00 AM", "6:00 PM"], "the heading has the day")

        model.show(.ideas)
        XCTAssertEqual(model.sections.map(\.title), ["Ideas", "Brainstorms"])
        XCTAssertEqual(model.rows.map(\.kind), [.idea, .brainstorm])
        XCTAssertEqual(model.rows.map(\.hasNotes), [true, false])

        model.show(.someday)
        XCTAssertEqual(model.rows.map(\.title), ["Learn the sitar"])
        model.show(.done)
        XCTAssertEqual(model.rows.map(\.title), ["Water the plants"])
        XCTAssertEqual(model.rows.map(\.done), [true])
        XCTAssertNil(model.addPlaceholder, "nothing is added to Done & Archive")

        model.show(.anytime)
        XCTAssertEqual(model.addPlaceholder, "Add to Anytime…")
    }

    @MainActor
    func testTriageSortsTheSelectedInboxRowAndSelectsTheNext() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let board = try rig.board()
        let notes = try ["one", "two", "three", "four", "five", "six"].map {
            try board.capture(.ideas, $0, due: nil, as: BoardCapture())
        }
        let model = rig.ideas(board)
        XCTAssertEqual(model.rows.map(\.title), ["Six", "Five", "Four", "Three", "Two", "One"], "newest first")
        model.moveSelection(by: 1)
        XCTAssertEqual(model.selection, notes[5].id, "↓ from nothing picks the first")

        XCTAssertTrue(model.perform(.triage(.task)))
        XCTAssertEqual(board.entry(notes[5].id)?.extras.kind, .task)
        XCTAssertEqual(board.entry(notes[5].id)?.extras.stage, .anytime)
        XCTAssertEqual(board.items.first { $0.id == notes[5].id }?.list, .todo, "a task is on the to-do list")
        XCTAssertEqual(model.selection, notes[4].id, "the next row takes its place")

        model.triage(notes[4].id, .idea)
        XCTAssertEqual(board.entry(notes[4].id)?.extras.stage, .anytime)
        model.triage(notes[3].id, .brainstorm)
        XCTAssertEqual(board.entry(notes[3].id)?.extras.kind, .brainstorm)
        XCTAssertEqual(board.items.first { $0.id == notes[3].id }?.list, .brainstorm)
        model.triage(notes[2].id, .today)
        XCTAssertEqual(board.entry(notes[2].id)?.extras.stage, .today)
        model.triage(notes[1].id, .someday)
        XCTAssertEqual(board.entry(notes[1].id)?.extras.stage, .someday)
        XCTAssertEqual(model.selection, notes[0].id)
        XCTAssertTrue(model.perform(.archive))
        XCTAssertEqual(board.entry(notes[0].id)?.extras.stage, .archived)
        XCTAssertEqual(model.rows, [])
        XCTAssertNil(model.selection, "nothing left to select")
        XCTAssertEqual(model.counts.inbox, 0)
        XCTAssertEqual(model.empty.title, "Inbox is clear")
    }

    @MainActor
    func testTheKeysMapToCommands() {
        typealias M = BoardModel
        let none: M.Modifiers = []
        let command = { (key: M.Key, modifiers: M.Modifiers, field: M.Field?, inbox: Bool) in
            M.command(for: key, modifiers: modifiers, field: field, inbox: inbox)
        }
        XCTAssertEqual(command(.up, none, nil, false), .up)
        XCTAssertEqual(command(.down, none, nil, false), .down)
        XCTAssertEqual(command(.space, none, nil, false), .toggleDone)
        XCTAssertEqual(command(.enter, none, nil, false), .edit)
        XCTAssertEqual(command(.escape, none, nil, false), .close)
        XCTAssertEqual(command(.character("t"), .command, nil, false), .today)
        XCTAssertEqual(command(.character("t"), [.command, .shift], nil, false), .mustDo)
        XCTAssertEqual(command(.character("p"), .command, nil, false), .pin)
        XCTAssertEqual(command(.delete, .command, nil, false), .archive)
        XCTAssertEqual(command(.character("f"), .command, nil, false), .search)
        XCTAssertEqual(command(.character("n"), .command, nil, false), .add)
        XCTAssertEqual(command(.character("1"), .command, nil, false), .showList)
        XCTAssertEqual(command(.character("2"), .command, nil, false), .showBoard)
        XCTAssertNil(command(.delete, none, nil, false), "⌫ alone does nothing")
        XCTAssertNil(command(.character("t"), [.command, .option], nil, false), "⌥ and ⌃ are someone else's")

        XCTAssertEqual(command(.character("a"), none, nil, true), .triage(.task))
        XCTAssertEqual(command(.character("i"), none, nil, true), .triage(.idea))
        XCTAssertEqual(command(.character("b"), none, nil, true), .triage(.brainstorm))
        XCTAssertEqual(command(.character("t"), none, nil, true), .triage(.today))
        XCTAssertEqual(command(.character("s"), none, nil, true), .triage(.someday))
        XCTAssertNil(command(.character("s"), none, nil, false), "single keys sort only in the Inbox")
        XCTAssertNil(command(.character("x"), none, nil, true))

        // While a box has the keyboard, typing is the box's.
        XCTAssertNil(command(.character("s"), none, .title, true))
        XCTAssertNil(command(.space, none, .search, false))
        XCTAssertNil(command(.enter, none, .add, false), "Return adds")
        XCTAssertNil(command(.delete, .command, .notes, false), "⌘⌫ deletes text")
        XCTAssertNil(command(.character("t"), .command, .title, false))
        XCTAssertNil(command(.up, none, .notes, false), "↑ moves in the notes")
        XCTAssertEqual(command(.down, none, .search, false), .down, "↓ from the search box goes through the results")
        XCTAssertEqual(command(.escape, none, .title, false), .close)
        XCTAssertEqual(command(.character("f"), .command, .notes, false), .search)
        XCTAssertEqual(command(.character("2"), .command, .add, false), .showBoard)
    }

    @MainActor
    func testTheKeysActOnTheSelectedRow() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let board = try rig.board()
        let stamps = try board.add(.todo, "buy stamps")
        let bills = try board.add(.todo, "pay the bills")
        let model = rig.ideas(board)
        model.show(.anytime)
        XCTAssertFalse(model.perform(.toggleDone), "nothing selected")
        XCTAssertTrue(model.perform(.up))
        XCTAssertEqual(model.selection, stamps.id, "↑ from nothing picks the last")
        model.perform(.up)
        XCTAssertEqual(model.selection, bills.id)
        model.perform(.up)
        XCTAssertEqual(model.selection, bills.id, "it stops at the top")

        model.perform(.pin)
        XCTAssertEqual(board.entry(bills.id)?.extras.pinned, true)
        model.perform(.today)
        XCTAssertEqual(board.entry(bills.id)?.extras.stage, .today)
        XCTAssertEqual(model.selection, bills.id, "it stays in its place, so ⌘T can undo it")
        XCTAssertEqual(model.rows.first?.onToday, true)
        model.perform(.today)
        XCTAssertEqual(board.entry(bills.id)?.extras.stage, .anytime, "⌘T again takes it off Today")
        model.perform(.mustDo)
        XCTAssertEqual(board.entry(bills.id)?.extras.mustDo, true)
        XCTAssertEqual(board.entry(bills.id)?.extras.stage, .today)

        model.select(stamps.id)
        model.perform(.toggleDone)
        XCTAssertEqual(board.items.first { $0.id == stamps.id }?.done, true)
        XCTAssertEqual(
            model.rows.first { $0.id == stamps.id }?.done, true, "a note ticked here stays, struck through")
        model.perform(.toggleDone)
        XCTAssertEqual(board.items.first { $0.id == stamps.id }?.done, false, "Space again opens it again")
        model.perform(.toggleDone)
        model.show(.today)
        model.show(.anytime)
        XCTAssertEqual(model.rows, [], "gone once the list changes")

        model.show(.today)
        model.moveSelection(by: 1)
        model.perform(.archive)
        XCTAssertEqual(board.entry(bills.id)?.extras.stage, .archived)
        model.show(.done)
        XCTAssertTrue(model.rows.contains { $0.id == bills.id && $0.archived }, "archived notes are in Done & Archive")
        model.select(bills.id)
        model.perform(.archive)
        XCTAssertEqual(board.entry(bills.id)?.extras.stage, .anytime, "⌘⌫ on an archived note takes it out")

        XCTAssertTrue(model.perform(.close))
        XCTAssertNil(model.selection, "Esc lets go of the selection")
        XCTAssertFalse(model.perform(.close), "then Esc is someone else's")
        model.perform(.showBoard)
        XCTAssertEqual(model.mode, .board)
        model.perform(.showList)
        XCTAssertEqual(model.mode, .list)
        model.perform(.search)
        XCTAssertEqual(model.focusRequest?.field, .search)
        XCTAssertFalse(model.perform(.add), "Done & Archive has no Add box")
        model.show(.inbox)
        model.perform(.add)
        XCTAssertEqual(model.focusRequest?.field, .add)
    }

    @MainActor
    func testChangingListsEmptiesTheSearchAndTheSelection() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let model = rig.ideas(try Self.sample(rig))
        model.moveSelection(by: 1)
        model.query = "mom"
        XCTAssertTrue(model.searching)
        XCTAssertEqual(model.rows.map(\.title), ["Call mom"])
        XCTAssertEqual(model.rows.first?.place, "Today")
        XCTAssertEqual(Self.plain(model.rows.first?.due), "Today, 4:25 PM", "search results say the day")
        XCTAssertEqual(model.subtitle, "1 note found")
        model.show(.someday)
        XCTAssertEqual(model.query, "")
        XCTAssertNil(model.selection)
        XCTAssertEqual(model.list, .someday)
        model.planning = true
        model.show(.today)
        XCTAssertFalse(model.planning, "Plan your day closes")
    }

    @MainActor
    func testSearchSaysWhereAndWhyItMatched() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let model = rig.ideas(try Self.sample(rig))
        model.query = "goa beaches"
        XCTAssertEqual(model.rows.map(\.title), ["A voice game"])
        XCTAssertEqual(model.rows.first?.match, "Notes: …drives: a quiz about Goa and its beaches")
        XCTAssertEqual(model.rows.first?.place, "Anytime")
        model.query = "note down"
        XCTAssertEqual(model.rows.map(\.title), ["Call the bank"])
        XCTAssertEqual(model.rows.first?.match, "Said: “note down call the bank”")
        XCTAssertEqual(model.rows.first?.place, "Inbox")
        XCTAssertFalse(model.rows.first?.triage ?? true, "no triage bar in search results")
        model.query = "plants"
        XCTAssertEqual(model.rows.first?.place, "Done", "done notes are found too")
        XCTAssertNil(model.rows.first?.match, "the title shows why")
        model.query = "zzz"
        XCTAssertEqual(model.rows, [])
        XCTAssertEqual(model.empty.title, "No matches")
        XCTAssertEqual(BoardModel.snippet("a\nb", ["q"]), "a b")
    }

    @MainActor
    func testTheFilterNarrowsTheList() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let board = try Self.sample(rig)
        let model = rig.ideas(board)
        model.show(.anytime)
        XCTAssertEqual(model.rows.count, 3)
        model.filter.kinds = [.task]
        XCTAssertEqual(model.rows.map(\.title), ["Buy stamps"])
        model.filter = BoardFilter(pinnedOnly: true)
        XCTAssertEqual(model.rows, [])
        XCTAssertEqual(model.empty.title, "Nothing matches the filter")
        let stamps = try XCTUnwrap(board.items.first { $0.text == "Buy stamps" })
        model.setPinned(stamps.id, true)
        XCTAssertEqual(model.rows.map(\.title), ["Buy stamps"])
        XCTAssertEqual(model.rows.first?.pinned, true)
        model.filter = .all
        XCTAssertEqual(model.rows.first?.title, "Buy stamps", "pinned first")
    }

    @MainActor
    func testTheAddBoxAddsToTheOpenList() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let board = try rig.board()
        let model = rig.ideas(board)
        let added = { (list: BoardSmartList, text: String) -> BoardEntry? in
            model.show(list)
            model.adding = text
            model.add()
            XCTAssertEqual(model.adding, "")
            return board.entries.first { $0.item.text.hasPrefix(text.prefix(4).capitalized) }
        }
        let inbox = try XCTUnwrap(added(.inbox, "call the bank"))
        XCTAssertEqual(inbox.extras.stage, .inbox)
        XCTAssertEqual(inbox.extras.source, .typed)
        XCTAssertEqual(model.selection, inbox.id, "the new note is selected")
        let today = try XCTUnwrap(added(.today, "renew passport"))
        XCTAssertEqual(today.extras.stage, .today)
        XCTAssertEqual(today.extras.kind, .task)
        let upcoming = try XCTUnwrap(added(.upcoming, "pay the rent tomorrow at 5 pm"))
        XCTAssertEqual(upcoming.item.text, "Pay the rent")
        XCTAssertEqual(upcoming.item.due, PageRig.date("2026-11-27 17:00"))
        let morning = try XCTUnwrap(added(.upcoming, "water the plants"))
        XCTAssertEqual(morning.item.due, PageRig.date("2026-11-27 09:00"), "no time named: tomorrow at 9 AM")
        let someday = try XCTUnwrap(added(.someday, "learn the sitar"))
        XCTAssertEqual(someday.extras.stage, .someday)
        let idea = try XCTUnwrap(added(.ideas, "voice game for kids"))
        XCTAssertEqual(idea.extras.kind, .idea)
        XCTAssertEqual(idea.extras.stage, .anytime)
        model.adding = "   "
        model.add()
        XCTAssertEqual(board.items.count, 6, "nothing for a blank box")
    }

    @MainActor
    func testANoteOpensInPlaceAndSavesWhenItCloses() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let board = try rig.board()
        let note = try board.add(.todo, "renew passport")
        let model = rig.ideas(board)
        model.show(.anytime)
        model.select(note.id)
        model.perform(.edit)
        XCTAssertEqual(model.editing, note.id)
        XCTAssertEqual(model.editText, "Renew passport")
        XCTAssertEqual(model.focusRequest?.field, .title)
        model.editText = "renew passport before March"
        model.editNotes = "Photos from the studio on MG Road"
        model.setStage(note.id, .someday)
        XCTAssertEqual(model.rows.map(\.id), [note.id], "it stays while it's open, though it's in Someday now")
        model.setDue(note.id, PageRig.date("2026-11-30 10:00"))
        XCTAssertEqual(board.items.first?.due, PageRig.date("2026-11-30 10:00"))
        model.focused = .title
        XCTAssertTrue(model.perform(.close), "Esc closes it")
        XCTAssertNil(model.editing)
        XCTAssertEqual(board.items.first?.text, "Renew passport before March")
        XCTAssertEqual(board.entry(note.id)?.extras.notes, "Photos from the studio on MG Road")
        XCTAssertEqual(model.rows, [], "closed, it goes where it belongs")
        XCTAssertEqual(model.focusRequest?.field, nil, "the keyboard goes back to the rows")

        model.show(.upcoming)
        model.beginEdit(note.id)
        model.editText = "  "
        model.editNotes = ""
        model.setDue(note.id, nil)
        model.finishEdit(save: true)
        XCTAssertEqual(board.items.first?.text, "Renew passport before March", "a blank title isn't saved")
        XCTAssertNil(board.entry(note.id)?.extras.notes, "emptied notes are removed")
        XCTAssertNil(board.items.first?.due)

        model.show(.someday)
        model.beginEdit(note.id)
        model.editText = "never mind"
        model.finishEdit(save: false)
        XCTAssertEqual(board.items.first?.text, "Renew passport before March")
        XCTAssertEqual(Self.plain(model.info(try XCTUnwrap(board.entry(note.id)))), "Added Thu, Nov 26, 4:00 PM")
    }

    @MainActor
    func testADraggedNoteTakesTheColumnsStageOrKindOrTheListItsDroppedOn() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let board = try rig.board()
        let call = try board.capture(.ideas, "call the bank", due: nil, as: BoardCapture())
        let game = try board.add(.ideas, "a voice game")
        let model = rig.ideas(board)
        model.mode = .board
        XCTAssertEqual(model.columns.map(\.title), ["Inbox", "Today", "Anytime", "Someday"])
        XCTAssertEqual(model.columns.map { $0.rows.map(\.title) }, [["Call the bank"], [], [], []])
        XCTAssertFalse(model.drop(nil, on: .stage(.today)), "nothing to read")
        XCTAssertFalse(model.drop("Goa beaches", on: .stage(.today)), "text dragged in from another app")
        XCTAssertFalse(model.drop("Goa beaches", on: BoardSmartList.done))
        XCTAssertEqual(board.entry(call.id)?.extras.stage, .inbox, "nothing moved")
        model.dragBegan(call.id)
        XCTAssertTrue(model.drop(call.id, on: .stage(.someday)))
        XCTAssertEqual(board.entry(call.id)?.extras.stage, .someday)

        model.show(.ideas)
        model.grouping = .kind
        XCTAssertEqual(model.columns.map(\.title), ["Idea", "Brainstorm", "Task"])
        model.drop(game.id, on: .kind(.brainstorm))
        XCTAssertEqual(board.entry(game.id)?.extras.kind, .brainstorm)
        XCTAssertEqual(model.columns[1].rows.map(\.title), ["A voice game"])

        XCTAssertTrue(model.drop(game.id, on: BoardSmartList.today))
        XCTAssertEqual(board.entry(game.id)?.extras.stage, .today)
        XCTAssertFalse(model.drop(call.id, on: BoardSmartList.upcoming), "Upcoming goes by due times")
        model.drop(call.id, on: BoardSmartList.done)
        XCTAssertEqual(board.items.first { $0.id == call.id }?.done, true)
    }

    /// A dragged note carries its id as text only this app can read; a drop reads it back.
    @MainActor
    func testADraggedNoteCarriesItsIDForTheDrop() {
        let provider = BoardModel.dragItem("abc123")
        let read = expectation(description: "read")
        var found: String?
        XCTAssertTrue(BoardModel.droppedID([provider]) { (id: String?) in
            found = id
            read.fulfill()
        })
        wait(for: [read], timeout: 2)
        XCTAssertEqual(found, "abc123")
        XCTAssertFalse(BoardModel.droppedID([NSItemProvider()]) { _ in XCTFail("nothing to read") })
    }

    @MainActor
    func testAReminderMissedWhileJarvisWasntRunningSaysSo() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let board = try rig.board()
        let rent = try board.add(.reminders, "pay the rent", due: PageRig.date("2026-11-26 09:00"))
        let gym = try board.add(.reminders, "gym", due: PageRig.date("2026-11-26 10:00"))
        try board.markNotified(rent.id, missed: true)
        try board.markNotified(gym.id, missed: false)
        let model = rig.ideas(board)
        model.show(.today)
        let rows = Dictionary(uniqueKeysWithValues: model.rows.map { ($0.id, $0) })
        XCTAssertEqual(rows[rent.id]?.missed, true)
        XCTAssertTrue(rows[rent.id]?.accessibility.contains("missed") == true)
        XCTAssertEqual(rows[gym.id]?.missed, false, "shown on time, just overdue now")
        XCTAssertEqual(rows[gym.id]?.overdue, true)
    }

    @MainActor
    func testSnoozePutsTheDueTimeOff() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let board = try rig.board()
        let call = try board.add(.reminders, "call mom", due: PageRig.date("2026-11-26 15:50"))
        try board.markNotified(call.id)
        try board.moveToToday(call.id)
        let model = rig.ideas(board)
        let due = { board.items.first { $0.id == call.id }?.due }
        model.snooze(call.id, .tenMinutes)
        XCTAssertEqual(due(), PageRig.date("2026-11-26 16:10"), "from now, not from the old time")
        XCTAssertEqual(board.items.first?.notified, false, "it reminds again")
        model.snooze(call.id, .oneHour)
        XCTAssertEqual(due(), PageRig.date("2026-11-26 17:00"))
        XCTAssertEqual(board.entry(call.id)?.extras.stage, .today)
        model.snooze(call.id, .tomorrowMorning)
        XCTAssertEqual(due(), PageRig.date("2026-11-27 09:00"))
        XCTAssertEqual(board.entry(call.id)?.extras.stage, .anytime, "off Today: it's back tomorrow by its time")
    }

    @MainActor
    func testTheBrainsSuggestionIsOnlyAppliedWhenAccepted() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let board = try rig.board()
        let note = try board.capture(.ideas, "goa flights and hotel", due: nil, as: BoardCapture())
        let other = try board.capture(.ideas, "dentist", due: nil, as: BoardCapture())
        try board.setSuggestion(
            note.id, BoardSuggestion(kind: .task, stage: .today, split: ["Book Goa flights", "Book the hotel"]))
        try board.setSuggestion(other.id, BoardSuggestion(title: "Book the dentist", kind: .task))
        let model = rig.ideas(board)
        let row = { (id: String) in model.rows.first { $0.id == id } }
        XCTAssertEqual(row(note.id)?.suggestion?.summary, "Task · Today · Split into 2")
        XCTAssertEqual(row(note.id)?.suggestion?.parts, ["Book Goa flights", "Book the hotel"])
        XCTAssertEqual(row(other.id)?.suggestion?.summary, "Task · “Book the dentist”")

        model.rejectSuggestion(other.id)
        XCTAssertNil(row(other.id)?.suggestion, "rejected: the chip goes")
        XCTAssertEqual(board.entry(other.id)?.extras.kind, .idea, "and nothing changed")
        model.acceptSuggestion(note.id, parts: IndexSet(integer: 0))
        XCTAssertEqual(board.items.first { $0.id == note.id }?.text, "Book Goa flights")
        XCTAssertEqual(board.entry(note.id)?.extras.stage, .today)
        XCTAssertEqual(board.items.count, 2, "only the part accepted")
    }

    @MainActor
    func testAVoiceCommandOpensTheListThatAnswersIt() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let empty = try rig.board()
        let views = { BoardViews(empty.entries, now: rig.now.value, timeZone: rig.timeZone) }
        XCTAssertEqual(BoardModel.smartList(for: nil, views: views()), .today, "an empty Inbox: Today")
        XCTAssertEqual(BoardModel.smartList(for: .reminders, views: views()), .today)
        XCTAssertEqual(BoardModel.smartList(for: .ideas, views: views()), .ideas)
        XCTAssertEqual(BoardModel.smartList(for: .brainstorm, views: views()), .ideas)
        try empty.add(.reminders, "stretch", due: PageRig.date("2026-11-28 18:00"))
        XCTAssertEqual(BoardModel.smartList(for: .reminders, views: views()), .upcoming, "nothing timed today")
        try empty.add(.todo, "buy stamps")
        XCTAssertEqual(BoardModel.smartList(for: .todo, views: views()), .anytime, "nothing on Today")
        try empty.add(.reminders, "call mom", due: PageRig.date("2026-11-26 17:00"))
        XCTAssertEqual(BoardModel.smartList(for: .reminders, views: views()), .today)
        XCTAssertEqual(BoardModel.smartList(for: .todo, views: views()), .today)
        try empty.capture(.ideas, "call the bank", due: nil, as: BoardCapture())
        XCTAssertEqual(BoardModel.smartList(for: nil, views: views()), .inbox)

        let model = rig.ideas(empty)
        let window = WindowModel(
            home: rig.home(board: nil), settings: rig.settings(), help: HelpModel(keys: KeyNames()), board: model)
        model.show(.someday)
        model.query = "stamps"
        window.showBoard(.reminders)
        XCTAssertEqual(window.page, .ideas)
        XCTAssertEqual(window.boardList, .reminders)
        XCTAssertEqual(model.list, .today, "“show my reminders”")
        XCTAssertEqual(model.query, "", "the search gives way")
        XCTAssertEqual(model.glowing, .today, "lit up")
        XCTAssertEqual(rig.later.map(\.seconds), [1.8])
        window.showBoard(.ideas)
        XCTAssertEqual(model.list, .ideas)
        XCTAssertEqual(model.glowing, .ideas)
        rig.runLater()
        XCTAssertNil(model.glowing, "the first glow's end doesn't cut the second short; the second's ends it")
        window.showBoard(nil)
        XCTAssertEqual(model.list, .inbox, "“show my board”: the Inbox while it has notes")
        window.show(.home)
        window.show(.ideas)
        XCTAssertEqual(model.list, .inbox, "the window's sidebar opens the board where it was")
        XCTAssertNil(window.boardList)
    }

    @MainActor
    func testAChangeTheBoardCantSaveIsReported() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        // board.json's folder can't be made: a file has its name.
        let file = rig.folder.file("not-a-folder")
        TestFiles.write(file, "")
        let now = rig.now
        let board = try BoardStore(
            path: (file as NSString).appendingPathComponent("board.json"), clock: { now.value },
            timeZone: rig.timeZone)
        let model = rig.ideas(board)
        model.show(.inbox)
        model.adding = "a voice game"
        model.add()
        XCTAssertEqual(rig.reports.count, 1)
        XCTAssertTrue(rig.reports.first?.hasPrefix("Something went wrong: ") == true, rig.reports.first ?? "")
        XCTAssertEqual(model.rows.map(\.title), ["A voice game"], "the board keeps it in memory")
    }

    /// The page's keys come from the window's key-downs: the arrows, Space, Return, Esc and ⌫ by their key codes,
    /// letters as typed (lowercased), and the modifiers that matter; a key the page takes acts on it, unless a text box
    /// has the keyboard.
    @MainActor
    func testAKeyDownIsReadAsThePagesKey() throws {
        let event = { (code: UInt16, characters: String, flags: NSEvent.ModifierFlags) in
            try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                    keyCode: code))
        }
        XCTAssertEqual(BoardKeyMonitor.key(try event(126, "", [])), .up)
        XCTAssertEqual(BoardKeyMonitor.key(try event(125, "", [])), .down)
        XCTAssertEqual(BoardKeyMonitor.key(try event(49, " ", [])), .space)
        XCTAssertEqual(BoardKeyMonitor.key(try event(36, "\r", [])), .enter)
        XCTAssertEqual(BoardKeyMonitor.key(try event(53, "\u{1b}", [])), .escape)
        XCTAssertEqual(BoardKeyMonitor.key(try event(51, "\u{7f}", [])), .delete)
        XCTAssertEqual(BoardKeyMonitor.key(try event(17, "T", [.shift, .command])), .character("t"))
        XCTAssertEqual(BoardKeyMonitor.modifiers([.shift, .command, .capsLock]), [.shift, .command])

        let rig = PageRig()
        defer { rig.folder.remove() }
        let board = try rig.board()
        let note = try board.capture(.ideas, "call the bank", due: nil, as: BoardCapture())
        let model = rig.ideas(board)
        XCTAssertTrue(BoardKeyMonitor.route(try event(125, "", []), to: model, responder: nil), "↓ is the page's")
        XCTAssertEqual(model.selection, note.id)
        let box = NSTextView()
        model.focused = .add
        XCTAssertFalse(BoardKeyMonitor.route(try event(1, "s", []), to: model, responder: box), "typed in the box")
        XCTAssertEqual(board.entry(note.id)?.extras.stage, .inbox)
        model.focused = nil
        XCTAssertFalse(
            BoardKeyMonitor.route(try event(1, "s", []), to: model, responder: box), "a box the page doesn't know")
        XCTAssertFalse(BoardKeyMonitor.route(try event(122, "", []), to: model, responder: nil), "F1 isn't the page's")
        XCTAssertTrue(BoardKeyMonitor.route(try event(1, "s", []), to: model, responder: nil))
        XCTAssertEqual(board.entry(note.id)?.extras.stage, .someday, "S: Someday")
    }
}
