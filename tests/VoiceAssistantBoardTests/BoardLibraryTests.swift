import XCTest
@testable import VoiceAssistantBoard

/// board-extras.json: what the Mac keeps about each note beyond board.json, the first run's migration, and the
/// store's operations on it (the Idea Board revamp).
final class BoardLibraryTests: XCTestCase {
    // Thursday 2026-12-03 10:00 (+05:30)
    private let now = moment(2026, 12, 3, 10)
    private var folder: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("library-\(BoardItem.newId())").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: folder)
        super.tearDown()
    }

    private var boardPath: String { folder + "/board.json" }
    private var extrasPath: String { folder + "/board-extras.json" }
    private var files: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted() }

    private func store(at date: Date? = nil) throws -> BoardStore {
        let clock = date ?? now
        return try BoardStore(path: boardPath, extrasPath: extrasPath, clock: { clock }, timeZone: india)
    }

    private func memoryStore() throws -> BoardStore {
        let clock = now
        return try BoardStore(path: nil, clock: { clock }, timeZone: india)
    }

    private let windowsBoard = """
        {
          "version": 1,
          "items": [
            { "id": "a1", "list": "Ideas", "text": "Voice game", "created": "2026-11-01T09:00:00+05:30",
              "due": null, "done": false, "notified": false, "order": 0 },
            { "id": "b2", "list": "Brainstorm", "text": "Pricing", "created": "2026-11-02T09:00:00+05:30",
              "due": null, "done": false, "notified": false, "order": 0 },
            { "id": "c3", "list": "Todo", "text": "Renew passport", "created": "2026-11-03T09:00:00+05:30",
              "due": null, "done": true, "notified": false, "order": 0 },
            { "id": "d4", "list": "Reminders", "text": "Call mom", "created": "2026-11-04T09:00:00+05:30",
              "due": "2026-12-04T17:00:00+05:30", "done": false, "notified": false, "order": 0 }
          ]
        }
        """

    // MARK: The file

    func testExtrasRoundTripEveryField() throws {
        let board = try store()
        let item = try board.capture(
            .todo, "Book flights", due: nil,
            as: BoardCapture(
                stage: .inbox, source: .dictation, transcript: "book flights to goa", notes: "Window seat"))
        try board.moveToToday(item.id, mustDo: true)
        try board.pin(item.id)
        let suggestion = BoardSuggestion(
            title: "Book Goa flights", kind: .task, stage: .today, due: moment(2026, 12, 5, 9), split: ["A", "B"],
            duplicateOf: "x", notes: "Summary", rejected: true)
        try board.setSuggestion(item.id, suggestion)

        let again = try XCTUnwrap(try store().entry(item.id))
        XCTAssertEqual(again.item, board.items.first)
        XCTAssertEqual(again.extras.kind, .task)
        XCTAssertEqual(again.extras.stage, .today)
        XCTAssertEqual(again.extras.todayDate, BoardDay(year: 2026, month: 12, day: 3))
        XCTAssertTrue(again.extras.mustDo)
        XCTAssertTrue(again.extras.pinned)
        XCTAssertEqual(again.extras.notes, "Window seat")
        XCTAssertEqual(again.extras.transcript, "book flights to goa")
        XCTAssertEqual(again.extras.source, .dictation)
        XCTAssertEqual(again.extras.suggestion, suggestion)
        XCTAssertEqual(again.extras, try XCTUnwrap(board.entry(item.id)).extras)
        XCTAssertTrue(try fileText(extrasPath).contains(#""todayDate" : "2026-12-03""#))
    }

    func testBoardJSONGetsNoNewFields() throws {
        try writeFile(windowsBoard, to: boardPath)
        let board = try store()
        try board.pin("a1")
        try board.setNotes("a1", "Long notes")
        try board.moveToToday("d4", mustDo: true)
        let written = try fileText(boardPath)
        for field in ["pinned", "notes", "stage", "kind", "mustDo", "todayDate"] {
            XCTAssertFalse(written.contains(field), field)
        }

        // Extras alone don't rewrite board.json: what Windows wrote stays as it was.
        XCTAssertEqual(written, windowsBoard)
    }

    func testUnreadableExtrasAreKeptAsideAndDerivedAgain() throws {
        try writeFile(windowsBoard, to: boardPath)
        try writeFile(#"{ "version": 1, "items": { "a1": { "pinned": true }, } }"#, to: extrasPath)
        let board = try store()
        XCTAssertEqual(unreadableCopies(of: extrasPath).count, 1)
        XCTAssertEqual(board.entries.map(\.extras.stage), [.anytime, .anytime, .anytime, .anytime])
        XCTAssertEqual(board.entries.map(\.extras.pinned), [false, false, false, false])
        XCTAssertTrue(files.contains("board-backup-2026-12-03.json"))
        XCTAssertEqual(try BoardExtrasFile.read(Data(try fileText(extrasPath).utf8), localZone: india).count, 4)
    }

    func testUnknownValuesAndOrphansAreDropped() throws {
        try writeFile(windowsBoard, to: boardPath)
        try writeFile(
            """
            { "version": 1, "items": {
              "a1": { "kind": "task", "stage": "later", "pinned": 1, "source": "telepathy" },
              "gone": { "stage": "today", "pinned": true }
            } }
            """, to: extrasPath)
        let board = try store()
        let a1 = try XCTUnwrap(board.entry("a1")).extras
        // The kind is the list's; an unknown stage or source reads as missing; only true is true.
        XCTAssertEqual(a1, BoardExtras(kind: .idea, stage: .anytime))
        // Notes with no extras came from elsewhere: the Inbox.
        XCTAssertEqual(board.entry("b2")?.extras.stage, .inbox)
        XCTAssertNil(board.entries.first { $0.id == "gone" })

        try board.pin("a1")
        let saved = try BoardExtrasFile.read(Data(try fileText(extrasPath).utf8), localZone: india)
        XCTAssertEqual(Set(saved.keys), ["a1", "b2", "c3", "d4"])
        try board.remove("a1")
        XCTAssertNil(try BoardExtrasFile.read(Data(try fileText(extrasPath).utf8), localZone: india)["a1"])
    }

    // MARK: Migration

    func testFirstRunBacksUpTheBoardAndDerivesExtras() throws {
        try writeFile(windowsBoard, to: boardPath)
        let board = try store()
        XCTAssertEqual(files, ["board-backup-2026-12-03.json", "board-extras.json", "board.json"])
        XCTAssertEqual(try fileText(folder + "/board-backup-2026-12-03.json"), windowsBoard)
        XCTAssertEqual(try fileText(boardPath), windowsBoard)
        XCTAssertEqual(board.entries.map(\.extras.kind), [.idea, .brainstorm, .task, .task])
        XCTAssertEqual(board.entries.map(\.extras.stage), [.anytime, .anytime, .anytime, .anytime])
        // Ids, text, times, done and the rest are untouched.
        XCTAssertEqual(board.items.map(\.id), ["a1", "b2", "c3", "d4"])
        XCTAssertEqual(board.items.map(\.done), [false, false, true, false])
        XCTAssertEqual(board.items.last?.due, moment(2026, 12, 4, 17))

        // Once: the next run reads the extras and makes no new backup, even on another day.
        try board.pin("a1")
        let later = try store(at: moment(2026, 12, 9, 10))
        XCTAssertEqual(files, ["board-backup-2026-12-03.json", "board-extras.json", "board.json"])
        XCTAssertEqual(later.entry("a1")?.extras.pinned, true)
    }

    func testAFreshInstallWritesNothingUntilTheFirstNote() throws {
        let board = try store()
        XCTAssertEqual(files, [])
        try board.add(.ideas, "First")
        XCTAssertEqual(files, ["board-extras.json", "board.json"])
    }

    func testAnUnreadableBoardKeepsItsExtrasAside() throws {
        try writeFile("{ not json", to: boardPath)
        try writeFile(#"{ "version": 1, "items": { "a1": { "stage": "someday" } } }"#, to: extrasPath)
        let board = try store()
        XCTAssertEqual(board.items, [])
        XCTAssertEqual(unreadableCopies(of: boardPath).count + unreadableCopies(of: extrasPath).count, 2)
        XCTAssertFalse(files.contains { $0.hasPrefix("board-backup") })
    }

    func testAnUnwritableFolderStillOpensTheBoard() throws {
        try writeFile(windowsBoard, to: boardPath)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        var logged: [String] = []
        let clock = now
        let board = try BoardStore(
            path: boardPath, extrasPath: extrasPath, clock: { clock }, timeZone: india, log: { logged.append($0) })
        XCTAssertEqual(board.items.map(\.id), ["a1", "b2", "c3", "d4"])
        XCTAssertEqual(board.entries.map(\.extras.stage), [.anytime, .anytime, .anytime, .anytime])
        XCTAssertEqual(files, ["board.json"])
        XCTAssertEqual(logged.count, 2, "\(logged)")

        // A change can't be saved either (and says so), but stays in memory; once the folder can be written, the next
        // change saves the extras and makes the backup.
        XCTAssertThrowsError(try board.pin("a1"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        try board.pin("b2")
        XCTAssertEqual(files, ["board-backup-2026-12-03.json", "board-extras.json", "board.json"])
        XCTAssertEqual(try fileText(folder + "/board-backup-2026-12-03.json"), windowsBoard)
        XCTAssertEqual(try store().entries.map(\.extras.pinned), [true, true, false, false])
    }

    func testUnreadableExtrasThatCantBeKeptAsideStillOpen() throws {
        try writeFile(windowsBoard, to: boardPath)
        try writeFile("{ not json", to: extrasPath)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        var logged: [String] = []
        let board = try BoardStore(
            path: boardPath, extrasPath: extrasPath, timeZone: india, log: { logged.append($0) })
        XCTAssertEqual(board.entries.count, 4)
        XCTAssertTrue(logged.contains { $0.contains("kept aside") }, "\(logged)")
    }

    // MARK: Operations

    func testOperationsNotifyAndLeaveOtherFieldsAlone() throws {
        let board = try memoryStore()
        var changes = 0
        board.onChange { changes += 1 }
        let item = try board.add(.ideas, "Voice game")
        try board.setNotes(item.id, "  ")
        XCTAssertNil(board.entry(item.id)?.extras.notes)
        try board.setNotes(item.id, "Kids guess animal sounds")
        try board.setTitle(item.id, "voice game for kids.")
        try board.pin(item.id)
        try board.setStage(item.id, .someday)
        XCTAssertEqual(changes, 6)
        let entry = try XCTUnwrap(board.entry(item.id))
        XCTAssertEqual(entry.item.text, "Voice game for kids")
        XCTAssertEqual(entry.extras.notes, "Kids guess animal sounds")
        XCTAssertTrue(entry.extras.pinned)
        XCTAssertEqual(entry.extras.stage, .someday)
        XCTAssertEqual(entry.item.created, item.created)
        try board.unpin(item.id)
        XCTAssertEqual(board.entry(item.id)?.extras.pinned, false)
    }

    func testSetKindMovesTheNoteToItsList() throws {
        let board = try memoryStore()
        let item = try board.add(.ideas, "Renew passport")
        try board.setKind(item.id, .task)
        XCTAssertEqual(board.entry(item.id)?.item.list, .todo)
        XCTAssertEqual(board.entry(item.id)?.extras.kind, .task)
        try board.setKind(item.id, .brainstorm)
        XCTAssertEqual(board.entry(item.id)?.item.list, .brainstorm)

        let reminder = try board.add(.ideas, "Call mom", due: moment(2026, 12, 4, 17))
        try board.setKind(reminder.id, .task)
        XCTAssertEqual(board.entry(reminder.id)?.item.list, .reminders)

        // Moving a note to another list (dragging it) changes its kind too.
        try board.move(reminder.id, to: .ideas)
        XCTAssertEqual(board.entry(reminder.id)?.extras.kind, .idea)
    }

    func testTodayKeepsItsDayAndMustDo() throws {
        var clock = now
        let board = try BoardStore(path: nil, clock: { clock }, timeZone: india)
        let item = try board.add(.todo, "Pay rent")
        try board.moveToToday(item.id, mustDo: true)
        XCTAssertEqual(board.entry(item.id)?.extras.todayDate, BoardDay(year: 2026, month: 12, day: 3))
        XCTAssertEqual(board.entry(item.id)?.extras.mustDo, true)

        // Again the next day: still from the day it was put there.
        clock = moment(2026, 12, 4, 9)
        try board.setStage(item.id, .today)
        XCTAssertEqual(board.entry(item.id)?.extras.todayDate, BoardDay(year: 2026, month: 12, day: 3))
        XCTAssertEqual(board.entry(item.id)?.extras.mustDo, true)

        try board.setStage(item.id, .anytime)
        XCTAssertNil(board.entry(item.id)?.extras.todayDate)
        XCTAssertEqual(board.entry(item.id)?.extras.mustDo, false)
    }

    func testArchiveAndDoneSetWhenItClosed() throws {
        var clock = now
        let board = try BoardStore(path: nil, clock: { clock }, timeZone: india)
        let item = try board.add(.todo, "Old plan")
        try board.archive(item.id)
        XCTAssertEqual(board.entry(item.id)?.extras.stage, .archived)
        XCTAssertEqual(board.entry(item.id)?.extras.closedAt, now)
        try board.unarchive(item.id)
        XCTAssertEqual(board.entry(item.id)?.extras.stage, .anytime)
        XCTAssertNil(board.entry(item.id)?.extras.closedAt)

        clock = moment(2026, 12, 3, 11)
        try board.completeMatching("old plan")
        XCTAssertEqual(board.entry(item.id)?.extras.closedAt, clock)
        try board.setDone(item.id, false)
        XCTAssertNil(board.entry(item.id)?.extras.closedAt)
    }

    func testSnoozeUntilMovesTheDueTime() throws {
        let board = try memoryStore()
        let item = try board.add(.reminders, "Call mom", due: moment(2026, 12, 3, 9))
        try board.markNotified(item.id)
        try board.moveToToday(item.id)
        try board.snooze(item.id, until: moment(2026, 12, 3, 11))
        XCTAssertEqual(board.entry(item.id)?.item.due, moment(2026, 12, 3, 11))
        XCTAssertEqual(board.entry(item.id)?.item.notified, false)
        XCTAssertEqual(board.entry(item.id)?.extras.stage, .today)

        // To a later day it leaves Today, and comes back by its due time.
        try board.snooze(item.id, until: moment(2026, 12, 4, 9))
        XCTAssertEqual(board.entry(item.id)?.extras.stage, .anytime)
    }

    func testSplitMakesNotesBelowTheOriginal() throws {
        let board = try memoryStore()
        let other = try board.add(.todo, "Other")
        let item = try board.capture(
            .todo, "Book flights and hotel", due: nil,
            as: BoardCapture(stage: .inbox, source: .voice, transcript: "book flights and hotel"))
        try board.pin(item.id)
        try board.setNotes(item.id, "Goa trip")
        let parts = try board.split(item.id, into: ["Book flights", " ", "book hotel."])
        XCTAssertEqual(parts.map(\.text), ["Book flights", "Book hotel"])
        XCTAssertEqual(parts.first?.id, item.id)
        let open = BoardStore.arrange(board.items.filter { $0.list == .todo }, .todo).map(\.text)
        XCTAssertEqual(open, ["Book flights", "Book hotel", "Other"])
        let made = try XCTUnwrap(board.entry(parts[1].id)).extras
        XCTAssertEqual(made.stage, .inbox)
        XCTAssertEqual(made.transcript, "book flights and hotel")
        XCTAssertEqual(made.source, .voice)
        XCTAssertFalse(made.pinned)
        XCTAssertNil(made.notes)
        XCTAssertEqual(board.entry(item.id)?.extras.notes, "Goa trip")
        XCTAssertEqual(board.entry(other.id)?.item.text, "Other")
        XCTAssertEqual(try board.split(item.id, into: ["  "]).map(\.text), ["Book flights"])
    }

    func testSplittingAShownReminderDoesntShowItAgain() throws {
        let board = try memoryStore()
        let item = try board.add(.reminders, "Call mom and dad", due: moment(2026, 12, 3, 9))
        try board.markNotified(item.id)
        let parts = try board.split(item.id, into: ["Call mom", "Call dad"])
        XCTAssertEqual(parts.map(\.notified), [true, true])
        XCTAssertEqual(board.dueReminders(), [])
    }

    func testAcceptingASuggestionAppliesIt() throws {
        let board = try memoryStore()
        let item = try board.capture(.ideas, "goa flights", due: nil, as: BoardCapture())
        try board.setSuggestion(
            item.id,
            BoardSuggestion(title: "Book Goa flights", kind: .task, stage: .today, due: moment(2026, 12, 5, 9),
                            notes: "Cheapest on Tuesdays"))
        let result = try board.acceptSuggestion(item.id)
        XCTAssertEqual(result.map(\.text), ["Book Goa flights"])
        let entry = try XCTUnwrap(board.entry(item.id))
        XCTAssertEqual(entry.item.list, .reminders)
        XCTAssertEqual(entry.item.due, moment(2026, 12, 5, 9))
        XCTAssertEqual(entry.extras.kind, .task)
        XCTAssertEqual(entry.extras.stage, .today)
        XCTAssertEqual(entry.extras.notes, "Cheapest on Tuesdays")
        XCTAssertNil(entry.extras.suggestion)
    }

    func testAcceptingSomeOfASplit() throws {
        let board = try memoryStore()
        let item = try board.capture(.todo, "Trip things", due: nil, as: BoardCapture())
        try board.setSuggestion(item.id, BoardSuggestion(split: ["Book flights", "Book hotel", "Pack"]))
        let result = try board.acceptSuggestion(item.id, parts: [0, 2])
        XCTAssertEqual(result.map(\.text), ["Book flights", "Pack"])
        XCTAssertEqual(board.items.count, 2)
    }

    func testAcceptingADuplicateArchivesIt() throws {
        let board = try memoryStore()
        let first = try board.add(.todo, "Book flights")
        let again = try board.capture(.todo, "Book the flights", due: nil, as: BoardCapture())
        try board.setSuggestion(again.id, BoardSuggestion(duplicateOf: first.id))
        XCTAssertEqual(try board.acceptSuggestion(again.id), [])
        XCTAssertEqual(board.entry(again.id)?.extras.stage, .archived)
        XCTAssertNil(board.entry(again.id)?.extras.suggestion)
        XCTAssertEqual(board.entry(first.id)?.extras.stage, .anytime)
    }

    func testARejectedSuggestionStaysRejectedAndCantBeAccepted() throws {
        let board = try memoryStore()
        let item = try board.capture(.ideas, "Goa", due: nil, as: BoardCapture())
        try board.setSuggestion(item.id, BoardSuggestion(title: "Book Goa flights"))
        try board.rejectSuggestion(item.id)
        XCTAssertEqual(board.entry(item.id)?.extras.suggestion?.rejected, true)
        XCTAssertEqual(try board.acceptSuggestion(item.id).map(\.text), ["Goa"])
        XCTAssertEqual(board.entry(item.id)?.item.text, "Goa")
    }

    func testOperationsAreThreadSafe() throws {
        let board = try memoryStore()
        let ids = try (0..<20).map { try board.add(.todo, "Task \($0)").id }
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            let id = ids[index % ids.count]
            switch (index / ids.count) % 4 {
            case 0: try? board.pin(id)
            case 1: try? board.moveToToday(id)
            case 2: try? board.setNotes(id, "n\(index)")
            default: _ = board.views().today()
            }
        }

        XCTAssertEqual(board.entries.count, 20)
        XCTAssertTrue(board.entries.allSatisfy { $0.extras.pinned && $0.extras.stage == .today })
    }

    func testAFailedExtrasSaveThrowsAndTellsNoOne() throws {
        let board = try BoardStore(path: nil, extrasPath: "/dev/null/board-extras.json")
        var changes = 0
        board.onChange { changes += 1 }
        XCTAssertThrowsError(try board.add(.ideas, "x"))
        XCTAssertEqual(board.items.map(\.text), ["X"])
        XCTAssertEqual(changes, 0)
    }

    // MARK: Capture routing in the grammar

    func testOnlyNamedListsAndRemindersAreTriaged() {
        func parse(_ spoken: String) -> BoardIntent? { BoardGrammar.parse(spoken, now: now, timeZone: india) }
        XCTAssertEqual(parse("Add to my ideas, a voice game.")?.triaged, true)
        XCTAssertEqual(parse("Remind me to call mom tomorrow at 5 pm.")?.triaged, true)
        XCTAssertEqual(parse("Note down that the demo needs subtitles.")?.triaged, false)
        XCTAssertEqual(parse("Add a note to buy milk.")?.text, "Buy milk")
        XCTAssertEqual(parse("Add a note to buy milk.")?.triaged, false)
        // "Add a note to my to-do list, …" still names the list.
        let named = parse("Add a note to my to-do list, renew passport.")
        XCTAssertEqual(named?.list, .todo)
        XCTAssertEqual(named?.text, "Renew passport")
        XCTAssertEqual(named?.triaged, true)

        func dictated(_ text: String) -> BoardIntent? { BoardGrammar.forDictation(text, now: now, timeZone: india) }
        XCTAssertEqual(dictated("A voice game for kids.")?.triaged, false)
        XCTAssertEqual(dictated("I need to renew the car insurance.")?.triaged, false)
        XCTAssertEqual(dictated("Call the bank tomorrow at 11 am.")?.triaged, false)
        XCTAssertEqual(dictated("Add to my ideas, offline mode.")?.triaged, true)
    }

    // MARK: Undo, corrections and missed reminders (phase 3)

    func testOnlyARecentCaptureCanBeUndoneOnce() throws {
        let clock = TestClock(now)
        let board = try BoardStore(path: boardPath, extrasPath: extrasPath, clock: { clock.value }, timeZone: india)
        try board.add(.ideas, "Typed on the board")
        XCTAssertNil(board.recentCapture(within: BoardStore.undoWindow), "typing on the board isn't a capture")

        let first = try board.capture(.ideas, "First", due: nil, as: BoardCapture(source: .voice, notes: "Notes"))
        clock.value = now.addingTimeInterval(11)
        XCTAssertNil(try board.undoLastCapture(within: BoardStore.undoWindow), "too late")
        XCTAssertEqual(board.recentCapture(within: BoardStore.correctionWindow)?.item.id, first.id)

        let second = try board.capture(.todo, "Second", due: nil, as: BoardCapture(source: .quickEntry))
        XCTAssertEqual(board.recentCapture(within: BoardStore.undoWindow)?.at, clock.value)
        XCTAssertEqual(try board.undoLastCapture(within: BoardStore.undoWindow)?.id, second.id)
        XCTAssertNil(board.entry(second.id))
        XCTAssertNil(try board.undoLastCapture(within: BoardStore.undoWindow), "only once")
        XCTAssertEqual(try store().items.map(\.text).sorted(), ["First", "Typed on the board"])
        XCTAssertFalse(try fileText(extrasPath).contains(second.id), "its extras went with it")
    }

    func testRescheduleMovesTheTimeAndRemindsAgain() throws {
        let board = try memoryStore()
        let item = try board.capture(
            .reminders, "Call mom", due: moment(2026, 12, 3, 9), as: BoardCapture(stage: .anytime, source: .voice))
        try board.markNotified(item.id, missed: true)
        XCTAssertEqual(board.entry(item.id)?.extras.missed, true)

        let moved = try board.reschedule(item.id, to: moment(2026, 12, 3, 18))
        XCTAssertEqual(moved?.due, moment(2026, 12, 3, 18))
        XCTAssertEqual(moved?.notified, false)
        XCTAssertEqual(board.entry(item.id)?.extras.missed, false, "it hasn't been missed at its new time")
        XCTAssertNil(try board.reschedule("gone", to: now))
    }

    func testAMissedReminderIsKeptAndShown() throws {
        let board = try store()
        let missed = try board.add(.reminders, "Call mom", due: moment(2026, 12, 3, 8))
        let onTime = try board.add(.reminders, "Stretch", due: moment(2026, 12, 3, 9, 59))
        try board.markNotified(missed.id, missed: true)
        try board.markNotified(onTime.id, missed: false)

        let again = try store()
        XCTAssertEqual(again.entry(missed.id)?.extras.missed, true)
        XCTAssertEqual(again.entry(missed.id)?.item.notified, true)
        XCTAssertEqual(again.entry(onTime.id)?.extras.missed, false)
        XCTAssertEqual(again.views().missed().map(\.id), [missed.id])
        XCTAssertEqual(again.views().counts.missed, 1)
        XCTAssertTrue(try fileText(extrasPath).contains(#""missed" : true"#))

        // Done, it's no longer missed; snoozed, it hasn't been missed at its new time.
        try again.setDone(missed.id, true)
        XCTAssertEqual(again.views().missed(), [])
        try again.setDone(missed.id, false)
        try again.snooze(missed.id, until: moment(2026, 12, 3, 11))
        XCTAssertEqual(again.entry(missed.id)?.extras.missed, false)
    }

    // MARK: Follow-ups to a capture in the grammar

    func testUndoPhrases() {
        for said in ["Undo that.", "undo", "No, scratch that", "Delete it.", "Remove the last note", "Take that back"] {
            XCTAssertTrue(BoardGrammar.isUndo(said), said)
            XCTAssertEqual(BoardGrammar.followUp(said, due: nil, now: now, timeZone: india), .undo, said)
        }

        for said in ["cancel", "delete the file", "undo the last edit in the document", "no"] {
            XCTAssertFalse(BoardGrammar.isUndo(said), said)
        }
    }

    func testCorrectionsKeepWhatIsntSaid() {
        // A reminder for today 5 pm, corrected at 10 am.
        let due = moment(2026, 12, 3, 17)
        func corrected(_ said: String) -> Date? { BoardGrammar.correctedDue(said, from: due, now: now, timeZone: india) }
        XCTAssertEqual(corrected("No, 6 pm."), moment(2026, 12, 3, 18))
        XCTAssertEqual(corrected("no, at 6"), moment(2026, 12, 3, 18), "still the evening")
        XCTAssertEqual(corrected("No, 6"), moment(2026, 12, 3, 18))
        XCTAssertEqual(corrected("Actually 6:30 pm"), moment(2026, 12, 3, 18, 30))
        XCTAssertEqual(corrected("No, 9 am"), moment(2026, 12, 4, 9), "9 am today has passed")
        XCTAssertEqual(corrected("Make it Friday"), moment(2026, 12, 4, 17), "keeps the time of day")
        XCTAssertEqual(corrected("no, make it Saturday instead"), moment(2026, 12, 5, 17))
        XCTAssertEqual(corrected("Change it to tomorrow at 9"), moment(2026, 12, 4, 9))
        XCTAssertEqual(corrected("move it to Saturday at 8 pm"), moment(2026, 12, 5, 20))
        XCTAssertEqual(corrected("Actually in 20 minutes"), now.addingTimeInterval(20 * 60))
        // "This evening" is today as well as a time: from tomorrow morning, it's today 6 pm.
        XCTAssertEqual(
            BoardGrammar.correctedDue("make it this evening", from: moment(2026, 12, 4, 9), now: now, timeZone: india),
            moment(2026, 12, 3, 18))
        XCTAssertEqual(
            BoardGrammar.correctedDue("no, this afternoon", from: moment(2026, 12, 4, 9), now: now, timeZone: india),
            moment(2026, 12, 3, 15))
        XCTAssertEqual(
            BoardGrammar.followUp("no, 6 pm", due: due, now: now, timeZone: india), .reschedule(moment(2026, 12, 3, 18)))

        for said in ["no", "6 pm", "Actually open Safari", "make it louder", "No, the other one", "set a timer"] {
            XCTAssertNil(corrected(said), said)
        }

        XCTAssertNil(BoardGrammar.followUp("no, 6 pm", due: nil, now: now, timeZone: india), "no reminder to move")
    }

    /// A correction to a time that has passed never sets a reminder in the past: without a clock time it goes on
    /// Today with no time; with one it's refused.
    func testACorrectionToATimeThatHasPassed() throws {
        let evening = moment(2026, 12, 3, 19)
        let due = moment(2026, 12, 4, 9)
        func correction(_ said: String) -> BoardFollowUp? {
            BoardGrammar.correction(said, from: due, now: evening, timeZone: india)
        }

        XCTAssertEqual(correction("No, make it this evening"), .todayNoTime(passed: moment(2026, 12, 3, 18)))
        XCTAssertEqual(correction("Make it today"), .todayNoTime(passed: moment(2026, 12, 3, 9)))
        XCTAssertEqual(correction("Change it to today at 9 am"), .passed(moment(2026, 12, 3, 9)))
        XCTAssertEqual(correction("No, 6 pm"), .reschedule(moment(2026, 12, 4, 18)))
        XCTAssertEqual(
            BoardGrammar.followUp("make it this evening", due: due, now: evening, timeZone: india),
            .todayNoTime(passed: moment(2026, 12, 3, 18)))

        let board = try memoryStore()
        let item = try board.capture(.reminders, "Call mom", due: due, as: BoardCapture(stage: .anytime, source: .voice))
        try board.markNotified(item.id, missed: true)
        let moved = try XCTUnwrap(board.moveToTodayWithoutTime(item.id))
        XCTAssertNil(moved.due)
        XCTAssertFalse(moved.notified)
        XCTAssertEqual(moved.list, .reminders)
        XCTAssertEqual(board.entry(item.id)?.extras.stage, .today)
        XCTAssertEqual(board.entry(item.id)?.extras.missed, false)
        XCTAssertEqual(board.views().today().map(\.id), [item.id])
        XCTAssertNil(try board.moveToTodayWithoutTime("gone"))
    }

    func testTimeOnlyAndTheReadBack() {
        XCTAssertEqual(BoardGrammar.timeOnly("tomorrow 5 pm", now: now, timeZone: india), moment(2026, 12, 4, 17))
        XCTAssertEqual(BoardGrammar.timeOnly("5", now: now, timeZone: india), moment(2026, 12, 3, 17))
        XCTAssertEqual(BoardGrammar.timeOnly("on Friday", now: now, timeZone: india), moment(2026, 12, 4, 9))
        XCTAssertNil(BoardGrammar.timeOnly("call mom tomorrow", now: now, timeZone: india))
        XCTAssertNil(BoardGrammar.timeOnly("", now: now, timeZone: india))
        XCTAssertEqual(ReminderTime.describe(moment(2026, 12, 4, 17), timeZone: india), "Fri 4 Dec, 5:00 PM")
        for said in ["today at 9", "5 pm", "17:30", "at noon", "9 a.m. tomorrow"] {
            XCTAssertTrue(BoardGrammar.hasClockTime(said), said)
        }

        for said in ["today", "this evening", "tomorrow morning", "read 3 chapters", "on Friday"] {
            XCTAssertFalse(BoardGrammar.hasClockTime(said), said)
        }
        XCTAssertEqual(ReminderTime.describe(moment(2026, 12, 3, 9, 5), timeZone: india), "Thu 3 Dec, 9:05 AM")
    }
}

/// A clock a test moves.
private final class TestClock {
    var value: Date

    init(_ value: Date) {
        self.value = value
    }
}
