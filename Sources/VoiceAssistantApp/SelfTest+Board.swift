import Foundation
import ThumbFreeCore
import VoiceAssistantBoard

/// The self-test's board lines besides `expectboard`: `expectnote`, `quickentry` and `clockat` (`SelfTest`). They read
/// and write only the self-test's own board, in memory, so their output may name its lists, stages and times.
extension SelfTest {
    /// A moment on the board's wall clock as a script writes it: "HH:mm" (that day), "+<days> HH:mm" (days from that
    /// day; "-1" is the day before) or "yyyy-MM-dd HH:mm".
    struct BoardTime: Equatable {
        enum Day: Equatable {
            case relative(Int)
            case date(BoardDay)
        }

        var day: Day
        var hour: Int
        var minute: Int

        init(day: Day, hour: Int, minute: Int) {
            self.day = day
            self.hour = hour
            self.minute = minute
        }

        /// Nil for anything else.
        init?(_ text: String) {
            let words = DotNet.trim(text).split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard (1...2).contains(words.count), let time = Self.clockTime(words[words.count - 1]) else { return nil }
            if words.count == 1 {
                day = .relative(0)
            } else if let first = words[0].first, first == "+" || first == "-",
                      words[0].dropFirst().allSatisfy({ $0.isASCII && $0.isNumber }), let days = Int(words[0]) {
                day = .relative(days)
            } else if let date = BoardDay(words[0]) {
                day = .date(date)
            } else {
                return nil
            }

            hour = time.hour
            minute = time.minute
        }

        /// The moment, with "that day" being `now`'s on `timeZone`'s wall clock.
        func resolve(now: Date, timeZone: TimeZone) -> Date? {
            let calendar = Self.calendar(timeZone)
            let date: DateComponents
            switch day {
            case .relative(let days):
                guard let shifted = calendar.date(byAdding: .day, value: days, to: calendar.startOfDay(for: now))
                else { return nil }
                date = calendar.dateComponents([.year, .month, .day], from: shifted)
            case .date(let given):
                date = DateComponents(year: given.year, month: given.month, day: given.day)
            }

            return calendar.date(
                from: DateComponents(year: date.year, month: date.month, day: date.day, hour: hour, minute: minute))
        }

        /// "+1 17:00": `date` as days from `now`'s day and the time on `timeZone`'s wall clock.
        static func describe(_ date: Date, now: Date, timeZone: TimeZone) -> String {
            let calendar = calendar(timeZone)
            let days = calendar.dateComponents(
                [.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
            let time = calendar.dateComponents([.hour, .minute], from: date)
            return (days < 0 ? "\(days)" : "+\(days)")
                + String(format: " %02d:%02d", time.hour ?? 0, time.minute ?? 0)
        }

        /// "9:00" or "17:30".
        private static func clockTime(_ text: String) -> (hour: Int, minute: Int)? {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, (1...2).contains(parts[0].count), parts[1].count == 2,
                  parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
                  let hour = Int(parts[0]), let minute = Int(parts[1]),
                  (0...23).contains(hour), (0...59).contains(minute)
            else { return nil }
            return (hour, minute)
        }

        private static func calendar(_ timeZone: TimeZone) -> Calendar {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            return calendar
        }
    }

    /// An `expectnote` line: the note's exact text, then the properties to check, each `key=value`, separated by "|".
    struct NoteCheck: Equatable {
        enum Due: Equatable {
            case noTime
            case at(BoardTime)
        }

        var text: String
        var list: BoardList?
        var stage: BoardStage?
        var due: Due?
        var source: BoardSource?
        var transcript: Bool?
        var done: Bool?

        /// Throws `FormatException` for a property it doesn't know or a value it can't read.
        init(_ spec: String) throws {
            let parts = spec.components(separatedBy: "|").map { DotNet.trim($0) }
            text = parts[0]
            if text.isEmpty {
                throw FormatException(message: "expectnote needs the note's text before its properties.")
            }

            for part in parts.dropFirst() {
                let (key, value) = try SelfTest.property(part, "expectnote")
                let bad = FormatException(message: "The expectnote value '\(value)' isn't a \(key) it knows.")
                switch key {
                case "list":
                    guard let named = SelfTest.boardList(value) else { throw bad }
                    list = named
                case "stage":
                    guard let named = BoardStage(rawValue: DotNet.lowerInvariant(value)) else { throw bad }
                    stage = named
                case "due":
                    if DotNet.equalsOrdinalIgnoreCase(value, "none") {
                        due = .noTime
                    } else if let time = BoardTime(value) {
                        due = .at(time)
                    } else {
                        throw bad
                    }
                case "source":
                    guard let named = BoardSource.allCases.first(where: {
                        DotNet.equalsOrdinalIgnoreCase($0.rawValue, value)
                    }) else { throw bad }
                    source = named
                case "transcript":
                    guard let yes = SelfTest.yesOrNo(value) else { throw bad }
                    transcript = yes
                case "done":
                    guard let yes = SelfTest.yesOrNo(value) else { throw bad }
                    done = yes
                default:
                    throw FormatException(message: "The expectnote property '\(key)' isn't one it knows.")
                }
            }
        }

        /// The PASS or FAIL line for the board's newest note with this text. A FAIL names each property that differs
        /// with the note's own value (the self-test's board, never the user's); the text is never written.
        func result(on board: BoardStore) -> String {
            let notes = board.items.count
            guard let entry = board.entries.last(where: { DotNet.ordinalEquals($0.item.text, text) }) else {
                return "   FAIL: board has no such note (notes=\(notes))"
            }

            var checked: [String] = []
            var differs: [String] = []
            func check(_ key: String, _ same: Bool, _ actual: String) {
                checked.append(key)
                if !same {
                    differs.append("\(key)=\(actual)")
                }
            }

            if let list {
                check("list", entry.item.list == list, entry.item.list.rawValue)
            }

            if let stage {
                check("stage", entry.extras.stage == stage, entry.extras.stage.rawValue)
            }

            if let due {
                let actual = entry.item.due
                let same: Bool
                switch due {
                case .noTime:
                    same = actual == nil
                case .at(let time):
                    let expected = time.resolve(now: board.now, timeZone: board.timeZone)
                    same = actual.map { a in expected.map { Self.minute(a) == Self.minute($0) } ?? false } ?? false
                }

                check(
                    "due", same,
                    actual.map { BoardTime.describe($0, now: board.now, timeZone: board.timeZone) } ?? "none")
            }

            if let source {
                check("source", entry.extras.source == source, entry.extras.source?.rawValue ?? "none")
            }

            if let transcript {
                let has = entry.extras.transcript != nil
                check("transcript", has == transcript, has ? "yes" : "no")
            }

            if let done {
                check("done", entry.item.done == done, entry.item.done ? "yes" : "no")
            }

            if !differs.isEmpty {
                return "   FAIL: board note differs: \(differs.joined(separator: ", ")) (notes=\(notes))"
            }

            let what = checked.isEmpty ? "text" : checked.joined(separator: ", ")
            return "   PASS: board note has the expected \(what) (notes=\(notes))"
        }

        private static func minute(_ date: Date) -> Double { (date.timeIntervalSinceReferenceDate / 60).rounded(.down) }
    }

    /// A `quickentry` line: the title, then `when=`, `kind=` and `notes=`, and `today` for ⌘⏎, separated by "|".
    static func quickEntry(_ spec: String) throws -> (draft: QuickEntryDraft, today: Bool) {
        let parts = spec.components(separatedBy: "|").map { DotNet.trim($0) }
        var draft = QuickEntryDraft()
        draft.title = parts[0]
        var today = false
        for part in parts.dropFirst() {
            if DotNet.equalsOrdinalIgnoreCase(part, "today") {
                today = true
                continue
            }

            let (key, value) = try property(part, "quickentry")
            switch key {
            case "when":
                draft.when = value
            case "notes":
                draft.notes = value
            case "kind":
                guard let kind = BoardKind(rawValue: DotNet.lowerInvariant(value)) else {
                    throw FormatException(message: "The quickentry value '\(value)' isn't a kind it knows.")
                }

                draft.kind = kind
            default:
                throw FormatException(message: "The quickentry property '\(key)' isn't one it knows.")
            }
        }

        return (draft, today)
    }

    /// How far `clockat` puts the board's clock from the Mac's (`realNow`): "real" is 0; a `BoardTime` is read on the
    /// board's day now (`boardNow`), so "08:00" after "2026-12-07 19:00" is that Monday morning.
    static func boardClockOffset(
        _ spec: String, boardNow: Date, realNow: Date, timeZone: TimeZone
    ) throws -> TimeInterval {
        if DotNet.equalsOrdinalIgnoreCase(spec, "real") {
            return 0
        }

        guard let at = BoardTime(spec)?.resolve(now: boardNow, timeZone: timeZone) else {
            throw FormatException(
                message: "The clockat time '\(spec)' isn't HH:mm, +<days> HH:mm, yyyy-MM-dd HH:mm or real.")
        }

        return at.timeIntervalSince(realNow)
    }

    /// "key=value" with the key in lower case; throws `FormatException` naming `command` without an "=".
    private static func property(_ part: String, _ command: String) throws -> (key: String, value: String) {
        guard let equals = part.firstIndex(of: "=") else {
            throw FormatException(message: "The \(command) property '\(part)' isn't key=value.")
        }

        return (
            DotNet.lowerInvariant(DotNet.trim(String(part[..<equals]))),
            DotNet.trim(String(part[part.index(after: equals)...]))
        )
    }

    private static func yesOrNo(_ value: String) -> Bool? {
        DotNet.equalsOrdinalIgnoreCase(value, "yes") ? true : DotNet.equalsOrdinalIgnoreCase(value, "no") ? false : nil
    }
}
