import AppKit
import SwiftUI
import VoiceAssistantBoard

/// A note's row: its tick box (a task's) or dot (an idea's or a brainstorm's), its title, its chips, and on hover
/// Today, Pin and Archive. An Inbox row has the triage bar; a note the brain has a suggestion for, its chip. A click
/// selects it, a double-click (or ⏎) opens it in place (`BoardDetail`); it can be dragged onto a board column or a
/// sidebar list, and right-clicked for everything else.
struct BoardRowView: View {
    @ObservedObject var model: BoardModel
    let row: BoardModel.Row
    var focus: FocusState<BoardModel.Field?>.Binding
    @State private var hovering = false

    var body: some View {
        if model.editing == row.id, let entry = model.editingEntry {
            BoardDetail(model: model, row: row, entry: entry, focus: focus)
                .padding(.vertical, 4)
        } else {
            collapsed
        }
    }

    private var collapsed: some View {
        let selected = model.selection == row.id
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let fill: Color = selected
            ? Color.accentColor.opacity(0.16) : hovering ? Color.primary.opacity(0.045) : .clear
        let id = row.id
        return HStack(alignment: .top, spacing: 10) {
            BoardMarker(row: row) { model.setDone(id, !row.done) }
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: row.title)
                        .strikethrough(row.done, color: .secondary)
                        .foregroundStyle(row.isClosed ? .secondary : .primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    BoardMarks(row: row)
                    Spacer(minLength: 6)
                    if hovering && !row.isClosed {
                        BoardRowActions(model: model, row: row)
                    }

                    if row.pinned {
                        Image(systemName: "pin.fill")
                            .font(.caption)
                            .foregroundStyle(Color(nsColor: .systemOrange))
                            .help("Pinned")
                            .accessibilityHidden(true)
                    }
                }

                BoardMeta(row: row, list: model.searching ? nil : model.list)
                if let match = row.match {
                    Text(verbatim: match)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if row.triage {
                    BoardTriageBar(model: model, id: id, selected: selected)
                        .padding(.top, 2)
                }

                if let suggestion = row.suggestion {
                    BoardSuggestionChip(model: model, id: id, suggestion: suggestion)
                        .padding(.top, 2)
                }

                if row.summarizing {
                    BoardSummarizing()
                }
            }
        }
        .padding(EdgeInsets(top: 7, leading: 10, bottom: 7, trailing: 10))
        .background(shape.fill(fill))
        .contentShape(shape)
        .onTapGesture(count: 2) { model.beginEdit(id) }
        .onTapGesture {
            focus.wrappedValue = nil
            BoardKeyMonitor.takeKeyboard()
            model.select(id)
        }
        .onHover { (inside: Bool) in hovering = inside }
        .onDrag {
            model.dragBegan(id)
            return BoardModel.dragItem(id)
        }
        .contextMenu { BoardRowMenu(model: model, row: row) }
        .help(row.triage ? "Sort it: A task, I idea, B brainstorm, T Today, S Someday" : "")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: row.accessibility))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .modifier(BoardRowAccessibilityActions(model: model, row: row))
    }
}

/// A note as a card in a board column: the same marker, title and chips, a little more compact. A double-click opens
/// it in a popover.
struct BoardCardView: View {
    @ObservedObject var model: BoardModel
    let row: BoardModel.Row
    var focus: FocusState<BoardModel.Field?>.Binding

    var body: some View {
        let selected = model.selection == row.id
        let id = row.id
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let editing = Binding<Bool>(
            get: { model.editing == id },
            set: { (open: Bool) in
                if !open && model.editing == id {
                    model.finishEdit(save: true)
                }
            })
        return HStack(alignment: .top, spacing: 8) {
            BoardMarker(row: row) { model.setDone(id, !row.done) }
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(verbatim: row.title)
                        .font(.callout)
                        .strikethrough(row.done, color: .secondary)
                        .foregroundStyle(row.isClosed ? .secondary : .primary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    BoardMarks(row: row)
                    Spacer(minLength: 0)
                    if row.pinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(Color(nsColor: .systemOrange))
                            .accessibilityHidden(true)
                    }
                }

                BoardMeta(
                    row: row, list: model.searching ? nil : model.list, compact: true,
                    showsKind: model.grouping != .kind)
                if let suggestion = row.suggestion {
                    BoardSuggestionChip(model: model, id: id, suggestion: suggestion, compact: true)
                }

                if row.summarizing {
                    BoardSummarizing()
                }
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(Theme.cardFill).shadow(color: .black.opacity(0.06), radius: 1, y: 1))
        .overlay(shape.strokeBorder(selected ? Color.accentColor : Color(nsColor: .separatorColor),
                                    lineWidth: selected ? 2 : 0.5))
        .contentShape(shape)
        .onTapGesture(count: 2) { model.beginEdit(id) }
        .onTapGesture {
            focus.wrappedValue = nil
            BoardKeyMonitor.takeKeyboard()
            model.select(id)
        }
        .onDrag {
            model.dragBegan(id)
            return BoardModel.dragItem(id)
        }
        .contextMenu { BoardRowMenu(model: model, row: row) }
        .popover(isPresented: editing, arrowEdge: .trailing) {
            if let entry = model.editingEntry {
                BoardDetail(model: model, row: row, entry: entry, focus: focus, framed: false)
                    .frame(width: 400)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: row.accessibility))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .modifier(BoardRowAccessibilityActions(model: model, row: row))
    }
}

/// A task's round tick box (red while it's overdue), an idea's or a brainstorm's dot, an archived note's box.
struct BoardMarker: View {
    let row: BoardModel.Row
    let toggle: () -> Void

    var body: some View {
        Group {
            if row.archived && !row.done {
                Image(systemName: "archivebox")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .accessibilityLabel(Text(verbatim: "Archived"))
            } else if row.isTask || row.done {
                Button(action: toggle) {
                    Image(systemName: row.done ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 17, weight: .regular))
                        .foregroundStyle(row.done ? Color.accentColor : row.overdue ? Color(nsColor: .systemRed)
                            : row.mustDo ? Color(nsColor: .systemOrange) : Color.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(row.done ? "Not done (Space)" : "Done (Space)")
                .accessibilityLabel(Text(verbatim: (row.done ? "Not done: " : "Done: ") + row.title))
            } else if row.stage == .inbox {
                // Not sorted yet: what it is isn't decided.
                Circle()
                    .strokeBorder(Color.secondary, lineWidth: 1.5)
                    .frame(width: 9, height: 9)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)
            } else {
                Circle()
                    .fill(row.kind.tint)
                    .frame(width: 8, height: 8)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// A row's chips: where a search found it, its kind (ideas and brainstorms, and tasks where kinds mix; not in the
/// Inbox, where it isn't decided, nor in Ideas & Brainstorms, whose sections say it), Today or Must do outside Today,
/// and its due time (red once overdue).
struct BoardMeta: View {
    let row: BoardModel.Row
    /// The list it's shown in; nil in search results.
    let list: BoardSmartList?
    var compact = false
    /// False where the kind goes without saying (a board column by kind).
    var showsKind = true

    var body: some View {
        let kindChip = showsKind && row.stage != .inbox && list != .ideas
            && (row.kind != .task || list == nil || list == .done)
        let todayChip = row.onToday && list != .today && !row.isClosed
        if kindChip || todayChip || row.due != nil || row.place != nil {
            WrapStack(spacing: 5, lineSpacing: 4) {
                if let place = row.place {
                    BoardChip(text: place, symbol: Self.symbol(place), tint: .secondary)
                }

                if kindChip {
                    BoardChip(text: BoardModel.name(row.kind), symbol: row.kind.symbol, tint: row.kind.tint)
                }

                if todayChip {
                    if row.mustDo {
                        BoardChip(text: "Must do", symbol: "flame.fill", tint: Color(nsColor: .systemOrange))
                    } else {
                        BoardChip(text: "Today", symbol: "star.fill", tint: Color(nsColor: .systemYellow))
                    }
                }

                if let due = row.due {
                    BoardChip(
                        text: row.missed ? "\(due) · missed" : row.overdue ? "\(due) · overdue" : due,
                        symbol: row.overdue ? "alarm.fill" : "alarm",
                        tint: row.overdue ? Color(nsColor: .systemRed) : .secondary, strong: row.overdue)
                }

            }
            .accessibilityHidden(true)
        }
    }
}

/// Small marks after a title: it has notes, it was said by voice.
struct BoardMarks: View {
    let row: BoardModel.Row

    var body: some View {
        if row.hasNotes || row.fromVoice {
            HStack(spacing: 4) {
                if row.hasNotes {
                    Image(systemName: "note.text").help("Has notes")
                }

                if row.fromVoice {
                    Image(systemName: "mic.fill").help("Said by voice")
                }
            }
            .font(.caption)
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
        }
    }
}

extension BoardMeta {
    /// The symbol of the list a search hit is in.
    static func symbol(_ place: String) -> String {
        switch place {
        case "Archived": return "archivebox"
        case "Done": return "checkmark.circle"
        default:
            return BoardSmartList.allCases.first { BoardModel.name($0) == place }?.symbol ?? "tray.full"
        }
    }
}

/// A small tinted capsule: an icon and a word.
struct BoardChip: View {
    let text: String
    let symbol: String
    let tint: Color
    var strong = false

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 9, weight: .semibold))
            Text(verbatim: text).lineLimit(1)
        }
        .font(.caption.weight(strong ? .semibold : .medium))
        .foregroundStyle(tint)
        .padding(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 7))
        .background(Capsule().fill(tint.opacity(0.13)))
    }
}

/// Today, Pin and Archive, on the row the mouse is over.
struct BoardRowActions: View {
    @ObservedObject var model: BoardModel
    let row: BoardModel.Row

    var body: some View {
        let id = row.id
        HStack(spacing: 2) {
            action(row.onToday ? "star.slash" : "star", row.onToday ? "Take off Today (⌘T)" : "Today (⌘T)") {
                if row.onToday {
                    model.setStage(id, .anytime)
                } else {
                    model.moveToToday(id)
                }
            }

            action(row.pinned ? "pin.slash" : "pin", row.pinned ? "Unpin (⌘P)" : "Pin (⌘P)") {
                model.setPinned(id, !row.pinned)
            }

            action("archivebox", "Archive (⌘⌫)") { model.archive(id) }
            action("square.and.pencil", "Open (⏎)") { model.beginEdit(id) }
        }
    }

    private func action(_ symbol: String, _ help: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Image(systemName: symbol)
                .font(.system(size: 12))
                .frame(width: 22, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help(help)
        .accessibilityLabel(Text(verbatim: help))
    }
}

/// The Inbox's triage bar: Task · Idea · Brainstorm · Today · Someday · Archive, each with its key; just their icons
/// where the row is narrow.
struct BoardTriageBar: View {
    @ObservedObject var model: BoardModel
    let id: String
    /// The selected row's bar is buttons that name their keys; the others' are quieter.
    var selected = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(labels: true)
            bar(labels: false)
        }
    }

    private func bar(labels: Bool) -> some View {
        HStack(spacing: selected ? 4 : 12) {
            ForEach(BoardModel.Triage.allCases, id: \.self) { (choice: BoardModel.Triage) in
                let key = choice.key.map { String($0).uppercased() } ?? "⌘⌫"
                let button = Button {
                    model.triage(id, choice)
                } label: {
                    if labels {
                        HStack(spacing: 4) {
                            Image(systemName: Self.symbol(choice))
                            Text(verbatim: choice.title)
                            if selected {
                                Text(verbatim: key)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    } else {
                        Image(systemName: Self.symbol(choice))
                    }
                }
                .controlSize(.small)
                .help("\(choice.title) (\(key))")
                .accessibilityLabel(Text(verbatim: choice.title))
                if selected {
                    button.buttonStyle(.bordered)
                } else {
                    button.buttonStyle(.borderless).foregroundStyle(.secondary)
                }
            }
        }
        .font(.callout)
        .fixedSize()
    }

    static func symbol(_ choice: BoardModel.Triage) -> String {
        switch choice {
        case .task: return BoardKind.task.symbol
        case .idea: return "lightbulb"
        case .brainstorm: return "bubble.left.and.bubble.right"
        case .today: return "star"
        case .someday: return "moon.zzz"
        case .archive: return "archivebox"
        }
    }
}

/// The brain's suggestion for a note, never applied until accepted: "Suggest: Task · Today · “Book Goa flights”" with
/// Accept and Reject, and a split's parts each to accept on its own.
struct BoardSuggestionChip: View {
    @ObservedObject var model: BoardModel
    let id: String
    let suggestion: BoardModel.Suggestion
    var compact = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text(verbatim: "Suggest: " + suggestion.summary)
                    .font(.callout)
                    .lineLimit(compact ? 3 : 2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if !compact {
                    buttons
                }
            }

            if compact {
                buttons
            }

            if let notes = suggestion.notes {
                Text(verbatim: notes)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(compact ? 6 : 10)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.leading, 20)
            }

            ForEach(suggestion.parts.indices, id: \.self) { (index: Int) in
                HStack(spacing: 6) {
                    Text(verbatim: "• " + suggestion.parts[index])
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Just this") { model.acceptSuggestion(id, parts: IndexSet(integer: index)) }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .help("Keep only this part")
                }
                .padding(.leading, 20)
            }
        }
        .padding(EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8))
        .background(shape.fill(Color.accentColor.opacity(0.08)))
        .overlay(shape.strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 0.5))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "Suggestion: " + suggestion.summary))
    }

    /// Accept and Reject; on a narrow board card, just their icons.
    private var buttons: some View {
        ViewThatFits(in: .horizontal) {
            buttons(labels: true)
            buttons(labels: false)
        }
    }

    private func buttons(labels: Bool) -> some View {
        HStack(spacing: 4) {
            Button {
                model.acceptSuggestion(id)
            } label: {
                if labels {
                    Label("Accept", systemImage: "checkmark")
                } else {
                    Image(systemName: "checkmark")
                }
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .help("Accept: make the change")
            .accessibilityLabel(Text(verbatim: "Accept"))
            Button {
                model.rejectSuggestion(id)
            } label: {
                if labels {
                    Label("Reject", systemImage: "xmark")
                } else {
                    Image(systemName: "xmark")
                }
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .help("Reject: leave it as it is")
            .accessibilityLabel(Text(verbatim: "Reject"))
        }
        .fixedSize()
    }
}

/// "Summarizing…" under a brainstorm while the brain sums it up.
struct BoardSummarizing: View {
    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(verbatim: "Summarizing…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A row's right-click menu.
struct BoardRowMenu: View {
    @ObservedObject var model: BoardModel
    let row: BoardModel.Row

    var body: some View {
        let id = row.id
        Button("Open") { model.beginEdit(id) }
        Button(row.done ? "Mark as not done" : "Mark as done") { model.setDone(id, !row.done) }
        Divider()
        if row.archived {
            Button("Unarchive") { model.unarchive(id) }
        } else {
            Button(row.onToday ? "Take off Today" : "Today") {
                if row.onToday {
                    model.setStage(id, .anytime)
                } else {
                    model.moveToToday(id)
                }
            }

            Button(row.mustDo ? "Not a must-do" : "Must do today") { model.setMustDo(id, !row.mustDo) }
            Menu("Move to") {
                ForEach([BoardStage.inbox, .anytime, .someday], id: \.self) { (stage: BoardStage) in
                    Button(BoardModel.name(stage)) { model.setStage(id, stage) }
                        .disabled(row.stage == stage)
                }
            }

            Menu("Make it") {
                ForEach(BoardKind.allCases, id: \.self) { (kind: BoardKind) in
                    Button("A" + (kind == .idea ? "n " : " ") + BoardModel.name(kind).lowercased()) {
                        model.setKind(id, kind)
                    }
                    .disabled(row.kind == kind)
                }
            }

            if row.due != nil && !row.done {
                Menu("Snooze") {
                    ForEach(BoardModel.Snooze.allCases, id: \.self) { (choice: BoardModel.Snooze) in
                        Button(choice.label) { model.snooze(id, choice) }
                    }
                }
            }

            Button(row.pinned ? "Unpin" : "Pin") { model.setPinned(id, !row.pinned) }
            Button("Archive") { model.archive(id) }
            if row.kind == .brainstorm && model.canSummarize {
                Button("Summarize") { model.summarize(id) }
                    .disabled(row.summarizing)
            }
        }

        Divider()
        Button("Delete", role: .destructive) { model.delete(id) }
    }
}

/// VoiceOver's actions on a row: what its buttons and keys do.
struct BoardRowAccessibilityActions: ViewModifier {
    @ObservedObject var model: BoardModel
    let row: BoardModel.Row

    func body(content: Content) -> some View {
        let id = row.id
        content
            .accessibilityAction(named: Text(verbatim: row.done ? "Mark as not done" : "Mark as done")) {
                model.setDone(id, !row.done)
            }
            .accessibilityAction(named: Text(verbatim: "Open")) { model.beginEdit(id) }
            .accessibilityAction(named: Text(verbatim: row.onToday ? "Take off Today" : "Today")) {
                if row.onToday {
                    model.setStage(id, .anytime)
                } else {
                    model.moveToToday(id)
                }
            }
            .accessibilityAction(named: Text(verbatim: row.pinned ? "Unpin" : "Pin")) {
                model.setPinned(id, !row.pinned)
            }
            .accessibilityAction(named: Text(verbatim: row.archived ? "Unarchive" : "Archive")) {
                if row.archived {
                    model.unarchive(id)
                } else {
                    model.archive(id)
                }
            }
    }
}

/// A note open in place: its title and notes to edit, what was said (when it came by voice), and its kind, stage
/// (with Must do on Today), due time and pin, which change at once; Archive and Delete. Esc or ⏎ in the title closes
/// it, saving the title and notes.
struct BoardDetail: View {
    @ObservedObject var model: BoardModel
    let row: BoardModel.Row
    let entry: BoardEntry
    var focus: FocusState<BoardModel.Field?>.Binding
    /// Drawn as a card (in a list); not in a popover, which is one already.
    var framed = true

    var body: some View {
        let id = entry.id
        let shape = RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                BoardMarker(row: row) { model.setDone(id, !row.done) }
                TextField("Title", text: $model.editText)
                    .textFieldStyle(.plain)
                    .font(.title3.weight(.semibold))
                    .focused(focus, equals: .title)
                    .onSubmit { model.finishEdit(save: true) }
                    .accessibilityLabel(Text(verbatim: "Title"))
            }

            TextField("Notes", text: $model.editNotes, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(2...10)
                .focused(focus, equals: .notes)
                .foregroundStyle(.primary)
                .padding(.leading, 28)
                .accessibilityLabel(Text(verbatim: "Notes"))
            if let transcript = entry.extras.transcript {
                DisclosureGroup {
                    Text(verbatim: transcript)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("What you said", systemImage: "waveform")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 28)
            }

            Divider().padding(.leading, 28)
            WrapStack(spacing: 10, lineSpacing: 8) {
                kindPicker
                stagePicker
                if entry.extras.stage == .today {
                    Toggle(isOn: Binding(get: { entry.extras.mustDo }, set: { model.setMustDo(id, $0) })) {
                        Text(verbatim: "Must do")
                    }
                    .toggleStyle(.checkbox)
                }

                dueControl
                Toggle(isOn: Binding(get: { entry.extras.pinned }, set: { model.setPinned(id, $0) })) {
                    Label("Pin", systemImage: "pin")
                }
                .toggleStyle(.button)
                .controlSize(.small)
            }
            .padding(.leading, 28)
            HStack(spacing: 8) {
                Text(verbatim: model.info(entry))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if entry.extras.kind == .brainstorm && model.canSummarize && !row.isClosed {
                    Button {
                        model.summarize(id)
                    } label: {
                        Label("Summarize", systemImage: "sparkles")
                    }
                    .disabled(row.summarizing)
                    .help("The AI brain sums it up; it's added to the notes only if you accept")
                }

                if entry.extras.stage == .archived {
                    Button("Unarchive") { model.unarchive(id) }
                } else {
                    Button("Archive") { model.archive(id) }
                }

                Button("Delete", role: .destructive) { model.delete(id) }
                Button("Done") { model.finishEdit(save: true) }
                    .buttonStyle(.borderedProminent)
                    .help("Save and close (Esc)")
            }
            .controlSize(.small)
            .padding(.leading, 28)
        }
        .padding(14)
        .background {
            if framed {
                shape.fill(Theme.cardFill).shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            }
        }
        .overlay {
            if framed {
                shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
            }
        }
        .environment(\.timeZone, model.timeZone)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "Editing " + entry.item.text))
    }

    private var kindPicker: some View {
        let id = entry.id
        return Picker(selection: Binding(get: { entry.extras.kind }, set: { model.setKind(id, $0) })) {
            ForEach(BoardKind.allCases, id: \.self) { (kind: BoardKind) in
                Text(verbatim: BoardModel.name(kind)).tag(kind)
            }
        } label: {
            Text(verbatim: "Kind")
        }
        .pickerStyle(.menu)
        .controlSize(.small)
        .fixedSize()
    }

    private var stagePicker: some View {
        let id = entry.id
        let stages: [BoardStage] = [.inbox, .today, .anytime, .someday, .archived]
        return Picker(selection: Binding(get: { entry.extras.stage }, set: { model.setStage(id, $0) })) {
            ForEach(stages, id: \.self) { (stage: BoardStage) in
                Text(verbatim: BoardModel.name(stage)).tag(stage)
            }
        } label: {
            Text(verbatim: "When")
        }
        .pickerStyle(.menu)
        .controlSize(.small)
        .fixedSize()
    }

    @ViewBuilder private var dueControl: some View {
        let id = entry.id
        if let due = entry.item.due {
            HStack(spacing: 4) {
                DatePicker(
                    selection: Binding(get: { due }, set: { model.setDue(id, $0) }),
                    displayedComponents: [.date, .hourAndMinute]
                ) {
                    Text(verbatim: "Due")
                }
                .datePickerStyle(.compact)
                .controlSize(.small)
                .fixedSize()
                Button {
                    model.setDue(id, nil)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("No due time")
                .accessibilityLabel(Text(verbatim: "Remove the due time"))
                if !entry.item.done {
                    Menu {
                        ForEach(BoardModel.Snooze.allCases, id: \.self) { (choice: BoardModel.Snooze) in
                            Button(choice.label) { model.snooze(id, choice) }
                        }
                    } label: {
                        Label("Snooze", systemImage: "zzz")
                    }
                    .menuStyle(.borderlessButton)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Put it off: 10 minutes, 1 hour or tomorrow 9 AM")
                }
            }
        } else {
            Button {
                model.setDue(id, model.newDue())
            } label: {
                Label("Due time", systemImage: "alarm")
            }
            .controlSize(.small)
            .help("Add a due time (tomorrow 9 AM, then change it)")
        }
    }
}
