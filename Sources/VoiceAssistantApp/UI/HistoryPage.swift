import AppKit
import SwiftUI
import ThumbFreeCore

/// History's page (ThumbFree's History): the dictations of the last 30 days, newest first, kept only on this Mac.
/// Clicking one copies it; one can be deleted, or all of them. Keep history turned off deletes them and keeps none.
@MainActor
public final class HistoryModel: ObservableObject {
    static let intro = "What you dictated in the last 30 days, kept only on this Mac. Click one to copy it."
    static let searchHelp = "Search your dictations"
    static let empty = "Nothing yet. Dictate with the dictation key and it shows here."
    static let off = "Keep history is off: dictations aren't kept."
    static let noMatch = "No dictation has those words."

    /// The search box's words.
    @Published public var filter = ""
    @Published public private(set) var entries: [HistoryEntry] = []
    @Published public private(set) var keep: Bool
    /// The entry last copied, which says so.
    @Published public private(set) var copied: HistoryEntry?

    private let store: HistoryStore
    private let saveKeep: @MainActor (Bool) -> Void
    private let copyText: @MainActor (String) -> Void
    private var subscription: HostSubscription?

    /// - Parameters:
    ///   - store: History, and whether it keeps dictations ("Keep history").
    ///   - saveKeep: Saves a change of "Keep history" to settings.json.
    ///   - copy: Puts the text on the clipboard.
    public init(
        store: HistoryStore, saveKeep: @escaping @MainActor (Bool) -> Void,
        copy: @escaping @MainActor (String) -> Void = HistoryModel.pasteboard
    ) {
        self.store = store
        keep = store.keeps
        self.saveKeep = saveKeep
        copyText = copy
        entries = store.entries()
        subscription = store.changed.subscribe { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// The entries with every word of the search, newest first.
    public var shown: [HistoryEntry] { History.search(entries, filter) }

    /// What the page says when it shows none.
    public var emptyText: String {
        !keep ? Self.off : entries.isEmpty ? Self.empty : Self.noMatch
    }

    /// Reads History again, and Keep history, which the first-run guide may have changed.
    public func refresh() {
        keep = store.keeps
        entries = store.entries()
        if let copied, !entries.contains(copied) {
            self.copied = nil
        }
    }

    public func copy(_ entry: HistoryEntry) {
        copyText(entry.text)
        copied = entry
    }

    public func delete(_ entry: HistoryEntry) {
        store.delete(entry)
        refresh()
    }

    public func clear() {
        store.clear()
        refresh()
    }

    /// Keep history on or off, at once; off deletes History (the store does).
    public func setKeep(_ on: Bool) {
        keep = on
        store.keeps = on
        saveKeep(on)
        refresh()
    }

    public static func pasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// A card's text: blank lines closed up, so the card's four lines show words and end in "…" when there's more.
    nonisolated static func preview(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.allSatisfy(\.isWhitespace) }
            .joined(separator: "\n")
    }

    /// "Mail · Today 14:05", "Yesterday 09:12", "12 Nov 18:40": the app when known, and when.
    nonisolated static func caption(
        _ entry: HistoryEntry, now: Date = Date(), calendar: Calendar = .current
    ) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(entry.time) / 1000)
        let clock = DateFormatter()
        clock.calendar = calendar
        clock.timeZone = calendar.timeZone
        clock.dateStyle = .none
        clock.timeStyle = .short
        let time = clock.string(from: date)
        let day: String
        if calendar.isDate(date, inSameDayAs: now) {
            day = "Today"
        } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
                  calendar.isDate(date, inSameDayAs: yesterday) {
            day = "Yesterday"
        } else {
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.setLocalizedDateFormatFromTemplate("d MMM")
            day = formatter.string(from: date)
        }

        let when = "\(day) \(time)"
        return DotNet.isNullOrWhiteSpace(entry.app) ? when : "\(entry.app) · \(when)"
    }
}

/// History's page: a search box, Keep history and Clear history, and the dictations as cards.
struct HistoryPage: View {
    @ObservedObject var model: HistoryModel
    @State private var confirmingClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Theme.heading("History")
            Theme.label(HistoryModel.intro, colour: Theme.muted).padding(.bottom, 12)
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField(HistoryModel.searchHelp, text: $model.filter).textFieldStyle(.plain)
                }
                .font(.body)
                .padding(EdgeInsets(top: 6, leading: 9, bottom: 6, trailing: 9))
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.quaternary))
                .frame(width: 300)
                .help(HistoryModel.searchHelp)
                Spacer(minLength: 12)
                Toggle("Keep history", isOn: Binding(get: { model.keep }, set: { model.setKeep($0) }))
                    .toggleStyle(.switch)
                Button("Clear history…") { confirmingClear = true }
                    .buttonStyle(.bordered)
                    .disabled(model.entries.isEmpty)
            }
            .padding(.bottom, 14)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let shown = model.shown
                    if shown.isEmpty {
                        Theme.label(model.emptyText, colour: Theme.muted)
                    }

                    ForEach(shown.indices, id: \.self) { index in
                        HistoryRow(
                            entry: shown[index], copied: model.copied == shown[index], copy: model.copy,
                            delete: model.delete)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .confirmationDialog("Delete every dictation in History?", isPresented: $confirmingClear) {
            Button("Clear history", role: .destructive) { model.clear() }
        } message: {
            Text(verbatim: "They're kept only on this Mac, so they can't be brought back.")
        }
    }
}

/// One dictation: its app and when, and its text; clicking copies it.
struct HistoryRow: View {
    let entry: HistoryEntry
    let copied: Bool
    let copy: @MainActor (HistoryEntry) -> Void
    let delete: @MainActor (HistoryEntry) -> Void

    var body: some View {
        Button {
            copy(entry)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(verbatim: HistoryModel.caption(entry)).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    if copied {
                        Label("Copied", systemImage: "checkmark").font(.caption).foregroundStyle(.secondary)
                    }
                }

                Text(verbatim: HistoryModel.preview(entry.text))
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .themeCard()
        .help("Click to copy")
        .contextMenu {
            Button("Copy") { copy(entry) }
            Button("Delete", role: .destructive) { delete(entry) }
        }
        .accessibilityLabel(Text(verbatim: "\(HistoryModel.caption(entry)): \(entry.text)"))
        .accessibilityHint("Copies it")
    }
}
