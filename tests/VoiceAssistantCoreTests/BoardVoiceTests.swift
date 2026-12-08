import Foundation
import ThumbFreeCore
import VoiceAssistantBoard
import XCTest
@testable import VoiceAssistantCore

private let india = TimeZone(secondsFromGMT: 19_800)!

/// A moment on India's wall clock (the C# tests' `DateTimeOffset` at +5:30).
private func indiaTime(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = india
    return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
}

private let boardNow = indiaTime(2026, 11, 11, 14, 30)
private let editor = windowRef(10, 1, "Notepad", "Untitled - Notepad")

/// What typing throws while a password is being typed (secure input).
private struct PasswordBeingTyped: Error {}

/// What typing throws when this app may not type (no Accessibility permission).
private struct MayNotType: LocalizedError {
    var errorDescription: String? { "Voice Assistant may not type: it needs the Accessibility permission." }
}

/// BoardVoiceTests.cs's desktop: it keeps what was typed. For the safety net, the focused element as typing finds it
/// (`probe`), whether typing changed its text (`landed`), and what typing throws.
private final class TypingDesktop: JarvisDesktop {
    var typed: [String] = []
    var foreground: WindowInfo? = editor
    var field = AssistantFieldCheck.safe
    var probe: TypingProbe?
    var landed: Bool?
    var landedAsked = 0
    var typingFailure: Error?

    /// Typing fails from this line's text on (0: the first), the lines before it typed.
    var failsFromLine: Int?
    var brainPlatform: BrainPlatform { .windows }

    func typingProbe() -> TypingProbe? { probe }

    func typingLanded(_ before: TypingProbe) -> Bool? {
        landedAsked += 1
        return landed
    }

    func refusedForPassword(_ error: Error) -> Bool { error is PasswordBeingTyped }

    func foregroundWindow() -> WindowInfo? { foreground }

    func openOrActivate(_ app: AppEntry, newWindow: Bool) async throws -> DesktopResult { .ok("ok", window: editor) }

    func prepareTextTarget(_ window: WindowInfo, profile: AppEntry?) async throws -> TextTargetResult {
        TextTargetResult(success: true, message: "", hasTrailingText: false, focusIsEditable: true)
    }

    func focusSearchBox(_ window: WindowInfo) async throws -> TextTargetResult {
        TextTargetResult(success: false, message: "no")
    }

    func checkFocusedField() -> AssistantFieldCheck { field }

    func focusedTextEndsWithNonWhitespace() -> Bool? { false }

    func typeText(_ text: String) throws {
        if let typingFailure {
            throw typingFailure
        }

        if let failsFromLine, typed.count >= failsFromLine {
            throw MayNotType()
        }

        typed.append(text)
    }

    func pressKeys(_ chord: String) throws {}

    func backspace(_ count: Int) throws {}
}

/// windows-voice-assistant tests/VoiceAssistant.Core.Tests/BoardVoiceTests.cs: the idea board by voice
/// (docs/specs/idea-board.md): commands, push-to-talk dictation routing, and what stays typed.
final class BoardVoiceTests: XCTestCase {
    private struct Fixture {
        let desktop: TypingDesktop
        let board: BoardStore
        let controller: InteractionController
        let statuses: StatusLog
        let shown: Recorder<BoardList?>
    }

    private var fixture: Fixture!
    private var desktop: TypingDesktop { fixture.desktop }
    private var board: BoardStore { fixture.board }
    private var controller: InteractionController { fixture.controller }
    private var statuses: StatusLog { fixture.statuses }

    override func setUpWithError() throws {
        try super.setUpWithError()
        fixture = try makeFixture()
    }

    /// The C# test class's constructor, also for each case of a theory.
    private func makeFixture() throws -> Fixture {
        let desktop = TypingDesktop()
        let board = try BoardStore(path: nil, clock: { boardNow }, timeZone: india)
        let notepad = AppEntry(
            name: "Notepad", launch: "notepad.exe", processNames: ["Notepad"], submitKeys: "", newLineKeys: "Enter")
        let controller = InteractionController(
            desktop, AppCatalog([notepad]), CommandParser(boardClock: { boardNow }, boardTimeZone: india),
            options: ControllerOptions(wakeWordEnabled: false))
        controller.board = board
        let statuses = StatusLog()
        let shown = Recorder<BoardList?>()
        controller.onStatus = statuses.add
        controller.onShowBoardRequested = shown.add
        controller.setListening(true)
        return Fixture(desktop: desktop, board: board, controller: controller, statuses: statuses, shown: shown)
    }

    private func say(_ text: String) async throws {
        try await controller.handleTranscript(text, 0.9)
    }

    func testAddToMyIdeasFilesANote() async throws {
        try await say("Add to my ideas, a voice game for kids.")
        XCTAssertEqual(1, board.items.count)
        let item = try XCTUnwrap(board.items.first)
        XCTAssertEqual(.ideas, item.list)
        XCTAssertEqual("A voice game for kids", item.text)
        XCTAssertTrue(statuses.last?.message.contains("Ideas") == true)
    }

    func testRemindMeSetsAReminderWithItsTime() async throws {
        try await say("Remind me to call mom tomorrow at 5 pm.")
        XCTAssertEqual(1, board.items.count)
        let item = try XCTUnwrap(board.items.first)
        XCTAssertEqual(.reminders, item.list)
        XCTAssertEqual("Call mom", item.text)
        XCTAssertEqual(indiaTime(2026, 11, 12, 17), item.due)
        XCTAssertEqual(statuses.last?.message, "Reminder set for Thu 12 Nov, 5:00 PM: “Call mom”.")
    }

    func testShowMyRemindersAsksTheAppToOpenTheList() async throws {
        try await say("Show my reminders.")
        XCTAssertEqual([.reminders], fixture.shown.all)
    }

    func testWhatsOnTodaySaysTheDailyBriefAloud() async throws {
        let spoken = Recorder<String>()
        controller.onSpeak = spoken.add
        _ = try board.add(.reminders, "Call mom", due: indiaTime(2026, 11, 11, 17))
        try await say("What's on today?")
        let brief = "“Call mom” is due at 5:00 PM. Your Inbox is clear."
        XCTAssertEqual(statuses.last?.message, brief, "the board's template")
        XCTAssertEqual(spoken.all, [brief])

        controller.dailyBrief = { "Just one call today, to mom at 5." }
        try await say("What does my day look like?")
        XCTAssertEqual(spoken.all.last, "Just one call today, to mom at 5.", "the app's brief, as the board shows it")
        XCTAssertEqual(1, board.items.count, "nothing was added")
    }

    func testTheBriefSaidToTheAvatarIsTheAvatarsToSay() async throws {
        let spoken = Recorder<String>()
        controller.onSpeak = spoken.add
        let outcome = try await controller.runAvatarRequest("what's on today", plan: false)
        XCTAssertEqual(outcome, .done("Nothing is planned for today. Your Inbox is clear."))
        XCTAssertEqual(spoken.all, [])
    }

    func testWeeklyReviewAsksTheAppToOpenIt() async throws {
        let opened = Recorder<Bool>()
        controller.onWeeklyReviewRequested = { opened.add(true) }
        try await say("Let's do the weekly review.")
        XCTAssertEqual(opened.all, [true])
        XCTAssertEqual(statuses.last?.message, "Opening your weekly review.")
        XCTAssertEqual([], desktop.typed)
    }

    func testShowMyIdeasIsNotABrowserTabSwitch() async throws {
        try await say("Go to my ideas.")
        XCTAssertEqual([.ideas], fixture.shown.all)
        XCTAssertEqual([], desktop.typed)
    }

    func testMarkDoneTicksTheItemOff() async throws {
        _ = try board.add(.todo, "Renew passport")
        try await say("Mark renew passport as done.")
        XCTAssertEqual(1, board.items.count)
        XCTAssertEqual(true, board.items.first?.done)
    }

    func testPushToTalkNamingAListGoesToTheBoardNotTheTextBox() throws {
        try controller.insertDictation("Add to my to-do list, renew passport.")
        XCTAssertEqual(["Renew passport"], board.items.map(\.text))
        XCTAssertEqual([], desktop.typed)
    }

    func testPushToTalkWithoutAListNameIsTyped() throws {
        for spoken in ["Please remind me to send the report.", "Note down that the build failed."] {
            let fixture = try makeFixture()
            try fixture.controller.insertDictation(spoken)
            XCTAssertEqual(0, fixture.board.items.count, spoken)
            XCTAssertFalse(fixture.desktop.typed.isEmpty, spoken)
        }
    }

    func testWhileTypingTheWakeWordFilesANoteAndTypingContinues() async throws {
        try await say("Start typing.")
        try await say("Hey Jarvis, add to my ideas, offline mode.")
        XCTAssertEqual(["Offline mode"], board.items.map(\.text))
        XCTAssertEqual(.dictation, controller.mode)
        try await say("Add to my ideas, this sentence is just typed.")
        XCTAssertEqual(1, board.items.count)
        XCTAssertTrue(desktop.typed.contains { NetText.containsOrdinalIgnoreCase($0, "this sentence is just typed") })
    }

    func testPushToTalkWithNoWindowSavesTheDictationToTheBoard() throws {
        desktop.foreground = nil
        try controller.insertDictation("I have to draft a reply to Tata Neu about the refund.")
        XCTAssertEqual(1, board.items.count)
        let item = try XCTUnwrap(board.items.first)
        XCTAssertEqual(.todo, item.list)
        XCTAssertEqual("Draft a reply to Tata Neu about the refund", item.text)
        XCTAssertTrue(statuses.last?.message.hasPrefix("No text box") == true)
        XCTAssertEqual(.success, statuses.last?.kind)
    }

    func testPushToTalkOnSomethingThatIsNotATextBoxSavesToTheRightList() throws {
        let cases: [(String, BoardList, String?)] = [
            ("A voice game where kids guess animal sounds.", .ideas, nil),
            ("Call the bank tomorrow at 11 am.", .reminders, "Call the bank"),
            ("I need to renew the car insurance.", .todo, "Renew the car insurance"),
        ]
        for (spoken, list, text) in cases {
            let fixture = try makeFixture()
            fixture.desktop.field = .notText
            try fixture.controller.insertDictation(spoken)
            XCTAssertEqual(1, fixture.board.items.count, spoken)
            XCTAssertEqual(list, fixture.board.items.first?.list, spoken)
            if let text {
                XCTAssertEqual(text, fixture.board.items.first?.text, spoken)
            }

            XCTAssertEqual([], fixture.desktop.typed, spoken)
        }
    }

    func testPushToTalkIntoAFieldThatMightTakeTextStillTypes() throws {
        for field in [AssistantFieldCheck.unknown, .safe] {
            let fixture = try makeFixture()
            fixture.desktop.field = field
            try fixture.controller.insertDictation("I have to draft a reply.")
            XCTAssertEqual(0, fixture.board.items.count, "\(field)")
            XCTAssertFalse(fixture.desktop.typed.isEmpty, "\(field)")
        }
    }

    func testSayingOnlyNewLineWithNoTextBoxSavesNothing() throws {
        desktop.foreground = nil
        try controller.insertDictation("new line")
        XCTAssertEqual(0, board.items.count)
    }

    func testPasteLastDictationWithNoWindowDoesNotFileItAgain() throws {
        try controller.insertDictation("Hello there.")
        desktop.foreground = nil
        try controller.repeatLastTranscript()
        XCTAssertEqual(0, board.items.count)
        XCTAssertEqual(.warning, statuses.last?.kind)
    }

    // ---- capture routing (the Idea Board revamp): named lists are triaged, the rest wait in the Inbox ----

    func testANamedListOrAReminderIsAlreadyTriaged() async throws {
        try await say("Add to my ideas, a voice game for kids.")
        try await say("Remind me to call mom tomorrow at 5 pm.")
        let entries = board.entries
        XCTAssertEqual(entries.map(\.extras.stage), [.anytime, .anytime])
        XCTAssertEqual(entries.map(\.extras.source), [.voice, .voice])
        XCTAssertEqual(entries.first?.extras.transcript, "Add to my ideas, a voice game for kids.")
        XCTAssertEqual(entries.last?.item.due, indiaTime(2026, 11, 12, 17))
        XCTAssertEqual(board.dueReminders(), [])
    }

    func testNoteDownGoesToTheInbox() async throws {
        for spoken in ["Note down that the build failed.", "Add a note to buy milk."] {
            let fixture = try makeFixture()
            try await fixture.controller.handleTranscript(spoken, 0.9)
            let entry = try XCTUnwrap(fixture.board.entries.first, spoken)
            XCTAssertEqual(entry.extras.stage, .inbox, spoken)
            XCTAssertEqual(entry.extras.transcript, spoken, spoken)
            XCTAssertEqual(fixture.statuses.last?.message.hasPrefix("Saved to your Inbox: “"), true, spoken)
        }
    }

    func testPushToTalkNamingAListIsTriagedDictation() throws {
        try controller.insertDictation("Add to my to-do list, renew passport.")
        let entry = try XCTUnwrap(board.entries.first)
        XCTAssertEqual(entry.extras.stage, .anytime)
        XCTAssertEqual(entry.extras.source, .dictation)
    }

    func testDictationWithNoTextBoxGoesToTheInboxWithItsWords() throws {
        desktop.foreground = nil
        try controller.insertDictation("A voice game where kids guess animal sounds.")
        let entry = try XCTUnwrap(board.entries.first)
        XCTAssertEqual(entry.item.list, .ideas)
        XCTAssertEqual(entry.extras.stage, .inbox)
        XCTAssertEqual(entry.extras.source, .dictation)
        XCTAssertEqual(entry.extras.transcript, "A voice game where kids guess animal sounds.")
        XCTAssertEqual(
            statuses.last?.message,
            "No text box, so I saved it to your Inbox: “A voice game where kids guess animal sounds”.")
    }

    func testAReminderDictatedWithNoTextBoxKeepsItsTimeInTheInbox() throws {
        desktop.field = .notText
        try controller.insertDictation("Call the bank tomorrow at 11 am.")
        let entry = try XCTUnwrap(board.entries.first)
        XCTAssertEqual(entry.extras.stage, .inbox)
        XCTAssertEqual(entry.item.due, indiaTime(2026, 11, 12, 11))
        XCTAssertEqual(
            statuses.last?.message,
            "No text box, so I saved it to your Inbox. Reminder set for Thu 12 Nov, 11:00 AM: “Call the bank”.")
    }

    func testAListNamedWithNoTextBoxKeepsItsList() throws {
        desktop.foreground = nil
        try controller.insertDictation("Remind me to pay rent tomorrow at 9 am.")
        let entry = try XCTUnwrap(board.entries.first)
        XCTAssertEqual(entry.extras.stage, .anytime)
        XCTAssertEqual(statuses.last?.message.hasPrefix("No text box, so I saved it. Reminder"), true)
    }

    // ---- the safety net: a dictation that doesn't go into a text box goes to the Inbox ----

    private static let unconfirmed = TypingProbe(element: nil, confirmed: false, fingerprint: "15 15,0 42")

    /// Gap 2: typed where the focus isn't positively a text box, and its text, which can be read, didn't change.
    func testADictationThatDidntChangeAReadableElementGoesToTheInbox() throws {
        desktop.probe = Self.unconfirmed
        desktop.landed = false
        try controller.insertDictation("A voice game where kids guess animal sounds.")
        XCTAssertEqual(desktop.typed, ["A voice game where kids guess animal sounds."], "it was tried")
        let entry = try XCTUnwrap(board.entries.first)
        XCTAssertEqual(entry.item.list, .ideas)
        XCTAssertEqual(entry.extras.stage, .inbox)
        XCTAssertEqual(entry.extras.source, .dictation)
        XCTAssertEqual(entry.extras.transcript, "A voice game where kids guess animal sounds.")
        XCTAssertEqual(
            statuses.last?.message,
            "It didn't go into a text box, so I saved it to your Inbox: “A voice game where kids guess animal sounds”.")
        XCTAssertEqual(controller.lastTranscript, "A voice game where kids guess animal sounds.")
    }

    /// Terminal and TextEdit (a box that positively takes text) aren't checked after typing; an element whose text
    /// changed isn't filed either.
    func testTypingIntoATerminalOrTextEditStillTypesAndIsntFiled() throws {
        desktop.probe = TypingProbe(element: nil, confirmed: true, fingerprint: nil)
        desktop.landed = false
        try controller.insertDictation("Run the tests again.")
        XCTAssertEqual(desktop.typed, ["Run the tests again."])
        XCTAssertEqual(desktop.landedAsked, 0)
        XCTAssertEqual(board.items.count, 0)
        XCTAssertEqual(statuses.last?.message, "Typed.")

        let changed = try makeFixture()
        changed.desktop.probe = Self.unconfirmed
        changed.desktop.landed = true
        try changed.controller.insertDictation("Run the tests again.")
        XCTAssertEqual(changed.desktop.typed, ["Run the tests again."])
        XCTAssertEqual(changed.desktop.landedAsked, 1)
        XCTAssertEqual(changed.board.items.count, 0)
    }

    /// A focus whose text can't be read (a custom view, a window) is typed into as before and never filed, so nothing
    /// is saved twice; "paste last" still has it.
    func testAnUnreadableElementIsntFiledAndPasteLastHasIt() throws {
        for probe in [TypingProbe(element: nil, confirmed: false, fingerprint: nil), nil] {
            let fixture = try makeFixture()
            fixture.desktop.field = .unknown
            fixture.desktop.probe = probe
            try fixture.controller.insertDictation("Hello there.")
            XCTAssertEqual(fixture.desktop.landedAsked, 0)
            XCTAssertEqual(fixture.board.items.count, 0)
            XCTAssertEqual(fixture.desktop.typed, ["Hello there."])

            try fixture.controller.repeatLastTranscript()
            XCTAssertEqual(fixture.desktop.typed, ["Hello there.", "Hello there."])
            XCTAssertEqual(fixture.board.items.count, 0)
        }
    }

    /// Gap 4: typing that fails (no permission to type) files the dictation and says why.
    func testADictationThatCantBeTypedGoesToTheInbox() throws {
        desktop.typingFailure = MayNotType()
        try controller.insertDictation("Call the bank tomorrow at 11 am.")
        let entry = try XCTUnwrap(board.entries.first)
        XCTAssertEqual(entry.extras.stage, .inbox)
        XCTAssertEqual(entry.extras.source, .dictation)
        XCTAssertEqual(entry.item.due, indiaTime(2026, 11, 12, 11), "a task with a time is still a reminder")
        XCTAssertEqual(
            statuses.last?.message,
            "Couldn't type it, so I saved it to your Inbox. Reminder set for Thu 12 Nov, 11:00 AM: “Call the bank”. "
                + "Voice Assistant may not type: it needs the Accessibility permission.")

        let plain = try makeFixture()
        plain.desktop.typingFailure = MayNotType()
        try plain.controller.insertDictation("The demo went well.")
        XCTAssertEqual(plain.board.entries.first?.extras.stage, .inbox)
        XCTAssertEqual(plain.board.entries.first?.item.list, .ideas)
    }

    /// A typing that fails after its first lines went in (the default `typeText(_:newLineKeys:)` says how many) files
    /// only the lines after them, never what's in the box already; "paste last" has all of it.
    func testATypingThatFailsPartWayFilesOnlyTheRest() throws {
        desktop.failsFromLine = 1
        try controller.insertDictation("Buy milk new line call the plumber about the leak")
        XCTAssertEqual(desktop.typed.count, 1)
        let typedLine = try XCTUnwrap(desktop.typed.first)
        XCTAssertEqual(board.items.count, 1)
        let note = try XCTUnwrap(board.entries.first)
        XCTAssertFalse(note.item.text.contains(DotNet.trimEnd(typedLine, ["."])), note.item.text)
        XCTAssertTrue(note.item.text.lowercased().contains("plumber"), note.item.text)
        XCTAssertEqual(note.extras.stage, .inbox)
        XCTAssertEqual(note.extras.source, .dictation)
        XCTAssertEqual(
            statuses.last?.message.hasPrefix(
                "Voice Assistant may not type: it needs the Accessibility permission. I saved the rest to your Inbox"),
            true, statuses.last?.message ?? "")
        XCTAssertEqual(controller.lastTranscript?.contains(typedLine), true)
        XCTAssertEqual(controller.lastTranscript?.contains("plumber"), true)
    }

    /// A password box is refused and nothing is saved anywhere; nor is a dictation refused because a password is
    /// being typed (secure input), which fails as before.
    func testAPasswordIsNeverFiled() throws {
        desktop.field = .password
        try controller.insertDictation("Hunter two.")
        XCTAssertEqual(desktop.typed, [])
        XCTAssertEqual(board.items.count, 0)
        XCTAssertEqual(statuses.last?.kind, .warning)

        let secure = try makeFixture()
        secure.desktop.typingFailure = PasswordBeingTyped()
        XCTAssertThrowsError(try secure.controller.insertDictation("Hunter two."))
        XCTAssertEqual(secure.board.items.count, 0)
        XCTAssertNil(secure.controller.lastTranscript)
    }

    /// Without the idea board nothing is checked or filed: typing fails as before.
    func testWithoutABoardTheSafetyNetIsOff() throws {
        controller.board = nil
        desktop.probe = Self.unconfirmed
        desktop.landed = false
        try controller.insertDictation("Hello there.")
        XCTAssertEqual(desktop.landedAsked, 0)
        XCTAssertEqual(statuses.last?.message, "Typed.")

        desktop.typingFailure = MayNotType()
        XCTAssertThrowsError(try controller.insertDictation("Hello again."))
    }

    func testWithoutABoardNoWindowStillWarns() throws {
        controller.board = nil
        desktop.foreground = nil
        try controller.insertDictation("Something to remember.")
        XCTAssertEqual(.warning, statuses.last?.kind)
    }

    func testWithoutABoardTheCommandSaysSo() async throws {
        controller.board = nil
        try await say("Add to my ideas, something.")
        XCTAssertEqual(.warning, statuses.last?.kind)
    }

    // ---- follow-ups to a capture: undo within 10 s, correct a reminder within 20 s ----

    func testUndoThatRemovesWhatWasJustSaved() async throws {
        let clock = MovingClock(boardNow)
        let board = try BoardStore(path: nil, clock: { clock.now }, timeZone: india)
        controller.board = board
        try await say("Add to my ideas, a voice game for kids.")
        try await say("Hey Jarvis, undo that.")
        XCTAssertEqual(board.items, [])
        XCTAssertEqual(statuses.last?.message, "Removed “A voice game for kids” from your board.")
        XCTAssertEqual(statuses.last?.kind, .success)

        // Not after 10 seconds, nor once something else was said.
        try await say("Add to my ideas, offline mode.")
        clock.now = boardNow.addingTimeInterval(11)
        try await say("Undo that.")
        XCTAssertEqual(board.items.map(\.text), ["Offline mode"])
        clock.now = boardNow
        try await say("Add to my ideas, dark mode.")
        try await say("Show my reminders.")
        try await say("Undo that.")
        XCTAssertEqual(board.items.map(\.text).sorted(), ["Dark mode", "Offline mode"])
    }

    func testDictationWithNoTextBoxCanBeUndone() async throws {
        desktop.foreground = nil
        try controller.insertDictation("A voice game where kids guess animal sounds.")
        XCTAssertEqual(board.items.count, 1)
        try await say("Undo that.")
        XCTAssertEqual(board.items, [])
    }

    func testAReminderJustSetCanBeCorrected() async throws {
        try await say("Remind me to call mom tomorrow at 5 pm.")
        try await say("No, 6 pm.")
        XCTAssertEqual(board.items.first?.due, indiaTime(2026, 11, 12, 18))
        XCTAssertEqual(statuses.last?.message, "Reminder moved to Thu 12 Nov, 6:00 PM: “Call mom”.")
        try await say("Hey Jarvis, make it Friday.")
        XCTAssertEqual(board.items.first?.due, indiaTime(2026, 11, 13, 18))
        try await say("Change it to tomorrow at 9.")
        XCTAssertEqual(board.items.first?.due, indiaTime(2026, 11, 12, 9))
        XCTAssertEqual(board.items.count, 1)
        XCTAssertEqual(board.items.first?.notified, false)
    }

    /// "…today" with no clock time at 2:30 pm: its default 9 am has passed, so it goes on Today with no time (no card
    /// at once), and says so. A clock time said is kept as said.
    func testAReminderForTodayWhoseTimeHasPassedGoesOnTodayWithNoTime() async throws {
        try await say("Remind me to file taxes today.")
        let entry = try XCTUnwrap(board.entries.first)
        XCTAssertNil(entry.item.due)
        XCTAssertEqual(entry.extras.stage, .today)
        XCTAssertEqual(board.dueReminders(), [])
        XCTAssertEqual(statuses.last?.message, "Saved to Today with no time (9:00 AM has passed): “File taxes”.")

        try await say("Remind me to call the bank today at 9 am.")
        XCTAssertEqual(board.items.first { $0.text == "Call the bank" }?.due, indiaTime(2026, 11, 11, 9))
    }

    /// At 2:30 pm, "make it this morning" has passed: Today with no time, said so; "today at 9 am" is refused.
    func testACorrectionToATimeThatHasPassed() async throws {
        try await say("Remind me to call mom tomorrow at 5 pm.")
        try await say("No, make it this morning.")
        let call = try XCTUnwrap(board.entries.first { $0.item.text == "Call mom" })
        XCTAssertNil(call.item.due)
        XCTAssertEqual(call.extras.stage, .today)
        XCTAssertEqual(board.dueReminders(), [])
        XCTAssertEqual(statuses.last?.message, "Moved to Today with no time (9:00 AM has passed): “Call mom”.")

        try await say("Remind me to pay rent tomorrow at 5 pm.")
        try await say("Change it to today at 9 am.")
        XCTAssertEqual(board.items.first { $0.text == "Pay rent" }?.due, indiaTime(2026, 11, 12, 17))
        XCTAssertEqual(statuses.last?.kind, .warning)
        XCTAssertEqual(
            statuses.last?.message, "That time has passed. The reminder stays at Thu 12 Nov, 5:00 PM.")
        XCTAssertEqual(board.dueReminders(), [])
    }

    func testWhileTypingAFollowUpWithoutTheWakeWordIsTyped() async throws {
        try await say("Start typing.")
        try await say("Hey Jarvis, remind me to call mom tomorrow at 5 pm.")
        try await say("No, 6 pm.")
        XCTAssertEqual(board.items.first?.due, indiaTime(2026, 11, 12, 17))
        XCTAssertTrue(desktop.typed.contains { NetText.containsOrdinalIgnoreCase($0, "6 pm") }, "\(desktop.typed)")
    }
}

/// A clock a test moves.
private final class MovingClock: @unchecked Sendable {
    var now: Date

    init(_ now: Date) {
        self.now = now
    }
}
