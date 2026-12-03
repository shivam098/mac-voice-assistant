import AppKit
import Foundation
import VoiceAssistantBoard

/// When the weekly review's reminder comes (settings.json's `weeklyReviewTime`): a day of the week and a time on the
/// Mac's clock, "Friday 5:00 PM" by default.
public struct WeeklyReviewTime: Equatable, Sendable {
    /// The day as `Calendar` numbers it: 1 is Sunday, 7 Saturday.
    public var weekday: Int
    public var hour: Int
    public var minute: Int

    public init(weekday: Int, hour: Int, minute: Int) {
        self.weekday = weekday
        self.hour = hour
        self.minute = minute
    }

    /// Friday at 5 PM.
    public static let standard = WeeklyReviewTime(weekday: 6, hour: 17, minute: 0)

    /// How long after its time the reminder still comes (the Mac was asleep, or the app started later that evening).
    public static let window: TimeInterval = 12 * 3600

    private static let days = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]

    /// "Friday 5 PM", "fri 17:00", "Sunday at 9:30 am", "Saturday 10"; nil for anything else. A day's name may be
    /// cut to three letters (or "tues", "thur", "thurs"); a time without AM or PM is on the 24-hour clock.
    public static func parse(_ text: String) -> WeeklyReviewTime? {
        let pattern = #"^\s*([a-z]+)[\s,]+(?:at\s+)?(\d{1,2})(?:[:.](\d{2}))?\s*(am|pm|a\.m\.|p\.m\.)?\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let lowered = text.lowercased()
        let whole = NSRange(lowered.startIndex..., in: lowered)
        guard let match = regex.firstMatch(in: lowered, range: whole) else { return nil }
        let group = { (index: Int) -> String? in
            Range(match.range(at: index), in: lowered).map { String(lowered[$0]) }
        }

        guard let name = group(1), name.count >= 3,
              let day = days.firstIndex(where: { $0.hasPrefix(name) && (name.count == 3 || $0 == name || cut(name)) }),
              var hour = group(2).flatMap({ Int($0) })
        else { return nil }

        let minute = group(3).flatMap { Int($0) } ?? 0
        if let half = group(4) {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (half.hasPrefix("p") ? 12 : 0)
        }

        guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return WeeklyReviewTime(weekday: day + 1, hour: hour, minute: minute)
    }

    private static func cut(_ name: String) -> Bool { ["tues", "thur", "thurs"].contains(name) }

    /// As Settings writes it: "Friday 5:00 PM".
    public var label: String {
        let half = hour < 12 ? "AM" : "PM"
        let twelve = hour % 12 == 0 ? 12 : hour % 12
        let day = Self.days[max(0, min(6, weekday - 1))]
        let minutes = (minute < 10 ? "0" : "") + "\(minute)"
        return day.prefix(1).uppercased() + day.dropFirst() + " \(twelve):\(minutes) \(half)"
    }

    /// The last time it came round, at or before `now`, on `timeZone`'s wall clock.
    public func latest(atOrBefore now: Date, timeZone: TimeZone) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.nextDate(
            after: now.addingTimeInterval(1), matching: DateComponents(hour: hour, minute: minute, weekday: weekday),
            matchingPolicy: .nextTime, direction: .backward)
    }

    /// The time the reminder is for, when it should show at `now`: its time has come round within `window`, and the
    /// reminder last shown (`shown`) was for an earlier one. Nil otherwise.
    public func due(now: Date, shown: Date?, timeZone: TimeZone) -> Date? {
        guard let slot = latest(atOrBefore: now, timeZone: timeZone), now.timeIntervalSince(slot) < Self.window,
              shown.map({ $0 < slot }) ?? true
        else { return nil }
        return slot
    }
}

/// The weekly review's reminder (Settings › Idea board, off until switched on): when its time comes round, a card like
/// a reminder's, "Time for your weekly review", in the top-right corner (reminder cards stack in the bottom-right).
/// Open board opens the review; Snooze brings the card back later; Done puts it away until next week. It's checked
/// every minute while the app runs. Once the card is answered, that (and a snooze's end) is kept in app-state.json, so
/// a restart within its window (every Settings change is one) doesn't bring it back; a card still open when the app
/// quits comes again.
@MainActor
final class WeeklyReviewReminder {
    static let checkInterval: TimeInterval = 60
    static let text = "Time for your weekly review: sort the Inbox and look over the week ahead."

    let time: WeeklyReviewTime
    private let clock: () -> Date
    private let timeZone: TimeZone
    private let makeCard: ReminderCards.MakeCard
    private let area: @MainActor () -> CGRect?
    private let open: @MainActor () -> Void
    private let state: AppState
    private(set) var card: ReminderCardWindow?
    /// The time the card last showed for.
    private(set) var shown: Date?
    private(set) var snoozedUntil: Date?
    private var timer: Timer?

    /// - Parameter state: Where the card's last time and its snooze are kept between launches; none by default.
    init(
        time: WeeklyReviewTime, clock: @escaping () -> Date, timeZone: TimeZone,
        makeCard: @escaping ReminderCards.MakeCard,
        area: @escaping @MainActor () -> CGRect? = { (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame },
        state: AppState = AppState(path: nil), open: @escaping @MainActor () -> Void
    ) {
        self.time = time
        self.clock = clock
        self.timeZone = timeZone
        self.makeCard = makeCard
        self.area = area
        self.state = state
        self.open = open
        let saved = state.values
        shown = saved.weeklyReviewShown
        snoozedUntil = saved.weeklyReviewSnoozedUntil
    }

    func start() {
        stop()
        let timer = Timer(timeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.check()
            }
        }

        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        check()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        card?.close()
        card = nil
    }

    /// Shows the card if its time (or a snooze's end) has come and it isn't showing.
    func check() {
        guard card == nil else { return }
        let now = clock()
        if let until = snoozedUntil {
            if now >= until {
                snoozedUntil = nil
                show(now)
            }

            return
        }

        if let slot = time.due(now: now, shown: shown, timeZone: timeZone) {
            shown = slot
            show(now)
        }
    }

    private func show(_ now: Date) {
        Log.info("weekly review reminder shown")
        let item = BoardItem(text: Self.text, created: now, due: now)
        let card = makeCard(item) { [weak self] (answer: ReminderAnswer) in self?.answered(answer) }
        self.card = card
        if let area = area() {
            let size = card.size
            let origin = CGPoint(x: area.maxX - size.width - 16, y: area.maxY - size.height - 16)
            card.place(CGRect(origin: origin, size: size))
        }

        card.show()
    }

    private func answered(_ answer: ReminderAnswer) {
        card?.close()
        card = nil
        if case .snooze(let choice) = answer {
            snoozedUntil = choice.until(clock(), timeZone: timeZone)
        }

        let shown = self.shown, until = snoozedUntil
        state.update { values in
            values.weeklyReviewShown = shown
            values.weeklyReviewSnoozedUntil = until
        }

        if answer == .openBoard {
            open()
        }
    }
}
