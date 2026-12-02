import AppKit
import SwiftUI
import ThumbFreeCore
import VoiceAssistantBoard
import VoiceAssistantCore

/// What Quick Entry holds while it's open: the note's title, optional notes, "When?" in everyday words and its kind.
struct QuickEntryDraft: Equatable {
    var title = ""
    var notes = ""
    var when = ""
    var kind = BoardKind.task

    var isEmpty: Bool { self == QuickEntryDraft() }
}

/// Quick Entry (the Idea Board revamp's capture, after Things' Quick Entry): saving a draft on the board. ⏎ saves to
/// the Inbox, or, with a time, as a reminder already scheduled; ⌘⏎ saves to Today. The words of "When?" are read as
/// voice reminders are ("tomorrow 5 pm", "Friday", "in 20 minutes": `BoardGrammar.timeOnly`).
enum QuickEntry {
    /// The time "When?" says; nil when it's empty or isn't a time.
    static func due(_ when: String, now: Date, timeZone: TimeZone) -> Date? {
        BoardGrammar.timeOnly(when, now: now, timeZone: timeZone)
    }

    /// "Thu 4 Dec, 5:00 PM" for what "When?" says, shown before saving; nil while it's empty or isn't a time.
    static func resolved(_ when: String, now: Date, timeZone: TimeZone) -> String? {
        due(when, now: now, timeZone: timeZone).map { ReminderTime.describe($0, timeZone: timeZone) }
    }

    /// Saves `draft` on the board, as a Quick Entry capture with its notes: a task with a time is a reminder, an idea
    /// or a brainstorm goes in its list. `today` puts it on Today; otherwise it waits in the Inbox, unless it has a
    /// time (it's scheduled already). Returns the note and what the status line says; nil when the title is blank or
    /// "When?" isn't a time.
    static func save(
        _ draft: QuickEntryDraft, today: Bool, on board: Board, now: Date, timeZone: TimeZone
    ) throws -> (item: BoardItem, message: String)? {
        guard !BoardStore.tidy(draft.title).isEmpty else { return nil }
        let time = due(draft.when, now: now, timeZone: timeZone)
        if time == nil && !DotNet.trim(draft.when).isEmpty {
            return nil
        }

        let list = draft.kind.list(current: .todo, due: time)
        let stage: BoardStage = today ? .today : time == nil ? .inbox : .anytime
        let item = try board.capture(
            list, draft.title, due: time, as: BoardCapture(stage: stage, source: .quickEntry, notes: draft.notes))
        let quoted = "“\(short(item.text))”."
        let message: String
        if let due = item.due {
            message = (today ? "Saved to Today. " : "") + InteractionController.readBack(due, now, timeZone) + ": "
                + quoted
        } else {
            message = (today ? "Saved to Today: " : "Saved to Inbox: ") + quoted
        }

        return (item, message)
    }

    /// A note's words, cut to 50 characters for the status line.
    static func short(_ text: String) -> String {
        text.count <= 50 ? text : String(text.prefix(49)) + "…"
    }
}

/// Quick Entry's state, for its view and the app.
@MainActor
final class QuickEntryModel: ObservableObject {
    @Published var draft = QuickEntryDraft()
    /// Why the last save failed ("Couldn't save: …"); nil once the draft changes.
    @Published var problem: String?
    /// Counts the times it was shown, so the title field takes the focus each time (`focusTitle`).
    @Published private(set) var shown = 0

    /// Now, for "When?".
    let clock: () -> Date
    let timeZone: TimeZone

    /// ⏎ (false) or ⌘⏎ (true, to Today).
    var onSave: @MainActor (_ today: Bool) -> Void = { _ in }
    /// Esc, or Cancel.
    var onCancel: @MainActor () -> Void = {}

    init(clock: @escaping () -> Date = { Date() }, timeZone: TimeZone = .autoupdatingCurrent) {
        self.clock = clock
        self.timeZone = timeZone
    }

    /// "Thu 4 Dec, 5:00 PM" for "When?"; nil while it's empty or not a time.
    var resolvedWhen: String? { QuickEntry.resolved(draft.when, now: clock(), timeZone: timeZone) }

    /// "When?" holds words that aren't a time: the draft can't be saved until they're fixed or cleared.
    var whenUnreadable: Bool { !DotNet.trim(draft.when).isEmpty && resolvedWhen == nil }

    var canSave: Bool { !BoardStore.tidy(draft.title).isEmpty && !whenUnreadable }

    /// What ⏎ does, as its button says.
    var saveLabel: String { DotNet.trim(draft.when).isEmpty ? "Save to Inbox" : "Set reminder" }

    func save(today: Bool) {
        guard canSave else { return }
        onSave(today)
    }

    /// Esc: the draft is dropped.
    func cancel() {
        reset()
        onCancel()
    }

    /// It's being shown: the title field takes the focus.
    func focusTitle() {
        shown += 1
    }

    /// Ready for the next note.
    func reset() {
        draft = QuickEntryDraft()
        problem = nil
    }
}

/// Quick Entry's look: a small floating card on the system's glass (Liquid Glass on macOS 26 and later, the regular
/// material before, a plain background with Reduce transparency), with the title field focused, optional notes, "When?"
/// with the time it reads as, the kind, Today and Save. ⏎ saves to the Inbox (or sets the reminder), ⌘⏎ saves to
/// Today and Esc closes it, dropping the draft.
struct QuickEntryView: View {
    @ObservedObject var model: QuickEntryModel
    @FocusState private var focus: Field?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    enum Field: Hashable {
        case title, notes, when
    }

    static let width: CGFloat = 560
    private static let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            TextField("What's on your mind?", text: $model.draft.title)
                .textFieldStyle(.plain)
                .font(.system(size: 20, weight: .semibold))
                .focused($focus, equals: .title)
                .onSubmit { model.save(today: false) }
                .accessibilityLabel("Title")
            TextField("Notes", text: $model.draft.notes, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.body)
                .foregroundStyle(.secondary)
                .lineLimit(1...4)
                .focused($focus, equals: .notes)
                .onSubmit { model.save(today: false) }
                .accessibilityLabel("Notes")
            Divider().opacity(0.6)
            whenRow
            footer
            if let problem = model.problem {
                Text(problem).font(.callout).foregroundStyle(Color(nsColor: .systemRed))
            }
        }
        .padding(18)
        .frame(width: Self.width, alignment: .leading)
        .background { background.accessibilityHidden(true) }
        .overlay(Self.shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        .onExitCommand { model.cancel() }
        .onAppear { focus = .title }
        .onChange(of: model.shown) { _ in focus = .title }
        .onChange(of: model.draft) { _ in model.problem = nil }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Quick capture")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "tray.and.arrow.down.fill")
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text("Quick capture").font(.headline)
            Spacer()
            HStack(spacing: 10) {
                KeyHint(keys: "⏎", label: DotNet.trim(model.draft.when).isEmpty ? "Inbox" : "Reminder")
                KeyHint(keys: "⌘⏎", label: "Today")
                KeyHint(keys: "esc", label: "Close")
            }
        }
    }

    private var whenRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "calendar")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("When? “tomorrow 5 pm”, “Friday”, “in 20 minutes”", text: $model.draft.when)
                .textFieldStyle(.plain)
                .focused($focus, equals: .when)
                .onSubmit { model.save(today: false) }
                .accessibilityLabel("When")
            if let resolved = model.resolvedWhen {
                Label(resolved, systemImage: "bell.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                    .accessibilityLabel("Reminder at \(resolved)")
            } else if model.whenUnreadable {
                Label("Not a time I know", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(Color(nsColor: .systemOrange))
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Picker("Kind", selection: $model.draft.kind) {
                Text("Task").tag(BoardKind.task)
                Text("Idea").tag(BoardKind.idea)
                Text("Brainstorm").tag(BoardKind.brainstorm)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Kind")
            Spacer(minLength: 12)
            Button("Today") { model.save(today: true) }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canSave)
                .fixedSize()
            Button(model.saveLabel) { model.save(today: false) }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!model.canSave)
                .fixedSize()
        }
        .controlSize(.regular)
    }

    @ViewBuilder private var background: some View {
        if reduceTransparency {
            Self.shape.fill(Color(nsColor: .windowBackgroundColor))
        } else {
            // CI still supports Xcode 16.4, whose SwiftUI SDK predates Liquid Glass.
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                Color.clear.glassEffect(.regular, in: Self.shape)
            } else {
                Self.shape.fill(.regularMaterial)
            }
            #else
            Self.shape.fill(.regularMaterial)
            #endif
        }
    }
}

/// A key and what it does, as a small hint ("⌘⏎ Today").
private struct KeyHint: View {
    let keys: String
    let label: String

    var body: some View {
        HStack(spacing: 4) {
            Text(keys)
                .font(.caption.weight(.semibold).monospaced())
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.08)))
            Text(label).font(.caption)
        }
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }
}

/// Quick Entry on the screen, as `AppUI` sees it (`QuickEntryPanel` in the app, a fake in tests).
@MainActor
protocol QuickEntryShowing: AnyObject {
    var isVisible: Bool { get }
    /// Shows it (or brings it forward) with the title field focused.
    func show()
    func close()
}

/// Quick Entry's floating panel: like the app's other panels it never activates the app, so the app you were in
/// stays in front, but unlike them it takes the keyboard while it's open. It's centred in the upper part of the screen
/// with the pointer, on every Space and over full-screen apps, and closes when you click elsewhere (keeping the draft).
@MainActor
final class QuickEntryPanel: NSObject, QuickEntryShowing, NSWindowDelegate {
    /// A borderless panel that can still be the key window, so its fields take typing.
    final class KeyPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }

        override func cancelOperation(_ sender: Any?) {
            orderOut(nil)
        }
    }

    private let panel: KeyPanel
    private let host: NSHostingView<QuickEntryView>
    private let model: QuickEntryModel

    init(model: QuickEntryModel) {
        self.model = model
        host = NSHostingView(rootView: QuickEntryView(model: model))
        panel = KeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: QuickEntryView.width, height: 200),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        super.init()
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.contentView = host
        panel.delegate = self
        panel.setAccessibilityLabel("Quick capture")
    }

    var isVisible: Bool { panel.isVisible }

    func show() {
        let size = host.fittingSize
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first
        if let area = screen?.visibleFrame {
            panel.setFrame(Self.frame(size, in: area), display: true)
        }

        panel.makeKeyAndOrderFront(nil)
        model.focusTitle()
    }

    func close() {
        panel.orderOut(nil)
    }

    /// Centred across `area`, its top a fifth of the way down, as Spotlight sits.
    static func frame(_ size: CGSize, in area: CGRect) -> CGRect {
        CGRect(
            x: (area.midX - size.width / 2).rounded(), y: (area.maxY - area.height / 5 - size.height).rounded(),
            width: size.width, height: size.height)
    }

    func windowDidResignKey(_ notification: Notification) {
        close()
    }
}
