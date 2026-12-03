import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VoiceAssistantBoard

/// The idea board's page (`BoardModel`): the smart lists on the left, then the search box, the filter and the
/// List/Board switch, the open list's name, its Add box and its rows (or columns). The keys are read by
/// `BoardKeyMonitor` while the page is shown; every box and row has its VoiceOver label.
struct BoardPage: View {
    @ObservedObject var model: BoardModel
    @FocusState private var focus: BoardModel.Field?

    /// The inner sidebar's width: room for "Ideas & Brainstorms" and its count, and with the window's sidebar it still
    /// leaves the list over 400 points at the window's narrowest.
    static let sidebarWidth: CGFloat = 208

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            BoardSidebar(model: model)
                .frame(width: Self.sidebarWidth)
                .padding(EdgeInsets(top: 18, leading: 18, bottom: 18, trailing: 0))
            VStack(alignment: .leading, spacing: 0) {
                BoardToolbar(model: model, focus: $focus)
                    .padding(EdgeInsets(top: 18, leading: 22, bottom: 14, trailing: 22))
                BoardHeader(model: model)
                    .padding(EdgeInsets(top: 0, leading: 22, bottom: 12, trailing: 22))
                if let placeholder = model.addPlaceholder {
                    BoardAddBox(model: model, placeholder: placeholder, focus: $focus)
                        .padding(EdgeInsets(top: 0, leading: 22, bottom: 10, trailing: 22))
                }

                if model.mode == .board {
                    BoardColumnsView(model: model, focus: $focus)
                } else {
                    BoardListView(model: model, focus: $focus)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(BoardKeyMonitor(model: model))
        .onChange(of: focus) { (field: BoardModel.Field?) in model.focused = field }
        .onChange(of: model.focusRequest) { (request: BoardModel.FocusRequest?) in focus = request?.field }
        .onAppear { model.appeared() }
        .sheet(isPresented: reviewing) {
            if let review = model.review {
                WeeklyReviewSheet(model: review)
            }
        }
    }

    /// The weekly review's sheet is open.
    private var reviewing: Binding<Bool> {
        Binding(
            get: { model.review != nil },
            set: { (open: Bool) in
                if !open && model.review != nil {
                    model.endWeeklyReview()
                }
            })
    }
}

// MARK: The sidebar

/// The smart lists with their counts, in Things' groups: the Inbox; Today, Upcoming, Anytime and Someday; Ideas &
/// Brainstorms; Done & Archive. A note dragged onto one goes there. The list "show my reminders" opened at lights up
/// for a moment.
struct BoardSidebar: View {
    @ObservedObject var model: BoardModel

    static let groups: [[BoardSmartList]] = [[.inbox], [.today, .upcoming, .anytime, .someday], [.ideas], [.done]]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Self.groups.indices, id: \.self) { (group: Int) in
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Self.groups[group], id: \.self) { (list: BoardSmartList) in
                        BoardSidebarRow(model: model, list: list)
                    }
                }
                .padding(.bottom, 12)
            }

            Spacer(minLength: 0)
            Button {
                model.startWeeklyReview()
            } label: {
                Label("Weekly review", systemImage: "checklist")
            }
            .buttonStyle(.borderless)
            .help("Sort the Inbox, check what's due, and tidy Anytime and Someday (“Hey Jarvis, weekly review”)")
            .padding(EdgeInsets(top: 0, leading: 8, bottom: 6, trailing: 8))

            Text(verbatim: "⌘F search · ⌘1 list · ⌘2 board")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(EdgeInsets(top: 0, leading: 8, bottom: 2, trailing: 8))
                .accessibilityHidden(true)
        }
        .padding(8)
        .frame(maxHeight: .infinity, alignment: .top)
        .card(padding: 0, fillsHeight: true)
    }
}

struct BoardSidebarRow: View {
    @ObservedObject var model: BoardModel
    let list: BoardSmartList
    @State private var targeted = false

    var body: some View {
        let selected = model.list == list && !model.searching
        let glowing = model.glowing == list
        let count = Self.count(list, model.counts)
        let overdue = list == .today ? model.counts.overdue : 0
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let fill: Color = selected || targeted ? Color.accentColor.opacity(0.18) : .clear
        HStack(spacing: 8) {
            Image(systemName: list.symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(list.tint)
                .frame(width: 20)
            Text(verbatim: BoardModel.name(list))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if overdue > 0 {
                Text(verbatim: "\(overdue)")
                    .font(.caption.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                    .background(Capsule().fill(Color(nsColor: .systemRed)))
            }

            if let count, count > 0 {
                Text(verbatim: "\(count)")
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(EdgeInsets(top: 5, leading: 6, bottom: 5, trailing: 8))
        .background(shape.fill(fill))
        .overlay(shape.strokeBorder(Color.accentColor, lineWidth: glowing ? 2 : 0))
        .contentShape(shape)
        .onTapGesture {
            BoardKeyMonitor.takeKeyboard()
            model.show(list)
        }
        .onDrop(of: [UTType.text], isTargeted: $targeted) { (providers: [NSItemProvider]) in
            BoardModel.droppedID(providers) { (id: String?) in model.drop(id, on: list) }
        }
        .help(Self.help(list))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: Self.spoken(list, count: count, overdue: overdue)))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.show(list) }
    }

    /// The count a list shows: Done & Archive's isn't.
    static func count(_ list: BoardSmartList, _ counts: BoardCounts) -> Int? {
        switch list {
        case .inbox: return counts.inbox
        case .today: return counts.today
        case .upcoming: return counts.upcoming
        case .anytime: return counts.anytime
        case .someday: return counts.someday
        case .ideas: return counts.ideas
        case .done: return nil
        }
    }

    static func spoken(_ list: BoardSmartList, count: Int?, overdue: Int) -> String {
        var words = BoardModel.name(list)
        if let count {
            words += ", \(count)"
        }

        if overdue > 0 {
            words += ", \(overdue) overdue"
        }

        return words
    }

    static func help(_ list: BoardSmartList) -> String {
        switch list {
        case .inbox: return "Everything you capture, waiting to be sorted"
        case .today: return "What's on today: due today, overdue and what you planned"
        case .upcoming: return "What's due later, by day"
        case .anytime: return "Open tasks for no particular day"
        case .someday: return "Maybe later"
        case .ideas: return "Your ideas and brainstorms"
        case .done: return "Ticked off and archived notes"
        }
    }
}

extension BoardSmartList {
    /// Its SF Symbol in the sidebar and the heading.
    var symbol: String {
        switch self {
        case .inbox: return "tray.fill"
        case .today: return "star.fill"
        case .upcoming: return "calendar"
        case .anytime: return "square.stack.3d.up.fill"
        case .someday: return "moon.zzz.fill"
        case .ideas: return "lightbulb.fill"
        case .done: return "checkmark.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .inbox: return Color(nsColor: .systemBlue)
        case .today: return Color(nsColor: .systemYellow)
        case .upcoming: return Color(nsColor: .systemRed)
        case .anytime: return Color(nsColor: .systemTeal)
        case .someday: return Color(nsColor: .systemBrown)
        case .ideas: return Color(nsColor: .systemOrange)
        case .done: return Color(nsColor: .systemGreen)
        }
    }
}

extension BoardKind {
    var symbol: String {
        switch self {
        case .idea: return "lightbulb.fill"
        case .brainstorm: return "bubble.left.and.bubble.right.fill"
        case .task: return "checkmark.circle"
        }
    }

    var tint: Color {
        switch self {
        case .idea: return Color(nsColor: .systemOrange)
        case .brainstorm: return Color(nsColor: .systemTeal)
        case .task: return Color(nsColor: .systemBlue)
        }
    }
}

// MARK: The top of the page

/// The search box (⌘F), the filter menu and the List/Board switch (⌘1 / ⌘2).
struct BoardToolbar: View {
    @ObservedObject var model: BoardModel
    var focus: FocusState<BoardModel.Field?>.Binding

    var body: some View {
        HStack(spacing: 10) {
            searchBox
            BoardFilterMenu(model: model)
            Picker(selection: $model.mode) {
                Text(verbatim: "List").tag(BoardModel.Mode.list)
                Text(verbatim: "Board").tag(BoardModel.Mode.board)
            } label: {
                Text(verbatim: "View")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("List (⌘1) or board (⌘2)")
            .accessibilityLabel(Text(verbatim: "View as"))
        }
    }

    private var searchBox: some View {
        let shape = Capsule(style: .continuous)
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search all notes", text: $model.query)
                .textFieldStyle(.plain)
                .focused(focus, equals: .search)
                .accessibilityLabel(Text(verbatim: "Search all notes"))
            if !model.query.isEmpty {
                Button {
                    model.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Clear the search")
                .accessibilityLabel(Text(verbatim: "Clear the search"))
            } else {
                Text(verbatim: "⌘F")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(EdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10))
        .frame(minWidth: 120, maxWidth: .infinity)
        .background(shape.fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
    }
}

/// Narrows the list: kinds, pinned only, with or without a due time.
struct BoardFilterMenu: View {
    @ObservedObject var model: BoardModel

    var body: some View {
        let active = model.filter != .all
        Menu {
            Section("Kind") {
                ForEach(BoardKind.allCases, id: \.self) { (kind: BoardKind) in
                    Toggle(isOn: kindBinding(kind)) {
                        Text(verbatim: BoardModel.name(kind) + "s")
                    }
                }
            }

            Toggle(isOn: $model.filter.pinnedOnly) {
                Text(verbatim: "Pinned only")
            }

            Picker(selection: $model.filter.hasDue) {
                Text(verbatim: "With or without a due time").tag(Bool?.none)
                Text(verbatim: "With a due time").tag(Bool?.some(true))
                Text(verbatim: "Without a due time").tag(Bool?.some(false))
            } label: {
                Text(verbatim: "Due time")
            }

            Divider()
            Button("Clear filter") { model.filter = .all }
                .disabled(!active)
        } label: {
            Image(systemName: active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                .foregroundStyle(active ? Color.accentColor : .secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(active ? "Filtered: click to change or clear" : "Filter by kind, pin or due time")
        .accessibilityLabel(Text(verbatim: active ? "Filter, on" : "Filter"))
    }

    private func kindBinding(_ kind: BoardKind) -> Binding<Bool> {
        Binding(
            get: { model.filter.kinds?.contains(kind) ?? true },
            set: { (on: Bool) in
                var kinds = model.filter.kinds ?? Set(BoardKind.allCases)
                if on {
                    kinds.insert(kind)
                } else {
                    kinds.remove(kind)
                }

                model.filter.kinds = kinds.count == BoardKind.allCases.count ? nil : kinds
            })
    }
}

/// The open list's symbol, name and count; Today's Plan your day; Ideas & Brainstorms' Summarize; the board's
/// grouping. Under it, Today's daily brief.
struct BoardHeader: View {
    @ObservedObject var model: BoardModel

    var body: some View {
        let searching = model.searching
        let symbol = searching ? "magnifyingglass" : model.list.symbol
        let tint: Color = searching ? .secondary : model.list.tint
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 30)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: searching ? "Search" : BoardModel.name(model.list))
                        .font(.title.weight(.bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: model.subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                .layoutPriority(1)
                Spacer(minLength: 8)
                ViewThatFits(in: .horizontal) {
                    controls(labels: true)
                    controls(labels: false)
                }
            }

            if let brief = model.brief, model.list == .today, !searching {
                BoardBriefCard(brief: brief, regenerate: model.ai == nil ? nil : { model.regenerateBrief() })
            }
        }
    }
}

extension BoardHeader {
    /// The board's grouping and Today's Plan your day; just the icon of Plan your day where it's narrow.
    private func controls(labels: Bool) -> some View {
        HStack(spacing: 8) {
            if model.mode == .board {
                Picker(selection: $model.grouping) {
                    Text(verbatim: "By stage").tag(BoardModel.Grouping.stage)
                    Text(verbatim: "By kind").tag(BoardModel.Grouping.kind)
                } label: {
                    Text(verbatim: "Group the board")
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .help("Columns by stage or by kind")
            }

            if model.list == .ideas && !model.searching && model.canSummarize {
                Button {
                    model.summarizeIdeas()
                } label: {
                    if model.summarizingIdeas {
                        ProgressView().controlSize(.small)
                    } else if labels {
                        Label("Summarize", systemImage: "sparkles")
                    } else {
                        Image(systemName: "sparkles")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(model.summarizingIdeas)
                .help("The AI brain sums up your ideas and brainstorms; nothing changes until you accept it")
                .accessibilityLabel(Text(verbatim: model.summarizingIdeas ? "Summarizing" : "Summarize"))
            }

            if model.list == .today && !model.searching {
                let title = model.planning ? "Done planning" : "Plan your day"
                Button {
                    model.planning.toggle()
                } label: {
                    if labels {
                        Label(title, systemImage: "sun.max")
                    } else {
                        Image(systemName: "sun.max")
                    }
                }
                .buttonStyle(.bordered)
                .help(title + ": pull tasks in from Anytime")
                .accessibilityLabel(Text(verbatim: title))
            }
        }
        .fixedSize()
    }
}

/// Today's daily brief: 2 to 4 sentences over Today, who wrote them and when, and Regenerate.
struct BoardBriefCard: View {
    let brief: BoardModel.BriefCard
    /// Regenerate; nil: no button.
    var regenerate: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "sun.horizon.fill")
                .font(.system(size: 16))
                .foregroundStyle(Color(nsColor: .systemOrange))
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "Daily brief").font(.callout.weight(.semibold))
                Text(verbatim: brief.text)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Text(verbatim: brief.note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)
            if let regenerate {
                Button(action: regenerate) {
                    if brief.working {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(brief.working)
                .help("Regenerate the brief from your board now")
                .accessibilityLabel(Text(verbatim: "Regenerate the brief"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "Daily brief: " + brief.text))
    }
}

/// The Ideas & Brainstorms list's summary from the brain, kept only on Accept (as a new brainstorm).
struct BoardIdeasSummaryCard: View {
    @ObservedObject var model: BoardModel
    let summary: String

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text(verbatim: "Suggested summary").font(.headline)
                Spacer(minLength: 8)
                Button {
                    model.acceptIdeasSummary()
                } label: {
                    Label("Accept", systemImage: "checkmark")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("Keep it as a new brainstorm in Anytime")
                Button {
                    model.rejectIdeasSummary()
                } label: {
                    Label("Reject", systemImage: "xmark")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Text(verbatim: summary)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Text(verbatim: "Accept keeps it as a new brainstorm; nothing else changes.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(shape.fill(Color.accentColor.opacity(0.08)))
        .overlay(shape.strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 0.5))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "Suggested summary: " + summary))
    }
}

/// "Add to Today…": Return adds to the open list.
struct BoardAddBox: View {
    @ObservedObject var model: BoardModel
    let placeholder: String
    var focus: FocusState<BoardModel.Field?>.Binding

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        HStack(spacing: 8) {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 15))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            TextField(placeholder, text: $model.adding)
                .textFieldStyle(.plain)
                .focused(focus, equals: .add)
                .onSubmit { model.add() }
                .accessibilityLabel(Text(verbatim: "Add to " + BoardModel.name(model.list)))
        }
        .padding(EdgeInsets(top: 7, leading: 10, bottom: 7, trailing: 10))
        .background(shape.fill(Theme.cardFill))
        .overlay(shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
        .help("Type and press Return (⌘N)")
    }
}

// MARK: The list

/// The open list's rows in their sections, with Plan your day above them in Today; what an empty list says.
struct BoardListView: View {
    @ObservedObject var model: BoardModel
    var focus: FocusState<BoardModel.Field?>.Binding

    var body: some View {
        ScrollViewReader { (proxy: ScrollViewProxy) in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if model.planning && model.list == .today && !model.searching {
                        BoardPlanPanel(model: model).padding(.bottom, 10)
                    }

                    if let summary = model.ideasSummary, model.list == .ideas, !model.searching {
                        BoardIdeasSummaryCard(model: model, summary: summary)
                            .padding(EdgeInsets(top: 0, leading: 10, bottom: 10, trailing: 10))
                    }

                    ForEach(model.sections) { (section: BoardModel.Section) in
                        if section.title != nil {
                            BoardSectionHeader(section: section)
                        }

                        ForEach(section.rows) { (row: BoardModel.Row) in
                            BoardRowView(model: model, row: row, focus: focus).id(row.id)
                        }
                    }

                    if model.sections.isEmpty {
                        BoardEmptyState(model: model)
                    }
                }
                .padding(EdgeInsets(top: 0, leading: 12, bottom: 24, trailing: 12))
            }
            .onChange(of: model.selection) { (id: String?) in
                guard let id else { return }
                withAnimation(Motion.animation(160)) {
                    proxy.scrollTo(id)
                }
            }
        }
    }
}

struct BoardSectionHeader: View {
    let section: BoardModel.Section

    var body: some View {
        let colour: Color
        switch section.tone {
        case .overdue: colour = Color(nsColor: .systemRed)
        case .mustDo: colour = Color(nsColor: .systemOrange)
        case .plain, .day: colour = .primary
        }

        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            if section.tone == .mustDo {
                Image(systemName: "flame.fill").foregroundStyle(colour).accessibilityHidden(true)
            } else if section.tone == .overdue {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(colour).accessibilityHidden(true)
            }

            Text(verbatim: section.title ?? "")
                .font(.headline)
                .foregroundStyle(colour)
            Text(verbatim: "\(section.rows.count)")
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(EdgeInsets(top: 14, leading: 10, bottom: 4, trailing: 10))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 0.5).padding(.horizontal, 10)
        }
        .padding(.bottom, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Today's Plan your day: Anytime's notes, each with Today and Must do.
struct BoardPlanPanel: View {
    @ObservedObject var model: BoardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Plan your day", systemImage: "sun.max.fill")
                    .font(.headline)
                    .foregroundStyle(Color(nsColor: .systemOrange))
                Text(verbatim: "Pull in from Anytime")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Done") { model.planning = false }
                    .controlSize(.small)
            }

            if model.planRows.isEmpty {
                Text(verbatim: "Anytime is empty: nothing to pull in.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            ForEach(model.planRows) { (row: BoardModel.Row) in
                HStack(spacing: 8) {
                    BoardMarker(row: row) {}
                        .allowsHitTesting(false)
                    Text(verbatim: row.title).lineLimit(1)
                    Spacer(minLength: 8)
                    Button {
                        model.moveToToday(row.id)
                    } label: {
                        Label("Today", systemImage: "star.fill")
                    }
                    .controlSize(.small)
                    .help("Put it on Today")
                    Button {
                        model.moveToToday(row.id, mustDo: true)
                    } label: {
                        Label("Must do", systemImage: "flame.fill")
                    }
                    .controlSize(.small)
                    .help("Put it in Today's Must do")
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text(verbatim: row.accessibility))
            }
        }
        .card(padding: 12)
    }
}

/// What an empty list says, teaching the words that fill it.
struct BoardEmptyState: View {
    @ObservedObject var model: BoardModel

    var body: some View {
        let empty = model.empty
        let symbol = model.searching ? "magnifyingglass" : model.list.symbol
        let tint: Color = model.searching ? .secondary : model.list.tint
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 38, weight: .regular))
                .foregroundStyle(tint.opacity(0.75))
                .accessibilityHidden(true)
            Text(verbatim: empty.title).font(.title3.weight(.semibold))
            Text(verbatim: empty.message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 380)
            if model.filter != .all && !model.searching {
                Button("Clear filter") { model.filter = .all }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(EdgeInsets(top: 56, leading: 16, bottom: 24, trailing: 16))
        .accessibilityElement(children: .combine)
    }
}

// MARK: The board

/// The open list as columns, by stage or kind, as wide as the page allows (at least 172 points: then it scrolls
/// sideways). A note dragged onto a column takes its stage or kind.
struct BoardColumnsView: View {
    @ObservedObject var model: BoardModel
    var focus: FocusState<BoardModel.Field?>.Binding

    var body: some View {
        GeometryReader { (proxy: GeometryProxy) in
            let count = CGFloat(max(model.columns.count, 1))
            let spacing: CGFloat = 10
            let width = max(172, (proxy.size.width - 44 - spacing * (count - 1)) / count)
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: spacing) {
                    ForEach(model.columns) { (column: BoardModel.Column) in
                        BoardColumnView(model: model, column: column, focus: focus)
                            .frame(width: width)
                    }
                }
                .padding(EdgeInsets(top: 0, leading: 22, bottom: 18, trailing: 22))
                .frame(height: proxy.size.height, alignment: .top)
            }
        }
    }
}

struct BoardColumnView: View {
    @ObservedObject var model: BoardModel
    let column: BoardModel.Column
    var focus: FocusState<BoardModel.Field?>.Binding
    @State private var targeted = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: Self.symbol(column.id))
                    .foregroundStyle(Self.tint(column.id))
                    .accessibilityHidden(true)
                Text(verbatim: column.title).font(.headline)
                Spacer(minLength: 4)
                Text(verbatim: "\(column.rows.count)")
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(EdgeInsets(top: 2, leading: 4, bottom: 0, trailing: 4))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(column.rows) { (row: BoardModel.Row) in
                        BoardCardView(model: model, row: row, focus: focus)
                    }

                    if column.rows.isEmpty {
                        Text(verbatim: "Drop notes here")
                            .font(.callout)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, minHeight: 56)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                    .foregroundStyle(Color(nsColor: .separatorColor)))
                    }
                }
                .padding(.bottom, 4)
            }
        }
        .padding(10)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(shape.fill(Color.primary.opacity(0.035)))
        .overlay(shape.strokeBorder(targeted ? Color.accentColor : Color(nsColor: .separatorColor),
                                    lineWidth: targeted ? 2 : 0.5))
        .onDrop(of: [UTType.text], isTargeted: $targeted) { (providers: [NSItemProvider]) in
            let key = column.id
            return BoardModel.droppedID(providers) { (id: String?) in model.drop(id, on: key) }
        }
    }

    static func symbol(_ key: BoardModel.ColumnKey) -> String {
        switch key {
        case .stage(.inbox): return BoardSmartList.inbox.symbol
        case .stage(.today): return BoardSmartList.today.symbol
        case .stage(.anytime): return BoardSmartList.anytime.symbol
        case .stage(.someday): return BoardSmartList.someday.symbol
        case .stage(.archived): return "archivebox.fill"
        case .kind(let kind): return kind.symbol
        }
    }

    static func tint(_ key: BoardModel.ColumnKey) -> Color {
        switch key {
        case .stage(.inbox): return BoardSmartList.inbox.tint
        case .stage(.today): return BoardSmartList.today.tint
        case .stage(.anytime): return BoardSmartList.anytime.tint
        case .stage(.someday): return BoardSmartList.someday.tint
        case .stage(.archived): return .secondary
        case .kind(let kind): return kind.tint
        }
    }
}

// MARK: Keys

/// The page's keys while it's shown and its window has the keyboard (`BoardModel.command`): read before the menus'
/// and the text boxes', so a key the page uses doesn't also type. A key the page doesn't use goes on as usual.
struct BoardKeyMonitor: NSViewRepresentable {
    let model: BoardModel

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.model = model
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.model = model
    }

    /// Takes the keyboard from whatever had it (a text box, the window's sidebar), so the page's keys reach the rows:
    /// a click on a row or a list.
    @MainActor
    static func takeKeyboard() {
        if let window = NSApp.keyWindow, !(window.firstResponder is NSWindow) {
            window.makeFirstResponder(nil)
        }
    }

    /// The key a key-down is, or nil for one the page never uses.
    static func key(_ event: NSEvent) -> BoardModel.Key? {
        switch event.keyCode {
        case 126: return .up
        case 125: return .down
        case 49: return .space
        case 36, 76: return .enter
        case 53: return .escape
        case 51, 117: return .delete
        default:
            guard let typed = event.charactersIgnoringModifiers?.lowercased(), typed.count == 1,
                  let character = typed.first
            else { return nil }
            return .character(character)
        }
    }

    static func modifiers(_ flags: NSEvent.ModifierFlags) -> BoardModel.Modifiers {
        var modifiers: BoardModel.Modifiers = []
        if flags.contains(.command) {
            modifiers.insert(.command)
        }

        if flags.contains(.shift) {
            modifiers.insert(.shift)
        }

        if flags.contains(.option) {
            modifiers.insert(.option)
        }

        if flags.contains(.control) {
            modifiers.insert(.control)
        }

        return modifiers
    }

    /// Watches the key-downs while it's in a window; lets the mouse through.
    final class MonitorView: NSView {
        weak var model: BoardModel?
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
            guard let model, let window, event.window === window, window.isKeyWindow, window.attachedSheet == nil
            else { return false }
            return BoardKeyMonitor.route(event, to: model, responder: window.firstResponder)
        }
    }

    /// Does what a key-down says on the page, with `responder` having the keyboard; false when it's not the page's.
    /// While a text box (its field editor) or the due time's date has the keyboard, the box is `model.focused`.
    @MainActor
    static func route(_ event: NSEvent, to model: BoardModel, responder: NSResponder?) -> Bool {
        guard let key = key(event) else { return false }
        let typing = responder is NSText || responder is NSTextField || responder is NSDatePicker
        let field: BoardModel.Field? = typing ? (model.focused ?? .other) : nil
        let inbox = model.list == .inbox && !model.searching
        let modifiers = modifiers(event.modifierFlags.intersection(.deviceIndependentFlagsMask))
        guard let command = BoardModel.command(for: key, modifiers: modifiers, field: field, inbox: inbox)
        else { return false }
        return model.perform(command)
    }
}
