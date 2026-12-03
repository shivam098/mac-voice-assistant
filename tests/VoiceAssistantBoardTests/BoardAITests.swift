import XCTest
@testable import VoiceAssistantBoard

/// The Idea Board revamp's phase 4, its pure parts: reading the brain's suggestions, summaries and brief wording
/// (`BoardAI`), the daily brief's template (`BoardBrief`), the weekly review's steps and keys (`BoardReview`), and
/// the voice grammar for "what's on today" and "weekly review".
final class BoardAITests: XCTestCase {
    // Thursday 2026-12-03 10:00 (+05:30)
    private let now = moment(2026, 12, 3, 10)

    private func board() throws -> BoardStore {
        let clock = now
        return try BoardStore(path: nil, clock: { clock }, timeZone: india)
    }

    /// A note just captured in the Inbox ("note down …": an idea until it's sorted).
    private func inboxEntry(_ text: String = "book goa flights and the hotel") -> BoardEntry {
        BoardEntry(BoardItem(list: .ideas, text: text, created: now), stage: .inbox)
    }

    private func parse(_ reply: String, _ entry: BoardEntry? = nil, candidates: [String] = []) -> BoardSuggestion? {
        BoardAI.parseSuggestion(reply, for: entry ?? inboxEntry(), candidates: candidates, now: now, timeZone: india)
    }

    // MARK: Suggestions

    func testASuggestionIsReadFromTheReplysJSONWhateverIsAroundIt() {
        let expected = BoardSuggestion(title: "Book Goa flights", kind: .task, stage: .today)
        let json = #"{"title": "Book Goa flights", "kind": "task", "stage": "today"}"#
        XCTAssertEqual(parse(json), expected)
        XCTAssertEqual(parse("```json\n" + json + "\n```"), expected, "in a code fence")
        XCTAssertEqual(parse("Sure! Here it is: " + json + " Hope that helps {"), expected, "in a sentence")
        XCTAssertEqual(
            parse(#"{"title": "A {brace} in \"quotes\"", "kind": "TASK"}"#)?.title, #"A {brace} in "quotes""#)
    }

    func testNothingUsableIsNoSuggestion() {
        for reply in ["", "{}", "No changes needed.", "{not json}", "[1, 2]", #"{"kind": "chore", "stage": "never"}"#,
                      #"{"title": "book goa flights and the hotel"}"#, #"{"title": 42, "split": "a, b"}"#] {
            XCTAssertNil(parse(reply), reply)
        }
    }

    func testOnlyKindsAndStagesTheBoardHasAreKept() {
        XCTAssertEqual(parse(#"{"kind": "To-Do"}"#)?.kind, .task)
        XCTAssertEqual(parse(#"{"kind": "brainstorm", "stage": "later"}"#)?.stage, .someday)
        XCTAssertEqual(parse(#"{"kind": "idea", "stage": "archived"}"#), BoardSuggestion(kind: .idea, stage: .anytime),
                       "never straight to the archive; naming a kind files an Inbox note in Anytime, as triage does")
        XCTAssertEqual(parse(#"{"kind": "task", "stage": "inbox"}"#), BoardSuggestion(kind: .task, stage: .anytime))
    }

    func testANoteAlreadySortedIsOnlyToldWhatChanges() {
        let sorted = BoardEntry(BoardItem(list: .todo, text: "Renew passport", created: now), stage: .anytime)
        XCTAssertNil(parse(#"{"kind": "task", "stage": "anytime"}"#, sorted))
        XCTAssertEqual(parse(#"{"kind": "task", "stage": "someday"}"#, sorted), BoardSuggestion(stage: .someday))
    }

    func testATitleMustBeOneShortLineAndNew() {
        XCTAssertEqual(parse(#"{"title": "  Book   Goa flights  "}"#)?.title, "Book Goa flights", "tidied")
        XCTAssertNil(parse(#"{"title": "Book GOA flights and the hotel"}"#), "its own title, case aside")
        XCTAssertNil(parse(#"{"title": "Book Goa\nflights"}"#))
        XCTAssertNil(parse("{\"title\": \"\(String(repeating: "x", count: 121))\"}"))
    }

    func testADueTimeIsATaskTimeToCome() {
        let tomorrowFive = moment(2026, 12, 4, 17)
        XCTAssertEqual(parse(#"{"kind": "task", "due": "tomorrow 5 pm"}"#)?.due, tomorrowFive)
        XCTAssertEqual(parse(#"{"kind": "task", "due": "2026-12-04T17:00"}"#)?.due, tomorrowFive, "ISO, local")
        XCTAssertEqual(parse(#"{"kind": "task", "due": "2026-12-04 17:00"}"#)?.due, tomorrowFive)
        XCTAssertEqual(parse(#"{"kind": "task", "due": "2026-12-04T11:30:00Z"}"#)?.due, tomorrowFive)
        XCTAssertNil(parse(#"{"kind": "task", "due": "2026-12-01T09:00"}"#)?.due, "past")
        XCTAssertNil(parse(#"{"kind": "task", "due": "2028-01-01T09:00"}"#)?.due, "over a year away")
        XCTAssertNil(parse(#"{"kind": "task", "due": "whenever"}"#)?.due)
        XCTAssertNil(parse(#"{"kind": "idea", "due": "tomorrow 5 pm"}"#)?.due, "an idea has no due time")
        XCTAssertEqual(
            parse(#"{"due": "tomorrow 5 pm"}"#), nil, "an Inbox idea stays an idea unless the brain says task")
        let task = BoardEntry(BoardItem(list: .todo, text: "call the bank", created: now), stage: .inbox)
        XCTAssertEqual(
            parse(#"{"due": "tomorrow 5 pm"}"#, task), BoardSuggestion(stage: .anytime, due: tomorrowFive))
    }

    func testASplitIsTwoToSixDistinctParts() {
        let split = parse(#"{"title": "ignored", "split": ["Book Goa flights", "Book the hotel"], "kind": "task"}"#)
        XCTAssertEqual(split?.split, ["Book Goa flights", "Book the hotel"])
        XCTAssertNil(split?.title, "the first part is the title")
        XCTAssertNil(parse(#"{"split": ["Only one"]}"#))
        XCTAssertNil(parse(#"{"split": ["Same", "same"]}"#))
        XCTAssertNil(parse(#"{"split": ["a", "b", "c", "d", "e", "f", "g"]}"#))
        XCTAssertNil(parse(#"{"split": ["Book flights", ""]}"#), "a part that isn't one")
    }

    func testADuplicateMustBeOneOfTheListedNotes() {
        let candidates = ["aaa", "bbb", "ccc"]
        XCTAssertEqual(
            parse(#"{"duplicateOf": 2, "kind": "task"}"#, candidates: candidates), BoardSuggestion(duplicateOf: "bbb"),
            "nothing else: accepting archives it")
        XCTAssertEqual(parse(#"{"duplicateOf": "3"}"#, candidates: candidates)?.duplicateOf, "ccc")
        XCTAssertEqual(parse(##"{"duplicateOf": "#1"}"##, candidates: candidates)?.duplicateOf, "aaa")
        XCTAssertEqual(parse(#"{"duplicateOf": "bbb"}"#, candidates: candidates)?.duplicateOf, "bbb", "by id")
        for value in ["0", "4", "1.5", "true", #""zzz""#, "null"] {
            XCTAssertNil(parse(#"{"duplicateOf": \#(value)}"#, candidates: candidates), value)
        }
    }

    func testADuplicateWithNothingToRepeatIsIgnoredNotACrash() {
        XCTAssertNil(parse(#"{"duplicateOf": 1}"#, candidates: []), "the first note: there's nothing it can repeat")
        XCTAssertNil(parse(#"{"duplicateOf": "1"}"#, candidates: []))
        for huge in ["-9223372036854775808", "9223372036854775807", "1e300", "-1e300", "1.0e2"] {
            XCTAssertNil(parse(#"{"duplicateOf": \#(huge)}"#, candidates: ["aaa"]), huge)
        }

        XCTAssertNil(parse(#"{"duplicateOf": "99999999999999999999999"}"#, candidates: ["aaa"]))
        XCTAssertEqual(parse(#"{"duplicateOf": 1.0}"#, candidates: ["aaa"])?.duplicateOf, "aaa")
        XCTAssertEqual(
            parse(#"{"duplicateOf": 1, "kind": "task"}"#, candidates: []), BoardSuggestion(kind: .task, stage: .anytime),
            "the rest of the reply still counts")
    }

    func testAcceptingASuggestedTimeThatHasPassedPutsTheNoteOnTodayWithoutIt() throws {
        let board = try board()
        let late = try board.capture(.ideas, "call the bank", due: nil, as: BoardCapture(source: .voice))
        try board.setSuggestion(
            late.id, BoardSuggestion(kind: .task, stage: .anytime, due: moment(2026, 12, 3, 9, 30)))
        try board.acceptSuggestion(late.id)
        let accepted = try XCTUnwrap(board.entry(late.id))
        XCTAssertNil(accepted.item.due, "a reminder in the past would pop up at once")
        XCTAssertEqual(accepted.item.list, .todo)
        XCTAssertEqual(accepted.extras.stage, .today)
        XCTAssertEqual(accepted.extras.todayDate, BoardDay(now, in: india))
        XCTAssertNil(accepted.extras.suggestion)

        let atNow = try board.capture(.ideas, "pay the rent", due: nil, as: BoardCapture(source: .voice))
        try board.setSuggestion(atNow.id, BoardSuggestion(kind: .task, due: now))
        try board.acceptSuggestion(atNow.id)
        XCTAssertNil(board.entry(atNow.id)?.item.due, "due right now has passed too")
        XCTAssertEqual(board.entry(atNow.id)?.extras.stage, .today)

        let soon = try board.capture(.ideas, "book flights", due: nil, as: BoardCapture(source: .voice))
        try board.setSuggestion(soon.id, BoardSuggestion(kind: .task, stage: .anytime, due: moment(2026, 12, 4, 9)))
        try board.acceptSuggestion(soon.id)
        XCTAssertEqual(board.entry(soon.id)?.item.due, moment(2026, 12, 4, 9), "a time to come is kept")
        XCTAssertEqual(board.entry(soon.id)?.item.list, .reminders)
        XCTAssertEqual(board.entry(soon.id)?.extras.stage, .anytime)
    }

    func testTheSuggestionPromptNumbersTheNewestOpenNotes() throws {
        let board = try board()
        let old = try board.add(.todo, "Renew passport")
        let done = try board.add(.todo, "Call the plumber")
        try board.setDone(done.id, true)
        let note = try board.capture(.ideas, "renew my passport", due: nil, as: BoardCapture(stage: .inbox))
        let entry = try XCTUnwrap(board.entry(note.id))
        let asked = BoardAI.suggestionPrompt(for: entry, among: board.entries, now: now, timeZone: india)
        XCTAssertEqual(asked.candidates, [old.id], "not itself, not closed notes")
        XCTAssertTrue(asked.prompt.user.contains("New note: Renew my passport"))
        XCTAssertTrue(asked.prompt.user.contains("1. Renew passport"))
        XCTAssertTrue(asked.prompt.user.contains("Today is Thu 3 Dec, 10:00 AM."))
        XCTAssertEqual(
            parse(#"{"duplicateOf": 1}"#, entry, candidates: asked.candidates), BoardSuggestion(duplicateOf: old.id))
    }

    func testAModelThinkingAloudIsLeftOut() {
        let expected = BoardSuggestion(kind: .task, stage: .anytime)
        XCTAssertEqual(parse("<think>\nMaybe {\"kind\": \"idea\"}?\n</think>\n\n{\"kind\": \"task\"}"), expected)
        XCTAssertEqual(parse("Is it {\"kind\": \"idea\"}? No, a chore.\n</think>\n{\"kind\": \"task\"}"), expected,
                       "only the end of the block, when the template opened it")
        XCTAssertNil(parse("<think>\nThe note {\"kind\": \"idea\"} is"), "cut off while thinking")
        XCTAssertEqual(BoardAI.parseSummary("<think>Short.</think>\nPricing for families."), "Pricing for families.")
        XCTAssertNil(BoardAI.parseSummary("<think>\nLet me see what the notes say"))
    }

    // MARK: Summaries

    func testASummaryIsPlainTextTidied() {
        XCTAssertEqual(
            BoardAI.parseSummary("```\nSummary: Pricing for families.\n\n- Monthly plan\n- Student discount\n```"),
            "Pricing for families.\n- Monthly plan\n- Student discount")
        XCTAssertNil(BoardAI.parseSummary("  \n "))
        XCTAssertNil(BoardAI.parseSummary(#"{"summary": "no"}"#))
        let long = String(repeating: "Word word word. ", count: 120)
        let cut = try? XCTUnwrap(BoardAI.parseSummary(long))
        XCTAssertLessThanOrEqual(cut?.count ?? .max, BoardAI.maxSummary)
        XCTAssertEqual(cut?.last, ".", "cut at a sentence")
    }

    func testTheSummaryPromptHasTheBrainstormOrTheList() {
        var storm = BoardEntry(BoardItem(list: .brainstorm, text: "Pricing", created: now))
        storm.extras.notes = "Families pay monthly"
        let one = BoardAI.summaryPrompt(for: [storm])
        XCTAssertTrue(one.user.contains("Brainstorm: Pricing"))
        XCTAssertTrue(one.user.contains("Families pay monthly"))
        let idea = BoardEntry(BoardItem(list: .ideas, text: "Voice game", created: now))
        let list = BoardAI.summaryPrompt(for: [storm, idea])
        XCTAssertTrue(list.user.contains("- Pricing (Families pay monthly)\n- Voice game"))
    }

    // MARK: The daily brief

    /// A Today with a bit of everything: the rent overdue, a must-do, two reminders later, a gym session, three in the
    /// Inbox.
    private func busyBoard() throws -> BoardStore {
        let board = try board()
        try board.add(.reminders, "Pay the rent", due: moment(2026, 12, 3, 9))
        try board.add(.reminders, "Call mom", due: moment(2026, 12, 3, 18, 30))
        try board.add(.reminders, "Stretch", due: moment(2026, 12, 3, 19))
        let form = try board.add(.todo, "Fill in the passport form")
        try board.moveToToday(form.id, mustDo: true)
        let gym = try board.add(.todo, "Gym, legs day")
        try board.moveToToday(gym.id)
        for text in ["a", "b", "c"] {
            try board.capture(.ideas, text, due: nil, as: BoardCapture(stage: .inbox))
        }

        return board
    }

    func testTheBriefTemplateSaysTheDayInTwoToFourSentences() throws {
        let brief = BoardBrief(try busyBoard().views())
        XCTAssertEqual(
            brief.sentences(timeZone: india),
            [
                "“Pay the rent” is overdue.", "Your must-do is “Fill in the passport form”.",
                "2 more are due today: “Call mom” at 6:30 PM and “Stretch” at 7:00 PM.",
                "Your Inbox has 3 notes to sort.",
            ], "the other note on Today gives way to the Inbox")
    }

    func testTheBriefTemplateForQuieterDays() throws {
        let empty = try board()
        XCTAssertEqual(
            BoardBrief(empty.views()).text(timeZone: india), "Nothing is planned for today. Your Inbox is clear.")

        try empty.add(.reminders, "Car service", due: moment(2026, 12, 7, 11))
        XCTAssertEqual(
            BoardBrief(empty.views()).text(timeZone: india),
            "Nothing is planned for today. Next up is “Car service” on Mon 7 Dec. Your Inbox is clear.")

        let planned = try board()
        let gym = try planned.add(.todo, "Gym, legs day")
        try planned.moveToToday(gym.id)
        try planned.capture(.ideas, "x", due: nil, as: BoardCapture(stage: .inbox))
        XCTAssertEqual(
            BoardBrief(planned.views()).text(timeZone: india),
            "Today you planned “Gym, legs day”. Your Inbox has 1 note to sort.")

        let due = try board()
        try due.add(.reminders, "Call mom", due: moment(2026, 12, 3, 18, 30))
        for text in ["One", "Two", "Three"] {
            let note = try due.add(.todo, text)
            try due.moveToToday(note.id, mustDo: true)
        }

        XCTAssertEqual(
            BoardBrief(due.views()).sentences(timeZone: india),
            ["You have 3 must-dos, starting with “Three”.", "“Call mom” is due at 6:30 PM."],
            "two sentences already: the empty Inbox goes without saying")
    }

    func testTheBriefCutsLongTitles() {
        XCTAssertEqual(
            BoardBrief.quote("Fill in the passport renewal form and book the photo studio"),
            "“Fill in the passport renewal form and…”")
        XCTAssertEqual(BoardBrief.quote("Short"), "“Short”")
    }

    func testTheBrainsWordingIsKeptOnlyWhenItSticksToTheFacts() throws {
        let brief = BoardBrief(try busyBoard().views())
        let good = "The rent is overdue, so start there. Then fill in the passport form, and call mom at 6:30 PM."
        XCTAssertEqual(BoardAI.parseBrief("\"" + good + "\"", brief, timeZone: india), good)
        XCTAssertNil(BoardAI.parseBrief("You have 5 things due today.", brief, timeZone: india), "a made-up count")
        XCTAssertNil(BoardAI.parseBrief("Call mom at 4 PM.", brief, timeZone: india), "a made-up time")
        XCTAssertNil(BoardAI.parseBrief("- Pay the rent\n- Call mom", brief, timeZone: india), "a list")
        XCTAssertNil(
            BoardAI.parseBrief("Overdue: “Pay the rent”\nInbox: 3 notes to sort", brief, timeZone: india),
            "the facts listed back")
        XCTAssertEqual(
            BoardAI.parseBrief("The rent is overdue.\nCall mom at 6:30 PM.", brief, timeZone: india),
            "The rent is overdue. Call mom at 6:30 PM.")
        for quoted in ["“Pay the rent” is overdue, then call mom at 6:30 PM.", "First of all, “Pay the rent”"] {
            XCTAssertEqual(BoardAI.parseBrief(quoted, brief, timeZone: india), quoted, "a title's quotes stay")
        }

        XCTAssertEqual(BoardAI.parseBrief("“Pay the rent first.”", brief, timeZone: india), "Pay the rent first.")
        XCTAssertNil(BoardAI.parseBrief(String(repeating: "Busy day. ", count: 8), brief, timeZone: india))
        XCTAssertNil(BoardAI.parseBrief("", brief, timeZone: india))
        let prompt = BoardAI.briefPrompt(brief, timeZone: india)
        XCTAssertTrue(prompt.user.contains("- Overdue: “Pay the rent”, was due Thu 3 Dec 9:00 AM"))
        XCTAssertTrue(prompt.user.contains("- Inbox: 3 notes to sort"))
    }

    // MARK: The weekly review

    func testTheReviewsStepsAndTheirNotes() throws {
        let board = try busyBoard()
        try board.add(.reminders, "Car service", due: moment(2026, 12, 7, 11))
        try board.add(.reminders, "Renew insurance", due: moment(2026, 12, 20, 11))
        try board.add(.todo, "Buy stamps")
        let sitar = try board.add(.todo, "Learn the sitar")
        try board.setStage(sitar.id, .someday)
        let review = BoardReview(board.views())
        XCTAssertEqual(review.entries(.inbox).map(\.item.text), ["C", "B", "A"])
        XCTAssertEqual(
            review.entries(.dueSoon).map(\.item.text), ["Pay the rent", "Call mom", "Stretch", "Car service"],
            "overdue and the next 7 days, earliest first")
        XCTAssertEqual(review.overdue, 1)
        XCTAssertEqual(review.entries(.anytime).map(\.item.text), ["Buy stamps"])
        XCTAssertEqual(review.entries(.someday).map(\.item.text), ["Learn the sitar"])
        XCTAssertEqual(
            BoardReviewStep.allCases.map(\.title), ["Inbox", "Overdue & upcoming", "Anytime check", "Someday"])
        XCTAssertEqual(BoardReviewStep.inbox.next, .dueSoon)
        XCTAssertNil(BoardReviewStep.someday.next)
    }

    func testEachStepsKeys() {
        XCTAssertEqual(BoardReview.action(for: "T", in: .inbox), .today)
        XCTAssertEqual(BoardReview.action(for: "i", in: .inbox), .idea)
        XCTAssertNil(BoardReview.action(for: "d", in: .inbox), "nothing in the Inbox is done yet")
        XCTAssertEqual(BoardReview.action(for: "d", in: .dueSoon), .done)
        XCTAssertEqual(BoardReview.action(for: "z", in: .dueSoon), .snooze)
        XCTAssertEqual(BoardReview.action(for: "k", in: .anytime), .keep)
        XCTAssertEqual(BoardReview.action(for: "a", in: .someday), .anytime)
        XCTAssertNil(BoardReview.action(for: "q", in: .someday))
        for step in BoardReviewStep.allCases {
            let keys = step.actions.map(\.key)
            XCTAssertEqual(Set(keys).count, keys.count, "\(step): one action a key")
        }
    }

    func testTheReviewsActionsOnTheBoard() throws {
        let board = try board()
        let inbox = try board.capture(.ideas, "call the bank", due: nil, as: BoardCapture(stage: .inbox))
        try board.review(inbox.id, .anytime)
        XCTAssertEqual(board.entry(inbox.id)?.extras.kind, .task, "from the Inbox, Anytime makes it a task")
        XCTAssertEqual(board.entry(inbox.id)?.extras.stage, .anytime)

        let rent = try board.add(.reminders, "Pay the rent", due: moment(2026, 12, 3, 9))
        try board.review(rent.id, .snooze)
        XCTAssertEqual(board.items.first { $0.id == rent.id }?.due, moment(2026, 12, 4, 9), "tomorrow at 9 AM")

        let sitar = try board.add(.todo, "Learn the sitar")
        try board.setStage(sitar.id, .someday)
        try board.review(sitar.id, .anytime)
        XCTAssertEqual(board.entry(sitar.id)?.extras.kind, .task)
        XCTAssertEqual(board.entry(sitar.id)?.extras.stage, .anytime)
        try board.review(sitar.id, .keep)
        XCTAssertEqual(board.entry(sitar.id)?.extras.stage, .anytime)
        try board.review(sitar.id, .archive)
        XCTAssertEqual(board.entry(sitar.id)?.extras.stage, .archived)
        try board.review(rent.id, .done)
        XCTAssertEqual(board.items.first { $0.id == rent.id }?.done, true)
    }

    // MARK: The voice grammar

    func testWhatsOnTodayAsksForTheBrief() {
        for said in [
            "what's on today", "What’s on today?", "whats on for today", "what is on my plate today",
            "what's my day look like", "what does my day look like?", "what's today looking like",
            "what do I have today", "what have I got on today", "give me my daily brief", "read the daily briefing",
            "brief me", "brief me on my day", "so what's on my agenda today", "daily brief",
        ] {
            XCTAssertEqual(BoardGrammar.parse(said, now: now, timeZone: india)?.action, .brief, said)
        }
    }

    func testWeeklyReviewOpensIt() {
        for said in ["weekly review", "start my weekly review", "let's do the weekly review", "open weekly review",
                     "review my week"] {
            XCTAssertEqual(BoardGrammar.parse(said, now: now, timeZone: india)?.action, .review, said)
        }
    }

    func testTheBriefAndReviewDoNotTakeOtherWords() {
        for said in [
            "what's on today's news", "what's on TV today", "what's on the screen", "make it brief",
            "what's the weather today", "remind me to do my weekly review on Friday",
            "add weekly review to my to-do list",
            "note down weekly review ideas",
        ] {
            let intent = BoardGrammar.parse(said, now: now, timeZone: india)
            XCTAssertNotEqual(intent?.action, .brief, said)
            XCTAssertNotEqual(intent?.action, .review, said)
        }

        XCTAssertNil(
            BoardGrammar.parse("what's on today", now: now, explicitOnly: true, timeZone: india),
            "dictation types it")
        XCTAssertEqual(
            BoardGrammar.parse("remind me to do my weekly review on Friday", now: now, timeZone: india)?.action, .add)
    }
}
