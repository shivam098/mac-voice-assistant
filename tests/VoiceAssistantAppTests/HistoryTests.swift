import AppKit
import ThumbFreeCore
import XCTest
@testable import VoiceAssistantApp

/// History (`HistoryStore`, `HistoryModel`): the last 30 days of dictations, kept only on this Mac, in ThumbFreeCore's
/// shared format.
final class HistoryTests: XCTestCase {
    private static let start = Date(timeIntervalSince1970: 1_795_000_000)

    func testDictationsAreKeptNewestFirstOutOfBackupsAndReadBackForThirtyDays() throws {
        let folder = TempFolder()
        defer { folder.remove() }
        let path = folder.file("Dictations.noindex/history.txt")
        let now = Locked(Self.start)
        let store = HistoryStore(path: path, keeps: true, clock: { now.value })
        store.add("First note", app: "TextEdit")
        now.update { $0 += 60 }
        store.add("Second\tline\nwith a break", app: "Mail")
        store.add("   ", app: "Mail")
        let kept = store.entries()
        XCTAssertEqual(kept.map(\.text), ["Second\tline\nwith a break", "First note"])
        XCTAssertTrue(store.flush(timeout: 5))
        XCTAssertEqual(TestFiles.text(path), kept.map(History.encode).joined(separator: "\n"))
        let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)

        let later = HistoryStore(path: path, keeps: true, clock: { now.value })
        XCTAssertEqual(later.entries().map(\.app), ["Mail", "TextEdit"])
        now.update { $0 += 31 * 24 * 3600 }
        XCTAssertEqual(later.entries(), [], "30 days at most")
    }

    func testNothingIsKeptWhileOffAndDeletingAndClearingReachTheFile() {
        let folder = TempFolder()
        defer { folder.remove() }
        let path = folder.file("history.txt")
        let store = HistoryStore(path: path, keeps: false)
        store.add("Not kept", app: "Notes")
        XCTAssertEqual(store.entries(), [])

        store.keeps = true
        store.add("One", app: "Notes")
        store.add("Two", app: "Notes")
        store.delete(store.entries()[0])
        XCTAssertEqual(store.entries().map(\.text), ["One"])
        XCTAssertTrue(store.flush(timeout: 5))
        XCTAssertEqual(HistoryStore(path: path, keeps: true).entries().map(\.text), ["One"])

        store.clear()
        XCTAssertTrue(store.flush(timeout: 5))
        XCTAssertFalse(TestFiles.exists(path))
    }

    /// Keep history off in settings.json at launch deletes History, as turning it off on the page does.
    func testKeepHistoryOffAtLaunchDeletesHistory() {
        let folder = TempFolder()
        defer { folder.remove() }
        let path = folder.file("history.txt")
        let store = HistoryStore(path: path, keeps: true)
        store.add("Kept", app: "Notes")
        XCTAssertTrue(store.flush(timeout: 5))
        XCTAssertTrue(TestFiles.exists(path))

        let off = HistoryStore(path: path, keeps: false)
        XCTAssertTrue(off.flush(timeout: 5))
        XCTAssertFalse(TestFiles.exists(path))
        XCTAssertEqual(off.entries(), [])
    }

    /// Which browser windows History leaves out (ThumbFree's `PrivateWindows`): private ones, and any that can't be
    /// told apart from one. Never an app that isn't a browser.
    func testPrivateAndUnknowableBrowserWindowsAreLeftOut() {
        Browsers.readRegistered { [] }
        func reason(_ bundle: String, _ title: String?) -> PrivateWindows.Reason? {
            PrivateWindows.reason(bundleIdentifier: bundle, title: title)
        }

        XCTAssertNil(reason("com.google.Chrome", "Inbox - Gmail - Google Chrome"))
        XCTAssertEqual(reason("com.google.Chrome", "New Tab - Google Chrome (Incognito)"), .privateWindow)
        XCTAssertEqual(reason("com.google.Chrome", ""), .noTitle)
        XCTAssertEqual(reason("com.brave.Browser", "Search - Brave (Private)"), .privateWindow)
        XCTAssertEqual(reason("org.torproject.torbrowser", "Tor Browser"), .alwaysPrivate)
        XCTAssertEqual(reason("com.apple.Safari", "Apple"), .cantTell)
        XCTAssertEqual(reason("com.microsoft.edgemac", "New tab - Microsoft Edge"), .cantTell)
        XCTAssertNil(reason("com.apple.TextEdit", ""))
    }

    /// The page: search, click to copy, delete, and Keep history off, which deletes History and keeps none after.
    @MainActor
    func testThePageSearchesCopiesDeletesAndKeepOffDeletesHistory() {
        let now = Locked(Self.start)
        let store = HistoryStore(path: nil, keeps: true, clock: { now.value })
        store.add("Book the dentist for Thursday", app: "Notes")
        now.update { $0 += 60 }
        store.add("Call mom about the trip", app: "Messages")
        var copied: [String] = []
        var saved: [Bool] = []
        let model = HistoryModel(store: store, saveKeep: { saved.append($0) }, copy: { copied.append($0) })
        XCTAssertEqual(model.shown.map(\.text), ["Call mom about the trip", "Book the dentist for Thursday"])

        model.filter = "  thursday DENTIST "
        XCTAssertEqual(model.shown.map(\.text), ["Book the dentist for Thursday"])
        model.copy(model.shown[0])
        XCTAssertEqual(copied, ["Book the dentist for Thursday"])
        XCTAssertEqual(model.copied?.text, "Book the dentist for Thursday")
        model.filter = "zzz"
        XCTAssertEqual(model.emptyText, HistoryModel.noMatch)

        model.filter = ""
        model.delete(model.entries[0])
        XCTAssertEqual(model.entries.map(\.text), ["Book the dentist for Thursday"])

        model.setKeep(false)
        XCTAssertEqual(saved, [false])
        XCTAssertEqual(model.entries, [])
        XCTAssertEqual(model.emptyText, HistoryModel.off)
        store.add("After turning it off", app: "Notes")
        XCTAssertEqual(store.entries(), [])
    }

    /// A card closes up blank lines, so an email's four lines show words rather than its gaps.
    func testACardClosesUpBlankLines() {
        XCTAssertEqual(
            HistoryModel.preview("Hey Tim,\n\nWould love to connect.\n \nThanks,\nBen"),
            "Hey Tim,\nWould love to connect.\nThanks,\nBen")
    }

    /// The sidebar shows History only when the window has a History page.
    func testTheSidebarListsHistoryOnlyWhenThereIsOne() {
        XCTAssertEqual(
            Sidebar.items(history: true).map(\.page), [.home, .avatar, .ideas, .history, .settings, .help])
        XCTAssertFalse(Sidebar.items(history: false).contains { $0.page == .history })
    }

    /// "Mail · Today 14:05", "Yesterday …", or the day and month, without the app when there's none.
    func testEachDictationSaysItsAppAndWhen() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        func time(_ date: Date) -> String {
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.dateStyle = .none
            formatter.timeStyle = .short
            return formatter.string(from: date)
        }

        func entry(_ secondsAgo: TimeInterval, _ app: String) -> (HistoryEntry, Date) {
            let date = now.addingTimeInterval(-secondsAgo)
            return (HistoryEntry(time: Int64(date.timeIntervalSince1970 * 1000), app: app, text: "x"), date)
        }

        let (today, todayDate) = entry(60, "Mail")
        XCTAssertEqual(HistoryModel.caption(today, now: now, calendar: calendar), "Mail · Today \(time(todayDate))")
        let (yesterday, yesterdayDate) = entry(24 * 3600, "")
        XCTAssertEqual(
            HistoryModel.caption(yesterday, now: now, calendar: calendar), "Yesterday \(time(yesterdayDate))")
        let (older, _) = entry(5 * 24 * 3600, "Notes")
        XCTAssertTrue(HistoryModel.caption(older, now: now, calendar: calendar).hasPrefix("Notes · "))
    }
}
