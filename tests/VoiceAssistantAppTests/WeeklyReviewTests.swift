import AppKit
import VoiceAssistantBoard
import XCTest
@testable import VoiceAssistantApp

/// The weekly review: its sheet's model (steps, counts, one-key actions), opening it from the board and by voice, its
/// weekly reminder (the time Settings keeps, when it comes, its card), and "what's on today" said aloud.
@MainActor
final class WeeklyReviewTests: XCTestCase {
    func testTheSheetGoesThroughTheStepsWithOneKeyActions() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let board = try rig.board()
        let call = try board.capture(.ideas, "call the bank", due: nil, as: BoardCapture(source: .voice))
        let goa = try board.capture(.ideas, "goa trip", due: nil, as: BoardCapture(source: .voice))
        let rent = try board.add(.reminders, "Pay the rent", due: PageRig.date("2026-11-26 10:00"))
        try board.add(.reminders, "Car service", due: PageRig.date("2026-11-30 11:00"))
        try board.add(.todo, "Buy stamps")
        let model = rig.ideas(board)
        XCTAssertNil(model.review)
        model.startWeeklyReview()
        let review = try XCTUnwrap(model.review)

        XCTAssertEqual(review.step, .inbox)
        XCTAssertEqual(review.counts, [.inbox: 2, .dueSoon: 2, .anytime: 1, .someday: 0])
        XCTAssertEqual(review.overdue, 1)
        XCTAssertEqual(review.rows.map(\.title), ["Goa trip", "Call the bank"])
        XCTAssertEqual(review.selection, goa.id, "the first note is selected")

        XCTAssertTrue(review.key(.character("i")))
        XCTAssertEqual(board.entry(goa.id)?.extras.kind, .idea)
        XCTAssertEqual(board.entry(goa.id)?.extras.stage, .anytime)
        XCTAssertEqual(review.selection, call.id, "the next note takes its place")
        XCTAssertFalse(review.key(.character("d")), "nothing in the Inbox is done yet")
        XCTAssertTrue(review.key(.character("t")))
        XCTAssertEqual(board.entry(call.id)?.extras.stage, .today)
        XCTAssertEqual(review.counts[.inbox], 0)
        XCTAssertEqual(review.handled, 2)

        XCTAssertTrue(review.key(.enter))
        XCTAssertEqual(review.step, .dueSoon)
        XCTAssertEqual(review.rows.map(\.title), ["Pay the rent", "Car service"])
        XCTAssertEqual(review.rows.first?.overdue, true)
        XCTAssertTrue(review.key(.character("z")))
        XCTAssertEqual(board.items.first { $0.id == rent.id }?.due, PageRig.date("2026-11-27 09:00"))
        XCTAssertEqual(review.overdue, 0)

        review.arrow(right: true)
        XCTAssertEqual(review.step, .anytime)
        XCTAssertEqual(review.rows.map(\.title), ["Goa trip", "Buy stamps"])
        XCTAssertTrue(review.key(.character("k")), "keep: on to the next")
        XCTAssertEqual(review.rows.count, 2)
        XCTAssertEqual(review.selection, review.rows.last?.id)
        review.arrow(right: false)
        XCTAssertEqual(review.step, .dueSoon)
        review.go(to: .someday)
        XCTAssertTrue(review.rows.isEmpty)
        XCTAssertNil(review.selection)
        XCTAssertFalse(review.key(.character("x")), "nothing selected, nothing to do")

        XCTAssertTrue(review.key(.enter), "after the last step it closes")
        XCTAssertNil(model.review)
        model.startWeeklyReview()
        XCTAssertTrue(model.review?.key(.escape) ?? false)
        XCTAssertNil(model.review)
    }

    func testTheReviewsTimeAsSettingsWritesIt() {
        XCTAssertEqual(WeeklyReviewTime.standard.label, "Friday 5:00 PM")
        XCTAssertEqual(WeeklyReviewTime.parse("Friday 5:00 PM"), .standard)
        XCTAssertEqual(WeeklyReviewTime.parse("fri 17:00"), .standard)
        XCTAssertEqual(WeeklyReviewTime.parse(" Friday at 5pm "), .standard)
        XCTAssertEqual(WeeklyReviewTime.parse("Sunday 9:30 am"), WeeklyReviewTime(weekday: 1, hour: 9, minute: 30))
        XCTAssertEqual(WeeklyReviewTime.parse("Thurs 12 AM"), WeeklyReviewTime(weekday: 5, hour: 0, minute: 0))
        XCTAssertEqual(WeeklyReviewTime.parse("tues 12 pm")?.label, "Tuesday 12:00 PM")
        for wrong in ["", "Friday", "5 PM", "Fryday 5 PM", "Friday 13 PM", "Friday 25:00", "Friday 5:60", "Fr 5 PM"] {
            XCTAssertNil(WeeklyReviewTime.parse(wrong), wrong)
        }
    }

    func testTheReminderComesOnceAWeekWithinItsWindow() {
        let zone = PageRig.timeZone
        // Thursday 26 November 2026.
        let friday = PageRig.date("2026-11-27 17:00")
        let time = WeeklyReviewTime.standard
        XCTAssertNil(time.due(now: PageRig.date("2026-11-27 16:59"), shown: nil, timeZone: zone))
        XCTAssertEqual(time.due(now: friday, shown: nil, timeZone: zone), friday)
        XCTAssertEqual(
            time.due(now: PageRig.date("2026-11-28 04:30"), shown: nil, timeZone: zone), friday,
            "the Mac woke up that night")
        XCTAssertNil(time.due(now: PageRig.date("2026-11-28 05:01"), shown: nil, timeZone: zone), "too late")
        XCTAssertNil(time.due(now: PageRig.date("2026-11-27 18:00"), shown: friday, timeZone: zone), "shown already")
        XCTAssertEqual(
            time.due(now: PageRig.date("2026-12-04 17:05"), shown: friday, timeZone: zone),
            PageRig.date("2026-12-04 17:00"), "next week")
    }

    func testTheReminderCardOpensTheReviewOrComesBackLater() {
        let now = Locked(PageRig.date("2026-11-27 16:00"))
        var cards: [CardRecorder] = []
        var opened = 0
        let reminder = WeeklyReviewReminder(
            time: .standard, clock: { now.value }, timeZone: PageRig.timeZone,
            makeCard: { item, answer in
                let card = CardRecorder(text: item.text, answer: answer)
                cards.append(card)
                return card
            },
            area: { CGRect(x: 0, y: 0, width: 1440, height: 900) }, open: { opened += 1 })
        reminder.check()
        XCTAssertTrue(cards.isEmpty, "not before Friday 5 PM")

        now.value = PageRig.date("2026-11-27 17:00")
        reminder.check()
        reminder.check()
        XCTAssertEqual(cards.map(\.text), [WeeklyReviewReminder.text])
        XCTAssertTrue(cards[0].shown)
        cards[0].answer(.snooze(.oneHour))
        XCTAssertTrue(cards[0].closed)
        reminder.check()
        XCTAssertEqual(cards.count, 1)
        now.value = PageRig.date("2026-11-27 18:00")
        reminder.check()
        XCTAssertEqual(cards.count, 2, "back after its snooze")
        cards[1].answer(.openBoard)
        XCTAssertEqual(opened, 1)
        now.value = PageRig.date("2026-11-27 20:00")
        reminder.check()
        XCTAssertEqual(cards.count, 2, "once a week")
        reminder.stop()
    }

    func testAnAnsweredCardStaysAnsweredAfterARestart() {
        let folder = TempFolder()
        defer { folder.remove() }
        let path = folder.file("app-state.json")
        let now = Locked(PageRig.date("2026-11-27 17:00"))
        var cards: [CardRecorder] = []
        let launch = {
            WeeklyReviewReminder(
                time: .standard, clock: { now.value }, timeZone: PageRig.timeZone,
                makeCard: { item, answer in
                    let card = CardRecorder(text: item.text, answer: answer)
                    cards.append(card)
                    return card
                },
                area: { nil }, state: AppState(path: path), open: {})
        }

        let first = launch()
        first.check()
        XCTAssertEqual(cards.count, 1)
        first.stop()
        let reopened = launch()
        reopened.check()
        XCTAssertEqual(cards.count, 2, "a card still open when the app quit comes again")
        cards[1].answer(.done)
        reopened.stop()

        now.value = PageRig.date("2026-11-27 18:00")
        let restarted = launch()
        restarted.check()
        XCTAssertEqual(cards.count, 2, "Done is remembered: a restart within the window doesn't bring it back")
        restarted.stop()

        let snoozing = WeeklyReviewReminder(
            time: .standard, clock: { now.value }, timeZone: PageRig.timeZone,
            makeCard: { item, answer in
                let card = CardRecorder(text: item.text, answer: answer)
                cards.append(card)
                return card
            },
            area: { nil }, state: AppState(path: path), open: {})
        now.value = PageRig.date("2026-12-04 17:00")
        snoozing.check()
        XCTAssertEqual(cards.count, 3, "next week")
        cards[2].answer(.snooze(.oneHour))
        snoozing.stop()
        let afterSnooze = launch()
        XCTAssertEqual(afterSnooze.snoozedUntil, PageRig.date("2026-12-04 18:00"))
        now.value = PageRig.date("2026-12-04 17:30")
        afterSnooze.check()
        XCTAssertEqual(cards.count, 3, "still snoozed after a restart")
        now.value = PageRig.date("2026-12-04 18:00")
        afterSnooze.check()
        XCTAssertEqual(cards.count, 4, "back when its snooze ends")
        afterSnooze.stop()
    }

    func testTheSettingIsOffUntilSwitchedOnAndItsTimeIsChecked() {
        let rig = PageRig()
        defer { rig.folder.remove() }
        XCTAssertFalse(AppSettings().weeklyReviewReminder)
        XCTAssertEqual(AppSettings().weeklyReviewTime, "Friday 5:00 PM")
        let model = rig.settings()
        let field = { (key: String) in model.fields[model.index(key)] }
        XCTAssertEqual(field("weeklyReviewReminder").text, "False")
        XCTAssertEqual(field("weeklyReviewTime").text, "Friday 5:00 PM")
        model.fields[model.index("weeklyReviewReminder")].text = "True"
        model.fields[model.index("weeklyReviewTime")].text = "sun 9:30 am"
        XCTAssertTrue(model.save())
        let saved = AppSettings.loadOrCreate(from: rig.paths.settingsFile)
        XCTAssertTrue(saved.weeklyReviewReminder)
        XCTAssertEqual(saved.weeklyReviewTime, "Sunday 9:30 AM")
        model.fields[model.index("weeklyReviewTime")].text = "someday"
        XCTAssertFalse(model.save())
        XCTAssertEqual(
            model.message, "Not saved: “When” for the weekly review needs a day and a time, like Friday 5 PM.")
        XCTAssertEqual(AppSettings.loadOrCreate(from: rig.paths.settingsFile).weeklyReviewTime, "Sunday 9:30 AM")
    }

    func testVoiceOpensTheReviewAndSaysTheBrief() async throws {
        let rig = try AppUIRig()
        rig.makeUI()
        let host = rig.host
        host.raise(host.weeklyReviewRequested, ())
        let opened = await rig.until { rig.window.weeklyReviews == 1 }
        XCTAssertTrue(opened)

        host.raise(host.speakRequested, "Nothing is planned for today. Your Inbox is clear.")
        let said = await rig.until { rig.spoken.count == 1 }
        XCTAssertTrue(said)
        XCTAssertEqual(rig.spoken, ["Nothing is planned for today. Your Inbox is clear."])
        XCTAssertTrue(host.speaking.value, "what the microphone hears just after is its echo")
        let quiet = await rig.until { !host.speaking.value }
        XCTAssertTrue(quiet)
        await rig.close()
    }

    func testTheReminderStartsWithTheUIOnlyWhenSwitchedOn() async throws {
        let rig = try AppUIRig()
        rig.makeUI()
        XCTAssertNil(rig.ui.weeklyReminder)
        await rig.close()

        let on = try AppUIRig()
        var settings = AppSettings()
        settings.weeklyReviewReminder = true
        settings.weeklyReviewTime = "Sunday 9:30 AM"
        on.makeUI(settings: settings)
        XCTAssertEqual(on.ui.weeklyReminder?.time, WeeklyReviewTime(weekday: 1, hour: 9, minute: 30))
        await on.close()
    }
}
