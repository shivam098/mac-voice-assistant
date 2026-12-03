import AppKit
import SwiftUI
import VoiceAssistantBoard

/// The weekly review's sheet (the Idea Board revamp, phase 4): four steps, in order (Inbox → Overdue & upcoming →
/// Anytime check → Someday), each with its notes, their count, and one-key actions on the selected note
/// (`BoardReviewStep.actions`: T Today, A Anytime, I Idea, S Someday, D Done, Z Tomorrow, K Keep, X Archive). ↑ and ↓
/// select, → or ⏎ goes to the next step and ← back, Esc closes. Every action goes straight to the board, and the
/// next note is selected; the counts follow.
@MainActor
public final class WeeklyReviewModel: ObservableObject {
    /// A note as the review shows it.
    public struct Row: Equatable, Identifiable, Sendable {
        public let id: String
        public let title: String
        /// "Task · Today, 6:30 PM · overdue".
        public let detail: String
        public let overdue: Bool
    }

    @Published public private(set) var step: BoardReviewStep = .inbox
    @Published public private(set) var rows: [Row] = []
    @Published public private(set) var counts: [BoardReviewStep: Int] = [:]
    @Published public private(set) var overdue = 0
    @Published public private(set) var selection: String?
    /// How many notes were acted on (not Keep) since it opened.
    @Published public private(set) var handled = 0

    private let board: BoardStore
    private let clock: () -> Date
    private let timeZone: TimeZone
    private let detail: (BoardEntry, BoardViews) -> String?
    private let close: @MainActor () -> Void

    /// - Parameters:
    ///   - board: The idea board.
    ///   - clock: Now, for what's overdue and due this week.
    ///   - detail: A note's line under its title.
    ///   - close: Closes the sheet.
    public init(
        board: BoardStore, clock: @escaping () -> Date, timeZone: TimeZone,
        detail: @escaping (BoardEntry, BoardViews) -> String?, close: @escaping @MainActor () -> Void
    ) {
        self.board = board
        self.clock = clock
        self.timeZone = timeZone
        self.detail = detail
        self.close = close
        refresh()
    }

    /// Reads the board again: the counts, the step's rows, and a selection still among them (the next row takes the
    /// place of one that left).
    public func refresh() {
        let review = BoardReview(BoardViews(board.entries, now: clock(), timeZone: timeZone))
        var counts: [BoardReviewStep: Int] = [:]
        for step in BoardReviewStep.allCases {
            counts[step] = review.count(step)
        }

        let place = selection.flatMap { id in rows.firstIndex { $0.id == id } }
        self.counts = counts
        overdue = review.overdue
        rows = review.entries(step).map { entry in
            Row(
                id: entry.id, title: entry.item.text, detail: detail(entry, review.views) ?? "",
                overdue: review.views.isOverdue(entry))
        }

        if let id = selection, rows.contains(where: { $0.id == id }) {
            return
        }

        selection = rows.isEmpty ? nil : rows[min(place ?? 0, rows.count - 1)].id
    }

    public func go(to step: BoardReviewStep) {
        self.step = step
        selection = nil
        refresh()
    }

    /// The next step; after the last, the review closes.
    public func next() {
        if let next = step.next {
            go(to: next)
        } else {
            close()
        }
    }

    public func back() {
        if let previous = step.previous {
            go(to: previous)
        }
    }

    public func select(_ id: String?) {
        selection = id
    }

    public func moveSelection(by offset: Int) {
        let ids = rows.map(\.id)
        guard !ids.isEmpty else { return }
        guard let id = selection, let at = ids.firstIndex(of: id) else {
            selection = offset > 0 ? ids.first : ids.last
            return
        }

        selection = ids[min(max(at + offset, 0), ids.count - 1)]
    }

    /// Does `action` to the note `id` (the selected one by default). Keep just moves to the next note.
    public func perform(_ action: BoardReviewAction, on id: String? = nil) {
        guard let id = id ?? selection else { return }
        if action == .keep {
            selection = id
            moveSelection(by: 1)
            return
        }

        do {
            try board.review(id, action)
            handled += 1
        } catch {
            Log.error("the weekly review couldn't save a change: \(Log.kind(of: error))")
        }

        selection = id
        refresh()
        // Still in this step (a reminder put on Today is still due this week): on to the next one.
        if selection == id {
            moveSelection(by: 1)
        }
    }

    /// What a key does in the sheet; false for a key it doesn't use (an action's, with no note selected).
    @discardableResult
    public func key(_ key: BoardModel.Key) -> Bool {
        switch key {
        case .up: moveSelection(by: -1)
        case .down: moveSelection(by: 1)
        case .enter: next()
        case .escape: close()
        case .space, .delete: return false
        case .character(let typed):
            guard let action = BoardReview.action(for: typed, in: step), selection != nil else { return false }
            perform(action)
        }

        return true
    }

    /// ← and →, which `BoardModel.Key` doesn't have.
    public func arrow(right: Bool) {
        if right {
            next()
        } else {
            back()
        }
    }

    public func finish() {
        close()
    }
}

/// The sheet: the steps with their counts along the top, the step's question, its notes, and the action bar.
struct WeeklyReviewSheet: View {
    @ObservedObject var model: WeeklyReviewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Label("Weekly review", systemImage: "checklist")
                    .font(.title2.weight(.bold))
                Spacer(minLength: 8)
                Text(verbatim: model.handled == 1 ? "1 note sorted" : "\(model.handled) notes sorted")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            steps
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: model.step.title).font(.headline)
                Text(verbatim: model.step.prompt)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            notes
            actions
            HStack {
                Text(verbatim: "↑↓ select · → next step · ← back · Esc close")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 8)
                Button("Back") { model.back() }
                    .disabled(model.step.previous == nil)
                if model.step.next == nil {
                    Button("Finish") { model.finish() }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Next step") { model.next() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(22)
        .frame(width: 560, height: 520, alignment: .topLeading)
        .background(WeeklyReviewKeys(model: model))
    }

    private var steps: some View {
        HStack(spacing: 6) {
            ForEach(BoardReviewStep.allCases, id: \.self) { (step: BoardReviewStep) in
                let current = step == model.step
                let count = model.counts[step] ?? 0
                Button {
                    model.go(to: step)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "\(step.rawValue + 1). \(step.title)")
                            .font(.caption.weight(current ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        HStack(spacing: 4) {
                            Text(verbatim: "\(count)")
                                .font(.title3.weight(.semibold))
                                .monospacedDigit()
                            if step == .dueSoon && model.overdue > 0 {
                                Text(verbatim: "\(model.overdue) overdue")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color(nsColor: .systemRed))
                                    .lineLimit(1)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(EdgeInsets(top: 7, leading: 9, bottom: 7, trailing: 9))
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(current ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.04)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: "Step \(step.rawValue + 1), \(step.title), \(count)"))
                .accessibilityAddTraits(current ? [.isButton, .isSelected] : .isButton)
            }
        }
    }

    private var notes: some View {
        ScrollViewReader { (proxy: ScrollViewProxy) in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(model.rows) { (row: WeeklyReviewModel.Row) in
                        WeeklyReviewRow(model: model, row: row).id(row.id)
                    }

                    if model.rows.isEmpty {
                        Text(verbatim: model.step.next == nil ? "Nothing here. That's the review done."
                            : "Nothing here. On to the next step.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 80)
                    }
                }
                .padding(4)
            }
            .frame(maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.03)))
            .onChange(of: model.selection) { (id: String?) in
                guard let id else { return }
                proxy.scrollTo(id)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 6) {
            ForEach(model.step.actions, id: \.self) { (action: BoardReviewAction) in
                Button {
                    model.perform(action)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: Self.symbol(action))
                        Text(verbatim: action.title)
                        Text(verbatim: String(action.key).uppercased())
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.selection == nil)
                .help("\(action.title) (\(String(action.key).uppercased()))")
            }
        }
        .fixedSize()
    }

    static func symbol(_ action: BoardReviewAction) -> String {
        switch action {
        case .today: return "star"
        case .anytime: return "square.stack.3d.up"
        case .idea: return "lightbulb"
        case .someday: return "moon.zzz"
        case .done: return "checkmark.circle"
        case .snooze: return "zzz"
        case .keep: return "hand.thumbsup"
        case .archive: return "archivebox"
        }
    }
}

struct WeeklyReviewRow: View {
    @ObservedObject var model: WeeklyReviewModel
    let row: WeeklyReviewModel.Row

    var body: some View {
        let selected = model.selection == row.id
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: row.title).lineLimit(2)
            if !row.detail.isEmpty {
                Text(verbatim: row.detail)
                    .font(.caption)
                    .foregroundStyle(row.overdue ? Color(nsColor: .systemRed) : .secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(EdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10))
        .background(shape.fill(selected ? Color.accentColor.opacity(0.16) : .clear))
        .contentShape(shape)
        .onTapGesture { model.select(row.id) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The sheet's keys while it has the keyboard (`WeeklyReviewModel.key`).
struct WeeklyReviewKeys: NSViewRepresentable {
    let model: WeeklyReviewModel

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.model = model
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.model = model
    }

    final class MonitorView: NSView {
        weak var model: WeeklyReviewModel?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }

            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] (event: NSEvent) in
                let handled = MainActor.assumeIsolated { self?.handle(event) ?? false }
                return handled ? nil : event
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        private func handle(_ event: NSEvent) -> Bool {
            guard let model, let window, event.window === window else { return false }
            let flags = event.modifierFlags.intersection([.command, .option, .control])
            guard flags.isEmpty else { return false }
            switch event.keyCode {
            case 123:
                model.arrow(right: false)
                return true
            case 124:
                model.arrow(right: true)
                return true
            default:
                guard let key = BoardKeyMonitor.key(event) else { return false }
                return model.key(key)
            }
        }
    }
}
