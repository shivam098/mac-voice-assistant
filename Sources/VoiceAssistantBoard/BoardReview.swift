import Foundation

/// A step of the weekly review (the Idea Board revamp, phase 4), in the order the sheet goes through them: sort the
/// Inbox, look at what's overdue and due in the coming week, check Anytime is still worth doing, and look over Someday.
public enum BoardReviewStep: Int, CaseIterable, Sendable {
    case inbox
    case dueSoon
    case anytime
    case someday

    public var title: String {
        switch self {
        case .inbox: return "Inbox"
        case .dueSoon: return "Overdue & upcoming"
        case .anytime: return "Anytime check"
        case .someday: return "Someday"
        }
    }

    /// What the step asks.
    public var prompt: String {
        switch self {
        case .inbox: return "Give everything captured this week a place."
        case .dueSoon: return "What's overdue or due in the next 7 days: still right?"
        case .anytime: return "Is each of these still worth doing? Pull some onto Today, or let them go."
        case .someday: return "Anything here ready to start? Bring it back, or archive what you'll never do."
        }
    }

    /// Its one-key actions, in the order its bar shows them.
    public var actions: [BoardReviewAction] {
        switch self {
        case .inbox: return [.today, .anytime, .idea, .someday, .archive]
        case .dueSoon: return [.done, .today, .snooze, .archive]
        case .anytime: return [.today, .keep, .someday, .done, .archive]
        case .someday: return [.anytime, .today, .keep, .archive]
        }
    }

    /// The step after this one; nil after the last.
    public var next: BoardReviewStep? { BoardReviewStep(rawValue: rawValue + 1) }

    public var previous: BoardReviewStep? { BoardReviewStep(rawValue: rawValue - 1) }
}

/// What a key does to the selected note in the weekly review.
public enum BoardReviewAction: String, CaseIterable, Sendable {
    /// On Today, from today.
    case today
    /// A task in Anytime (from the Inbox), or back to Anytime (from Someday).
    case anytime
    /// An idea, in Anytime.
    case idea
    case someday
    /// Ticked off.
    case done
    /// Its due time moves to tomorrow at 9 AM.
    case snooze
    /// Still right as it is: on to the next note.
    case keep
    case archive

    /// The key that does it.
    public var key: Character {
        switch self {
        case .today: return "t"
        case .anytime: return "a"
        case .idea: return "i"
        case .someday: return "s"
        case .done: return "d"
        case .snooze: return "z"
        case .keep: return "k"
        case .archive: return "x"
        }
    }

    public var title: String {
        switch self {
        case .today: return "Today"
        case .anytime: return "Anytime"
        case .idea: return "Idea"
        case .someday: return "Someday"
        case .done: return "Done"
        case .snooze: return "Tomorrow 9 AM"
        case .keep: return "Keep"
        case .archive: return "Archive"
        }
    }
}

/// The weekly review's notes as `views` sees the board: each step's notes and how many, and which key does what. Pure:
/// the sheet reads it again after every change.
public struct BoardReview: Sendable {
    /// How far ahead "upcoming" looks.
    public static let horizonDays = 7

    public let views: BoardViews

    public init(_ views: BoardViews) {
        self.views = views
    }

    /// The step's open notes: the Inbox's newest first; what's overdue or due within `horizonDays`, earliest first;
    /// Anytime and Someday as their lists show them.
    public func entries(_ step: BoardReviewStep) -> [BoardEntry] {
        switch step {
        case .inbox:
            return views.inbox()
        case .dueSoon:
            let tomorrow = views.day.next(in: views.timeZone).start(in: views.timeZone)
            let end = Calendar.gregorian(views.timeZone).date(byAdding: .day, value: Self.horizonDays, to: tomorrow)
                ?? tomorrow
            return views.entries.enumerated()
                .filter { !$0.element.isClosed && ($0.element.item.due.map { $0 < end } ?? false) }
                .sorted { a, b in
                    let x = a.element.item.due ?? .distantFuture, y = b.element.item.due ?? .distantFuture
                    return x != y ? x < y : a.offset < b.offset
                }
                .map(\.element)
        case .anytime:
            return views.anytime()
        case .someday:
            return views.someday()
        }
    }

    public func count(_ step: BoardReviewStep) -> Int { entries(step).count }

    /// How many of the step's notes are overdue (the second step's count says so).
    public var overdue: Int { entries(.dueSoon).filter(views.isOverdue).count }

    /// The step's action for a key typed without modifiers; nil when the key does nothing there.
    public static func action(for key: Character, in step: BoardReviewStep) -> BoardReviewAction? {
        let typed = Character(key.lowercased())
        return step.actions.first { $0.key == typed }
    }
}

extension BoardStore {
    /// Does a weekly review action to the note (`BoardReviewAction`): from the Inbox, Anytime makes it a task and Idea
    /// an idea, both in Anytime; elsewhere Anytime moves it there. Snooze moves its due time to tomorrow at 9 AM on the
    /// board's clock. Keep changes nothing.
    public func review(_ id: String, _ action: BoardReviewAction) throws {
        guard let entry = entry(id) else { return }
        switch action {
        case .today:
            try moveToToday(id)
        case .anytime:
            if entry.extras.stage == .inbox {
                try setKind(id, .task)
            }

            try setStage(id, .anytime)
        case .idea:
            try setKind(id, .idea)
            try setStage(id, .anytime)
        case .someday:
            try setStage(id, .someday)
        case .done:
            try setDone(id, true)
        case .snooze:
            let tomorrow = BoardDay(now, in: timeZone).next(in: timeZone)
            let nine = Calendar.gregorian(timeZone).date(
                from: DateComponents(year: tomorrow.year, month: tomorrow.month, day: tomorrow.day, hour: 9))
            try snooze(id, until: nine ?? tomorrow.start(in: timeZone).addingTimeInterval(9 * 3600))
        case .keep:
            break
        case .archive:
            try archive(id)
        }
    }
}

extension Calendar {
    /// The Gregorian calendar on `timeZone`'s wall clock.
    static func gregorian(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }
}
