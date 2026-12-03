import Foundation

/// The board's Things-style operations (the Idea Board revamp): triage, Today, pins, notes, archive, snooze, the
/// brain's suggestions and splitting a note. Each one changes the board under its lock, saves it (board.json only when
/// a note's own fields change) and tells the `onChange` handlers, as every other change does. An unknown id changes
/// nothing (but still saves and notifies, as `setDone` does).
extension BoardStore {
    /// The note with `id` and its extras.
    public func entry(_ id: String) -> BoardEntry? { entries.first { $0.id == id } }

    /// The smart lists as of now (the store's clock and time zone).
    public func views() -> BoardViews { BoardViews(entries, now: clock(), timeZone: timeZone) }

    /// Makes the note an idea, a brainstorm or a task. Its board.json list follows (`BoardKind.list`), so Windows and
    /// "show my ideas" see the change; it goes on top of the new list.
    public func setKind(_ id: String, _ kind: BoardKind) throws {
        guard let item = items.first(where: { $0.id == id }), BoardKind(item.list) != kind else { return }
        try place(id, in: kind.list(current: item.list, due: item.due), at: 0)
    }

    /// Moves the note to a stage. To Today it's from today (keeping a must-do it has); out of the archive it's open
    /// again (unless it's done).
    public func setStage(_ id: String, _ stage: BoardStage) throws {
        try editExtras(id) { item, extra in
            self.apply(stage, to: &extra, mustDo: extra.mustDo, done: item.done)
        }
    }

    /// Puts the note on Today, from today, in the must-do section or not.
    public func moveToToday(_ id: String, mustDo: Bool = false) throws {
        try editExtras(id) { item, extra in
            self.apply(.today, to: &extra, mustDo: mustDo, done: item.done)
        }
    }

    public func setPinned(_ id: String, _ pinned: Bool) throws {
        try editExtras(id) { _, extra in extra.pinned = pinned }
    }

    public func pin(_ id: String) throws { try setPinned(id, true) }

    public func unpin(_ id: String) throws { try setPinned(id, false) }

    /// The long-form body; blank removes it.
    public func setNotes(_ id: String, _ notes: String?) throws {
        try editExtras(id) { _, extra in extra.notes = Self.nonBlank(notes) }
    }

    /// The title is the note's board.json text, tidied as every note's text is.
    public func setTitle(_ id: String, _ title: String) throws {
        try setText(id, title)
    }

    /// Puts the note away without doing it. Archived notes are in Done & Archive (and search), not in the lists.
    public func archive(_ id: String) throws {
        try editExtras(id) { item, extra in
            self.apply(.archived, to: &extra, mustDo: false, done: item.done)
        }
    }

    /// Takes the note out of the archive, to Anytime.
    public func unarchive(_ id: String) throws {
        try editExtras(id) { item, extra in
            if extra.stage == .archived {
                self.apply(.anytime, to: &extra, mustDo: false, done: item.done)
            }
        }
    }

    /// Moves the note's due time to `until` and lets it notify again. A note on Today that's snoozed to a later day
    /// leaves Today (to Anytime): it comes back on its day through its due time.
    public func snooze(_ id: String, until: Date) throws {
        let tomorrow = BoardDay(clock(), in: timeZone).next(in: timeZone).start(in: timeZone)
        try mutate(extrasOnly: true) { items, extras in
            guard let index = items.firstIndex(where: { $0.id == id }) else { return }
            items[index].due = until
            items[index].notified = false
            if until >= tomorrow, extras[id]?.stage == .today {
                extras[id]?.stage = .anytime
            }
        }
    }

    /// Sets (or, with nil, clears) the brain's suggestion for the note.
    public func setSuggestion(_ id: String, _ suggestion: BoardSuggestion?) throws {
        try editExtras(id) { _, extra in extra.suggestion = suggestion }
    }

    /// The owner said no: the suggestion stays, marked rejected, so the note isn't suggested for again.
    public func rejectSuggestion(_ id: String) throws {
        try editExtras(id) { _, extra in extra.suggestion?.rejected = true }
    }

    /// Applies the note's waiting suggestion and clears it: a duplicate is archived; otherwise its title, kind, due
    /// time (unless it has passed: then it's on Today with no time), stage and notes are set, and a split makes it
    /// several notes (`parts` picks which of the split's titles; all by default). Returns the notes that result (none
    /// for a duplicate; nothing happens to a rejected or missing suggestion, and it returns just the note).
    @discardableResult
    public func acceptSuggestion(_ id: String, parts: IndexSet? = nil) throws -> [BoardItem] {
        guard let entry = entry(id) else { return [] }
        guard let suggestion = entry.extras.suggestion, !suggestion.rejected else { return [entry.item] }
        if let original = suggestion.duplicateOf, original != id, items.contains(where: { $0.id == original }) {
            try mutate(extrasOnly: true) { items, extras in
                guard let item = items.first(where: { $0.id == id }), var extra = extras[id] else { return }
                extra.suggestion = nil
                self.apply(.archived, to: &extra, mustDo: false, done: item.done)
                extras[id] = extra
            }

            return []
        }

        let titles = suggestion.split.enumerated().filter { parts?.contains($0.offset) ?? true }.map(\.element)
        // A suggested time that has passed while the suggestion waited would remind at once: it goes on Today instead,
        // with no time (as "make it today" does).
        let stale = suggestion.due.map { $0 <= clock() } ?? false
        var result: [BoardItem] = []
        try mutate { items, extras in
            guard let index = items.firstIndex(where: { $0.id == id }), var extra = extras[id] else { return }
            var item = items[index]
            if let title = suggestion.title, !BoardStore.tidy(title).isEmpty {
                item.text = BoardStore.tidy(title)
            }

            if let due = suggestion.due, !stale {
                item.due = due
                item.notified = false
            }

            let kind = suggestion.kind ?? BoardKind(item.list)
            let list = kind.list(current: item.list, due: item.due)
            items[index] = item
            if list != item.list {
                BoardStore.place(&items, id, in: list, at: 0)
            }

            if let stage = suggestion.stage {
                self.apply(stage, to: &extra, mustDo: extra.mustDo, done: item.done)
            }

            if stale {
                self.apply(.today, to: &extra, mustDo: extra.mustDo, done: item.done)
            }

            if let notes = Self.nonBlank(suggestion.notes) {
                extra.notes = extra.notes.map { $0 + "\n\n" + notes } ?? notes
            }

            extra.suggestion = nil
            extras[id] = extra
            result = self.split(&items, &extras, id, into: titles)
        }

        return result
    }

    /// Makes one note several: the first title becomes this note's (it keeps its id, history and notes); each other
    /// becomes a new note just below it, in the same list and stage, with its due time (already shown if this one's
    /// was, so a split reminder doesn't pop up again), source and transcript. Blank
    /// titles are skipped; with none, nothing changes. Returns the notes, this one first.
    @discardableResult
    public func split(_ id: String, into titles: [String]) throws -> [BoardItem] {
        var result: [BoardItem] = []
        try mutate { items, extras in
            result = self.split(&items, &extras, id, into: titles)
        }

        return result
    }

    private func split(
        _ items: inout [BoardItem], _ extras: inout [String: BoardExtras], _ id: String, into titles: [String]
    ) -> [BoardItem] {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return [] }
        let parts = titles.map(BoardStore.tidy).filter { !$0.isEmpty }
        guard let first = parts.first else { return [items[index]] }
        items[index].text = first
        var original = items[index]
        let extra = extras[id] ?? .derived(for: original, stage: .inbox)
        var made = [original]
        let now = clock()
        for part in parts.dropFirst() {
            let item = BoardItem(
                list: original.list, text: part, created: now, due: original.due, done: original.done,
                notified: original.notified, order: original.order)
            var copy = BoardExtras(
                kind: extra.kind, stage: extra.stage, todayDate: extra.todayDate, mustDo: extra.mustDo)
            copy.source = extra.source
            copy.transcript = extra.transcript
            copy.closedAt = extra.closedAt
            copy.missed = extra.missed
            items.append(item)
            extras[item.id] = copy
            made.append(item)
        }

        // The new notes go right below this one among its list's open notes.
        if !original.done && made.count > 1 {
            let others = Set(made.dropFirst().map(\.id))
            var open = BoardStore.arrange(
                items.filter { $0.list == original.list && !$0.done && !others.contains($0.id) }, original.list)
            let at = (open.firstIndex { $0.id == id } ?? -1) + 1
            open.insert(contentsOf: made.dropFirst(), at: at)
            for (position, note) in open.enumerated() {
                if let j = items.firstIndex(where: { $0.id == note.id }) {
                    items[j].order = Double(position)
                }
            }

            original = items[index]
            made = [original] + made.dropFirst().map { part in items.first { $0.id == part.id } ?? part }
        }

        return made
    }

    /// Sets the stage, keeping Today's day and the closing time right.
    private func apply(_ stage: BoardStage, to extra: inout BoardExtras, mustDo: Bool, done: Bool) {
        if extra.stage == .archived && stage != .archived && !done {
            extra.closedAt = nil
        }

        if stage == .today {
            if extra.stage != .today {
                extra.todayDate = BoardDay(clock(), in: timeZone)
            }

            extra.mustDo = mustDo
        }

        if stage == .archived && extra.stage != .archived {
            extra.closedAt = extra.closedAt ?? clock()
        }

        extra.stage = stage
    }

    private func editExtras(_ id: String, _ edit: (BoardItem, inout BoardExtras) -> Void) throws {
        try mutate(extrasOnly: true) { items, extras in
            guard let item = items.first(where: { $0.id == id }) else { return }
            var extra = extras[id] ?? .derived(for: item, stage: .inbox)
            edit(item, &extra)
            extras[id] = extra
        }
    }
}
