import Foundation

/// Small things the app remembers between launches that aren't settings, in app-state.json next to settings.json
/// (Mac only; Windows never reads it): when the weekly review's card last came and when its snooze ends, so a restart
/// (every Settings change is one) doesn't bring it back; and today's daily brief, so it's made once a day. Each change
/// reads the file, changes its part and writes it whole (atomically), so the parts of the app that keep things here
/// never undo each other's. A file that can't be read counts as empty; a write that fails is logged. Safe from any
/// thread. Without a path it keeps nothing.
final class AppState: @unchecked Sendable {
    /// Today's daily brief as it was made.
    struct Brief: Codable, Equatable, Sendable {
        /// "yyyy-MM-dd".
        var day: String
        var text: String
        var byBrain: Bool
        var at: Date
    }

    struct Values: Codable, Equatable, Sendable {
        /// The weekly review's time the card last came for.
        var weeklyReviewShown: Date?
        /// When the card, snoozed, comes back.
        var weeklyReviewSnoozedUntil: Date?
        var brief: Brief?
    }

    private static let lock = NSLock()
    let path: String?

    init(path: String?) {
        self.path = path
    }

    /// What the file says now.
    var values: Values {
        Self.lock.withLock { read() }
    }

    /// Changes what the file says.
    func update(_ change: (inout Values) -> Void) {
        guard let path else { return }
        Self.lock.withLock {
            var values = read()
            change(&values)
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try FileManager.default.createDirectory(
                    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try encoder.encode(values).write(to: URL(fileURLWithPath: path), options: .atomic)
            } catch {
                Log.warn("couldn't save app-state.json: \(Log.kind(of: error))")
            }
        }
    }

    private func read() -> Values {
        guard let path, let data = FileManager.default.contents(atPath: path) else { return Values() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Values.self, from: data)) ?? Values()
    }
}
