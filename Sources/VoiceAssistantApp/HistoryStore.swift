import Foundation
import ThumbFreeCore

/// History: the text of recent dictations, kept only on this Mac in
/// ~/Library/Application Support/VoiceAssistant/Dictations.noindex/history.txt, out of Spotlight (the folder's name)
/// and Time Machine backups, so one can be copied again (ThumbFree for Mac's `HistoryStore`). 30 days and at most
/// 500, in ThumbFreeCore's `History` format, which every ThumbFree platform reads alike. Reads and edits happen in
/// memory and are safe from any thread; the file is written on a queue of its own. While "Keep history" is off nothing
/// is kept, and History is deleted: as it's turned off, and at launch when it's off in settings.json.
public final class HistoryStore: @unchecked Sendable {
    /// After every change, on the thread that made it.
    public let changed = HostEvent<Void>()

    private let path: String?
    private let clock: () -> Date
    private var keepsHistory: Bool
    private let lock = NSLock()
    private let writer = DispatchQueue(label: "io.github.shivam098.voiceassistant.history", qos: .utility)
    private var loaded: [HistoryEntry]?
    private var writeQueued = false
    private var unreadable = false

    /// - Parameters:
    ///   - path: history.txt; nil keeps History in memory only.
    ///   - keeps: "Keep history".
    ///   - clock: The time now.
    public init(path: String?, keeps: Bool, clock: @escaping () -> Date = Date.init) {
        self.path = path
        keepsHistory = keeps
        self.clock = clock
        if !keeps {
            lock.withLock { forgetAll() }
        }
    }

    /// "Keep history": while it's off, `add` keeps nothing; turning it off deletes History. `changed` says when it
    /// changes.
    public var keeps: Bool {
        get { lock.withLock { keepsHistory } }
        set {
            let changes: Bool = lock.withLock {
                guard keepsHistory != newValue else { return false }
                keepsHistory = newValue
                if !newValue {
                    forgetAll()
                }

                return true
            }

            if changes {
                changed.send(())
            }
        }
    }

    /// Newest first, without anything older than 30 days.
    public func entries() -> [HistoryEntry] {
        lock.withLock {
            let found = loaded ?? read()
            let kept = History.prune(found, now: now)
            loaded = kept
            if kept.count != found.count {
                queueWrite()
            }

            return kept
        }
    }

    /// Keeps a dictation's text and the name of the app it was for (may be empty). Nothing is kept while Keep history
    /// is off, or for blank text.
    public func add(_ text: String, app: String?) {
        if DotNet.isNullOrWhiteSpace(text) {
            return
        }

        // Keep history is checked as the entry goes in, so turning it off and deleting History can't come between.
        let added: Bool = lock.withLock {
            guard keepsHistory else { return false }
            let time = now
            let entry = HistoryEntry(time: time, app: app ?? "", text: text)
            loaded = History.prune([entry] + (loaded ?? read()), now: time)
            queueWrite()
            return true
        }

        if added {
            changed.send(())
        }
    }

    public func delete(_ entry: HistoryEntry) {
        lock.withLock {
            loaded = (loaded ?? read()).filter { $0 != entry }
            queueWrite()
        }

        changed.send(())
    }

    /// Deletes every entry (Clear history).
    public func clear() {
        lock.withLock { forgetAll() }
        changed.send(())
    }

    /// Waits up to `timeout` for the file to catch up (at quit, and in tests); false if it hasn't.
    @discardableResult
    public func flush(timeout: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        writer.async { done.signal() }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// Empties History and deletes its file, even one that couldn't be read. Under the lock.
    private func forgetAll() {
        loaded = []
        unreadable = false
        queueWrite()
    }

    /// Unix milliseconds, as History keeps them.
    private var now: Int64 { Int64((clock().timeIntervalSince1970 * 1000).rounded(.down)) }

    /// The file's entries (a damaged line is skipped). A file that can't be read is never replaced with what this
    /// session adds.
    private func read() -> [HistoryEntry] {
        guard let path, FileManager.default.fileExists(atPath: path) else { return [] }
        do {
            var data = try Data(contentsOf: URL(fileURLWithPath: path))
            if data.starts(with: [0xEF, 0xBB, 0xBF]) {
                data.removeFirst(3)
            }

            return DotNet.lines(String(decoding: data, as: UTF8.self)).compactMap(History.decode)
        } catch {
            Log.warn("history unreadable: \(Log.kind(of: error))")
            unreadable = true
            return []
        }
    }

    private func queueWrite() {
        if path == nil || writeQueued || unreadable {
            return
        }

        writeQueued = true
        writer.async { [self] in write() }
    }

    private func write() {
        guard let path else { return }
        let snapshot: [HistoryEntry] = lock.withLock {
            writeQueued = false
            return loaded ?? []
        }

        let temp = path + ".tmp"
        do {
            if snapshot.isEmpty {
                if unlink(path) != 0 && errno != ENOENT {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }

                return
            }

            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(snapshot.map(History.encode).joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: temp))
            var url = URL(fileURLWithPath: temp)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
            if rename(temp, path) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            unlink(temp)
            Log.warn("history not saved: \(Log.kind(of: error))")
        }
    }
}
