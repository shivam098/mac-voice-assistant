import Foundation
import VoiceAssistantBoard
import VoiceAssistantCore
import XCTest
@testable import VoiceAssistantApp

/// A local brain that answers as the test says: how it's loaded, its replies, and what it was asked.
final class ScriptedBrain: BrainModel, @unchecked Sendable {
    private let lock = NSLock()
    private var state: BrainAvailability
    private var answer: @Sendable (String) async throws -> String
    private var asked: [String] = []
    private var running = 0
    private var most = 0

    init(_ availability: BrainAvailability = .ready, answer: @escaping @Sendable (String) async throws -> String) {
        state = availability
        self.answer = answer
    }

    var availability: BrainAvailability {
        get { lock.withLock { state } }
        set { lock.withLock { state = newValue } }
    }

    /// The user turns it was given, in order.
    var prompts: [String] { lock.withLock { asked } }

    /// The most requests it had at once.
    var mostAtOnce: Int { lock.withLock { most } }

    func complete(_ messages: [ChatTurn]) async throws -> String { "" }

    func converse(_ messages: [ChatTurn], maxTokens: Int) async throws -> String {
        let user = messages.last?.content ?? ""
        let answer: @Sendable (String) async throws -> String = lock.withLock {
            asked.append(user)
            running += 1
            most = max(most, running)
            return self.answer
        }

        defer { lock.withLock { running -= 1 } }
        return try await answer(user)
    }
}

/// The board's AI (`BoardAssistant`) on a board in memory and a scripted brain: suggestions for captures only while
/// the brain is loaded and free, one at a time, once, within the time limit, and never onto a note that changed; the
/// daily brief from the template or the brain's wording; summaries that change nothing until they're accepted.
@MainActor
final class BoardAssistantTests: XCTestCase {
    private let now = Locked(PageRig.date("2026-11-26 16:00"))

    private func board() throws -> BoardStore {
        let now = self.now
        return try BoardStore(path: nil, clock: { now.value }, timeZone: PageRig.timeZone)
    }

    private func capture(_ board: BoardStore, _ text: String) throws -> BoardItem {
        try board.capture(.ideas, text, due: nil, as: BoardCapture(source: .voice, transcript: text))
    }

    private static let taskToday = #"{"kind": "task", "stage": "today"}"#

    func testACaptureIsAskedAboutOnlyWhileTheBrainIsLoadedAndFree() async throws {
        let board = try board()
        let brain = ScriptedBrain(.sleeping) { _ in Self.taskToday }
        let free = Locked(false)
        let ai = BoardAssistant(board: board, brain: brain, brainFree: { free.value })
        let note = try capture(board, "book goa flights")

        ai.suggestNext()
        brain.availability = .ready
        ai.suggestNext()
        XCTAssertEqual(brain.prompts, [], "never loads the model, never while something else uses it")
        XCTAssertFalse(ai.brainLoaded)

        free.value = true
        ai.suggestNext()
        let suggested = await eventually { board.entry(note.id)?.extras.suggestion != nil }
        XCTAssertTrue(suggested)
        XCTAssertEqual(board.entry(note.id)?.extras.suggestion, BoardSuggestion(kind: .task, stage: .today))
        XCTAssertEqual(board.entry(note.id)?.extras.stage, .inbox, "nothing changes until it's accepted")
        XCTAssertTrue(brain.prompts.first?.contains("New note: Book goa flights") ?? false)
    }

    func testCapturesAreAskedAboutOneAtATimeAndOnlyOnce() async throws {
        let board = try board()
        let brain = ScriptedBrain { _ in
            try await Task.sleep(nanoseconds: 50_000_000)
            return Self.taskToday
        }

        let ai = BoardAssistant(board: board, brain: brain)
        ai.start()
        defer { ai.stop() }
        let first = try capture(board, "book goa flights")
        let second = try capture(board, "call the bank")
        let both = await eventually {
            board.entry(first.id)?.extras.suggestion != nil && board.entry(second.id)?.extras.suggestion != nil
        }

        XCTAssertTrue(both)
        XCTAssertEqual(brain.mostAtOnce, 1)
        XCTAssertEqual(brain.prompts.count, 2)

        try board.rejectSuggestion(first.id)
        try board.setSuggestion(second.id, nil)
        ai.suggestNext()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(brain.prompts.count, 2, "a rejected suggestion isn't asked for again, nor one already asked")
        XCTAssertEqual(board.entry(first.id)?.extras.suggestion?.rejected, true)
    }

    func testASlowOrUselessReplyIsDroppedAndTheNextCaptureStillAsked() async throws {
        let board = try board()
        let brain = ScriptedBrain { user in
            if user.contains("New note: Slow") {
                try await Task.sleep(nanoseconds: 10_000_000_000)
            }

            return user.contains("New note: Chatty") ? "I think this note is fine!" : Self.taskToday
        }

        let ai = BoardAssistant(board: board, brain: brain, timeout: 0.1)
        let slow = try capture(board, "slow one")
        ai.suggestNext()
        let chatty = try capture(board, "chatty one")
        let fine = try capture(board, "fine one")
        let done = await eventually { brain.prompts.count == 3 && board.entry(fine.id)?.extras.suggestion != nil }
        XCTAssertTrue(done)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(board.entry(slow.id)?.extras.suggestion, "timed out")
        XCTAssertNil(board.entry(chatty.id)?.extras.suggestion, "nothing usable")
    }

    func testASuggestionGivesWayWhenSomethingElseWantsTheBrainAndComesBackLater() async throws {
        let board = try board()
        let calls = Locked(0)
        let brain = ScriptedBrain { _ in
            if calls.update({ $0 += 1; return $0 }) == 1 {
                try await Task.sleep(nanoseconds: 10_000_000_000)
            }

            return Self.taskToday
        }

        let free = Locked(true)
        let ai = BoardAssistant(board: board, brain: brain, brainFree: { free.value })
        let note = try capture(board, "book goa flights")
        ai.suggestNext()
        let asked = await eventually { brain.prompts.count == 1 }
        XCTAssertTrue(asked)
        let started = Date()
        free.value = false
        try await Task.sleep(nanoseconds: 500_000_000)
        ai.suggestNext()
        XCTAssertEqual(brain.prompts.count, 1, "not while the brain is wanted")

        free.value = true
        ai.suggestNext()
        let suggested = await eventually { board.entry(note.id)?.extras.suggestion != nil }
        XCTAssertTrue(suggested, "asked again once the brain is free")
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "the first request was cancelled, not waited for")
    }

    func testOldCapturesAndNotesChangedMeanwhileAreLeftAlone() async throws {
        let board = try board()
        let gate = Locked(false)
        let brain = ScriptedBrain { _ in
            while !gate.value {
                try await Task.sleep(nanoseconds: 10_000_000)
            }

            return #"{"title": "Book Goa flights"}"#
        }

        now.update { $0 = $0.addingTimeInterval(-2 * 86_400) }
        let old = try capture(board, "an old note")
        now.update { $0 = $0.addingTimeInterval(2 * 86_400) }
        let ai = BoardAssistant(board: board, brain: brain)
        let note = try capture(board, "goa flights")
        ai.suggestNext()
        let asked = await eventually { brain.prompts.count == 1 }
        XCTAssertTrue(asked)
        try board.setTitle(note.id, "Goa flights and hotel")
        gate.value = true
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(board.entry(note.id)?.extras.suggestion, "its title changed while the brain thought")
        XCTAssertNil(board.entry(old.id)?.extras.suggestion)
        XCTAssertEqual(brain.prompts.count, 1, "the Inbox of two days ago isn't gone through")
    }

    func testTheBriefIsTheTemplateUntilTheBrainWordsIt() async throws {
        let board = try board()
        try board.add(.reminders, "Call mom", due: PageRig.date("2026-11-26 18:30"))
        let template = "“Call mom” is due at 6:30 PM. Your Inbox is clear."

        let plain = BoardAssistant(board: board, brain: nil)
        plain.ensureBrief()
        XCTAssertEqual(plain.brief?.text, template)
        XCTAssertEqual(plain.brief?.byBrain, false)
        XCTAssertEqual(plain.spokenBrief(), template)

        let wording = "Just one thing today: call mom at 6:30 PM."
        let brain = ScriptedBrain { _ in wording }
        let ai = BoardAssistant(board: board, brain: brain)
        ai.ensureBrief()
        XCTAssertEqual(ai.brief?.text, template, "the template at once")
        let worded = await eventually { ai.brief?.byBrain == true }
        XCTAssertTrue(worded)
        XCTAssertEqual(ai.brief?.text, wording)
        XCTAssertEqual(ai.spokenBrief(), wording, "said while the board says the same")
        ai.ensureBrief()
        XCTAssertEqual(brain.prompts.count, 1, "once a day")

        _ = try capture(board, "pay the rent")
        XCTAssertEqual(
            ai.spokenBrief(), "“Call mom” is due at 6:30 PM. Your Inbox has 1 note to sort.",
            "the board changed: the template, as of now")

        let madeUp = ScriptedBrain { _ in "You have 7 calls at 9 PM." }
        let careful = BoardAssistant(board: board, brain: madeUp)
        careful.regenerateBrief()
        let answered = await eventually { madeUp.prompts.count == 1 && !careful.briefing }
        XCTAssertTrue(answered)
        XCTAssertEqual(careful.brief?.byBrain, false, "wording with made-up numbers is dropped")
    }

    func testTodaysBriefIsMadeOnceADayAcrossLaunches() async throws {
        let folder = TempFolder()
        defer { folder.remove() }
        let path = folder.file("app-state.json")
        let board = try board()
        try board.add(.reminders, "Call mom", due: PageRig.date("2026-11-26 18:30"))
        let wording = "Just one thing today: call mom at 6:30 PM."
        let first = BoardAssistant(board: board, brain: ScriptedBrain { _ in wording }, statePath: path)
        first.ensureBrief()
        let worded = await eventually { first.brief?.byBrain == true }
        XCTAssertTrue(worded)

        let brain = ScriptedBrain { _ in "Something else entirely at 6:30 PM." }
        let relaunched = BoardAssistant(board: board, brain: brain, statePath: path)
        XCTAssertEqual(relaunched.brief?.text, wording, "today's brief, as it was made")
        XCTAssertEqual(relaunched.brief?.byBrain, true)
        relaunched.ensureBrief()
        XCTAssertEqual(brain.prompts, [], "not made again today")

        now.update { $0 = $0.addingTimeInterval(86_400) }
        let tomorrow = BoardAssistant(board: board, brain: nil, statePath: path)
        XCTAssertNil(tomorrow.brief, "yesterday's isn't today's")
        tomorrow.ensureBrief()
        XCTAssertEqual(tomorrow.brief?.day, BoardDay(now.value, in: PageRig.timeZone))
    }

    func testTheChipSaysASuggestedTimeHasPassed() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let board = try rig.board()
        let note = try capture(board, "call the bank")
        try board.setSuggestion(
            note.id, BoardSuggestion(kind: .task, stage: .anytime, due: PageRig.date("2026-11-26 15:00")))
        let model = rig.ideas(board)
        model.show(.inbox)
        XCTAssertEqual(model.rows.first?.suggestion?.summary, "Task · Today, no time (its time has passed)")
    }

    func testSummarizeSuggestsASummaryAndChangesNothingUntilAccepted() async throws {
        let board = try board()
        let storm = try board.add(.brainstorm, "Pricing")
        try board.setNotes(storm.id, "Families pay monthly")
        let summary = "Monthly pricing for families.\n- Try a student discount"
        let brain = ScriptedBrain(.sleeping) { _ in "Summary: " + summary }
        let ai = BoardAssistant(board: board, brain: brain)
        XCTAssertTrue(ai.canSummarize, "the owner asked: the model may load")

        ai.summarize(storm.id)
        XCTAssertTrue(ai.summarizing.contains(storm.id))
        let done = await eventually { board.entry(storm.id)?.extras.suggestion != nil }
        XCTAssertTrue(done)
        XCTAssertFalse(ai.summarizing.contains(storm.id))
        XCTAssertEqual(board.entry(storm.id)?.extras.suggestion, BoardSuggestion(notes: summary))
        XCTAssertEqual(board.entry(storm.id)?.extras.notes, "Families pay monthly")
        try board.acceptSuggestion(storm.id)
        XCTAssertEqual(board.entry(storm.id)?.extras.notes, "Families pay monthly\n\n" + summary)

        var said: [String] = []
        let busy = BoardAssistant(board: board, brain: brain, brainFree: { false }, report: { said.append($0) })
        busy.summarize(storm.id)
        XCTAssertEqual(said, ["The AI brain is busy right now. Try again in a moment."])
        XCTAssertEqual(brain.prompts.count, 1)
        XCTAssertFalse(BoardAssistant(board: board, brain: nil).canSummarize)
    }

    func testTheIdeasSummaryIsKeptOnlyOnAccept() async throws {
        let board = try board()
        try board.add(.ideas, "Voice game")
        try board.add(.brainstorm, "Offline mode")
        let brain = ScriptedBrain { _ in "Games and offline use." }
        let ai = BoardAssistant(board: board, brain: brain)
        ai.summarizeIdeas()
        let ready = await eventually { ai.ideasSummary != nil }
        XCTAssertTrue(ready)
        XCTAssertEqual(board.items.count, 2, "nothing until Accept")
        XCTAssertTrue(brain.prompts.first?.contains("- Voice game") ?? false)

        let made = try XCTUnwrap(try ai.acceptIdeasSummary())
        XCTAssertEqual(made.text, "Summary of ideas & brainstorms, 26 Nov")
        XCTAssertEqual(board.entry(made.id)?.extras.kind, .brainstorm)
        XCTAssertEqual(board.entry(made.id)?.extras.stage, .anytime)
        XCTAssertEqual(board.entry(made.id)?.extras.notes, "Games and offline use.")
        XCTAssertNil(ai.ideasSummary)

        ai.summarizeIdeas()
        _ = await eventually { ai.ideasSummary != nil }
        ai.rejectIdeasSummary()
        XCTAssertNil(ai.ideasSummary)
        XCTAssertEqual(board.items.count, 3)
    }

    func testTheBoardPageShowsTheBriefAndItsAuthor() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let board = try rig.board()
        try board.add(.reminders, "Call mom", due: PageRig.date("2026-11-26 18:30"))
        let model = rig.ideas(board, ai: BoardAssistant(board: board, brain: nil))
        XCTAssertNil(model.brief, "not until Today is looked at")
        model.show(.today)
        XCTAssertEqual(model.brief?.text, "“Call mom” is due at 6:30 PM. Your Inbox is clear.")
        XCTAssertEqual(
            model.brief?.note.replacingOccurrences(of: "\u{202F}", with: " "), "From your board · 4:00 PM")
        XCTAssertEqual(model.brief?.working, false)
        XCTAssertFalse(model.canSummarize)
        XCTAssertNil(rig.ideas(board).brief, "no AI, no card")
    }
}
