import Foundation
import VoiceAssistantBoard
import VoiceAssistantCore

/// The idea board's AI (the Idea Board revamp, phase 4), on the local brain only: it suggests and the owner accepts or
/// rejects; nothing on the board changes until Accept.
///
/// - Suggestions: a note captured in the Inbox (within the last day) gets the brain's suggestion of what it is, when,
///   a tidier title, a split, or that it repeats another note (`BoardAI`), saved as the note's waiting suggestion for
///   its chip. Only while the brain is loaded and nothing else uses it (`brainFree`: no dictation, no voice request,
///   no live avatar session), one note at a time, each within `timeout`; and as soon as something else wants the
///   brain, the request is cancelled (the note is asked about again later). A note is asked about once, and one with a
///   suggestion (rejected or not) never again. Capturing never waits for it.
/// - Summaries: Summarize on a brainstorm makes a suggestion to add the summary to its notes; on the Ideas &
///   Brainstorms list, a summary card whose Accept files it as a new brainstorm. These the owner asks for, so they may
///   wait for the brain to load.
/// - The daily brief: the board's template (`BoardBrief`) at once, worded by the brain when it's loaded and free; made
///   on the first look at Today each day (kept in app-state.json, so a restart doesn't make it again), and again on
///   Regenerate. "What's on today" says the brain's wording while
///   the board still says the same, and the template otherwise.
///
/// Main thread, but for `spokenBrief`, which the voice command calls from the host's queue.
@MainActor
public final class BoardAssistant: ObservableObject {
    /// Today's brief as the card shows it.
    public struct Brief: Equatable, Sendable {
        public let text: String
        /// Worded by the brain (else the template).
        public let byBrain: Bool
        public let day: BoardDay
        /// When it was made.
        public let at: Date
    }

    /// How long a suggestion or the brief's wording may take.
    public nonisolated static let timeout: TimeInterval = 20
    /// How long a summary the owner asked for may take, loading the model included.
    public nonisolated static let summaryTimeout: TimeInterval = 90
    /// How recent an Inbox note must be to be asked about: the Inbox of before isn't gone through all at once.
    public nonisolated static let recent: TimeInterval = 24 * 3600
    /// How often it looks again for a note to ask about (the brain may have loaded meanwhile).
    public nonisolated static let retryInterval: TimeInterval = 60
    /// How often a request asked unasked checks that nothing else wants the brain.
    nonisolated static let yieldCheck: TimeInterval = 0.2
    /// `summarizing`'s key for the Ideas & Brainstorms list.
    public nonisolated static let ideasKey = "ideas"

    @Published public private(set) var brief: Brief?
    /// The brain is wording the brief.
    @Published public private(set) var briefing = false
    /// What's being summarized: notes' ids, and `ideasKey` for the list.
    @Published public private(set) var summarizing: Set<String> = []
    /// The Ideas & Brainstorms list's summary, waiting for Accept or Reject.
    @Published public private(set) var ideasSummary: String?

    nonisolated let board: BoardStore
    private let brain: BrainModel?
    private let brainFree: @Sendable () -> Bool
    private let timeout: TimeInterval
    private let summaryTimeout: TimeInterval
    private let report: @MainActor (String) -> Void
    /// The brief's facts and wording last made: what "what's on today" says while the facts are the same.
    private nonisolated let lastBrief = Locked<(facts: BoardBrief, text: String)?>(nil)
    /// Where today's brief is kept, so it's made once a day across launches.
    private let state: AppState
    private var asking = false
    private var asked: Set<String> = []
    private var timer: Timer?

    /// - Parameters:
    ///   - board: The idea board.
    ///   - brain: The AI brain; nil while it's switched off (then only the brief's template).
    ///   - brainFree: Nothing else is using the brain now (`AssistantHost.brainIsFree`).
    ///   - timeout: How long a suggestion or the brief's wording may take.
    ///   - summaryTimeout: How long a summary may take.
    ///   - report: Says why a summary couldn't be made, by the menu bar icon.
    ///   - statePath: app-state.json, where today's brief is kept between launches; nil keeps it in memory only.
    public init(
        board: BoardStore, brain: BrainModel?, brainFree: @escaping @Sendable () -> Bool = { true },
        timeout: TimeInterval = BoardAssistant.timeout, summaryTimeout: TimeInterval = BoardAssistant.summaryTimeout,
        report: @escaping @MainActor (String) -> Void = { _ in }, statePath: String? = nil
    ) {
        self.board = board
        self.brain = brain
        self.brainFree = brainFree
        self.timeout = timeout
        self.summaryTimeout = summaryTimeout
        self.report = report
        state = AppState(path: statePath)
        // Today's brief, if it was made in an earlier launch today (an older one is left for `ensureBrief` to replace).
        let today = BoardDay(board.now, in: board.timeZone)
        if let saved = state.values.brief, let day = BoardDay(saved.day), day == today {
            brief = Brief(text: saved.text, byBrain: saved.byBrain, day: day, at: saved.at)
        }
    }

    /// Starts watching the board for captures (and looking again every `retryInterval`).
    public func start() {
        board.onChange { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.suggestNext()
                }
            }
        }

        let timer = Timer(timeInterval: Self.retryInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.suggestNext()
            }
        }

        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        suggestNext()
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// The brain is loaded and nothing else is using it: what the board asks unasked.
    public var brainLoaded: Bool { brain?.availability == .ready && brainFree() }

    /// The brain can be asked when the owner asks (Summarize): it's on and installed, loaded or not.
    public var canSummarize: Bool {
        switch brain?.availability {
        case .sleeping?, .loading?, .ready?, .failed?: return true
        case .off?, .notInstalled?, nil: return false
        }
    }

    // MARK: Suggestions

    /// Asks about the next note that needs it, unless one is being asked about or the brain is busy or not loaded.
    public func suggestNext() {
        guard !asking, let brain, brainLoaded else { return }
        let now = board.now
        let cutoff = now.addingTimeInterval(-Self.recent)
        guard let entry = board.views().inbox().first(where: {
            $0.extras.suggestion == nil && !asked.contains($0.id) && $0.item.created >= cutoff
        }) else { return }

        asked.insert(entry.id)
        asking = true
        let request = BoardAI.suggestionPrompt(for: entry, among: board.entries, now: now, timeZone: board.timeZone)
        let timeout = self.timeout, free = brainFree
        Task { [weak self] in
            let reply = await Self.ask(brain, request.prompt, timeout: timeout, yielding: free)
            self?.suggested(entry, reply, request.candidates)
        }
    }

    private func suggested(_ asked: BoardEntry, _ answer: Answer, _ candidates: [String]) {
        asking = false
        guard case .reply(let reply) = answer else {
            if answer == .yielded {
                // Something else wanted the brain: this note's turn comes again.
                self.asked.remove(asked.id)
                Log.info("board: a suggestion gave way to another request")
            } else {
                Log.info("board: no suggestion for a capture")
                suggestNext()
            }

            return
        }

        defer { suggestNext() }
        // Only if the note is still as it was asked about: in the Inbox, unchanged, with no suggestion.
        guard let entry = board.entry(asked.id), entry.extras.stage == .inbox,
              entry.extras.suggestion == nil, entry.item.text == asked.item.text,
              let suggestion = BoardAI.parseSuggestion(
                  reply, for: entry, candidates: candidates, now: board.now, timeZone: board.timeZone)
        else {
            Log.info("board: no suggestion for a capture")
            return
        }

        do {
            try board.setSuggestion(entry.id, suggestion)
            Log.info("board: suggestion ready")
        } catch {
            Log.warn("board: the suggestion couldn't be saved: \(Log.kind(of: error))")
        }
    }

    // MARK: Summaries

    /// Summarize on a brainstorm (or an idea): the brain's summary becomes the note's suggestion, to add to its notes.
    public func summarize(_ id: String) {
        guard let entry = board.entry(id), !summarizing.contains(id), let brain = usableBrain() else { return }
        summarizing.insert(id)
        let prompt = BoardAI.summaryPrompt(for: [entry])
        let timeout = summaryTimeout
        Task { [weak self] in
            let reply = await Self.ask(brain, prompt, timeout: timeout).text
            self?.summarized(id, reply)
        }
    }

    private func summarized(_ id: String, _ reply: String?) {
        summarizing.remove(id)
        guard let summary = reply.flatMap(BoardAI.parseSummary) else {
            report("The AI brain couldn't summarize that. Try again in a moment.")
            return
        }

        do {
            try board.setSuggestion(id, BoardSuggestion(notes: summary))
        } catch {
            report("Something went wrong: \(error.localizedDescription)")
        }
    }

    /// Summarize on the Ideas & Brainstorms list: the brain's summary of them all, as a card to accept.
    public func summarizeIdeas() {
        let ideas = board.views().ideas()
        guard !summarizing.contains(Self.ideasKey) else { return }
        guard !ideas.isEmpty else {
            report("There are no ideas or brainstorms to summarize yet.")
            return
        }

        guard let brain = usableBrain() else { return }
        summarizing.insert(Self.ideasKey)
        let prompt = BoardAI.summaryPrompt(for: ideas)
        let timeout = summaryTimeout
        Task { [weak self] in
            let reply = await Self.ask(brain, prompt, timeout: timeout).text
            self?.summarizedIdeas(reply)
        }
    }

    private func summarizedIdeas(_ reply: String?) {
        summarizing.remove(Self.ideasKey)
        guard let summary = reply.flatMap(BoardAI.parseSummary) else {
            report("The AI brain couldn't summarize your ideas. Try again in a moment.")
            return
        }

        ideasSummary = summary
    }

    /// The list's summary, accepted: a new brainstorm in Anytime, “Summary of ideas & brainstorms, 3 Dec”, with the
    /// summary as its notes.
    @discardableResult
    public func acceptIdeasSummary() throws -> BoardItem? {
        guard let summary = ideasSummary else { return nil }
        ideasSummary = nil
        let day = BoardBrief.day(board.now, board.timeZone).split(separator: " ").dropFirst().joined(separator: " ")
        return try board.capture(
            .brainstorm, "Summary of ideas & brainstorms, \(day)", due: nil,
            as: BoardCapture(stage: .anytime, notes: summary))
    }

    public func rejectIdeasSummary() {
        ideasSummary = nil
    }

    /// The brain, when it can take a request the owner made: on, installed and not busy; otherwise nil, saying why.
    private func usableBrain() -> BrainModel? {
        guard let brain, canSummarize else {
            report("Summaries need the AI brain: switch it on and download it in Settings.")
            return nil
        }

        guard brainFree() else {
            report("The AI brain is busy right now. Try again in a moment.")
            return nil
        }

        return brain
    }

    // MARK: The daily brief

    /// The first look at Today each day: the brief, if today's isn't made yet.
    public func ensureBrief() {
        if brief?.day != BoardDay(board.now, in: board.timeZone) {
            regenerateBrief()
        }
    }

    /// Makes the brief again: the template at once, then the brain's wording if it's loaded and free.
    public func regenerateBrief() {
        let now = board.now
        let facts = BoardBrief(board.views())
        let template = facts.text(timeZone: board.timeZone)
        let made = Brief(text: template, byBrain: false, day: facts.day, at: now)
        brief = made
        lastBrief.value = (facts, template)
        save(made)
        guard !briefing, let brain, brainLoaded else { return }
        briefing = true
        let prompt = BoardAI.briefPrompt(facts, timeZone: board.timeZone)
        let timeout = self.timeout, free = brainFree
        Task { [weak self] in
            let reply = await Self.ask(brain, prompt, timeout: timeout, yielding: free).text
            self?.worded(made, facts, reply)
        }
    }

    private func worded(_ made: Brief, _ facts: BoardBrief, _ reply: String?) {
        briefing = false
        // Only onto the brief it was asked for: not after a regenerate or a new day.
        guard brief == made, let text = reply.flatMap({ BoardAI.parseBrief($0, facts, timeZone: board.timeZone) })
        else { return }
        let worded = Brief(text: text, byBrain: true, day: made.day, at: made.at)
        brief = worded
        lastBrief.value = (facts, text)
        save(worded)
    }

    private func save(_ brief: Brief) {
        let saved = AppState.Brief(day: brief.day.description, text: brief.text, byBrain: brief.byBrain, at: brief.at)
        state.update { $0.brief = saved }
    }

    /// What "Hey Jarvis, what's on today" says: the brief last made while the board still says the same, else the
    /// template as of now. Safe from any thread.
    public nonisolated func spokenBrief() -> String {
        let facts = BoardBrief(board.views())
        if let last = lastBrief.value, last.facts == facts {
            return last.text
        }

        return facts.text(timeZone: board.timeZone)
    }

    // MARK: Asking the brain

    /// How a request to the brain ended.
    enum Answer: Equatable, Sendable {
        case reply(String)
        /// It failed, or took longer than its time.
        case failed
        /// Something else wanted the brain, so it was cancelled.
        case yielded

        var text: String? {
            if case .reply(let text) = self {
                return text
            }

            return nil
        }
    }

    /// The brain's free-text reply to `prompt`. It's cancelled after `timeout`, and, with `yielding`, as soon as that
    /// says the brain isn't free (checked every `yieldCheck`), so a request asked unasked never holds up yours.
    nonisolated static func ask(
        _ brain: BrainModel, _ prompt: BoardAI.Prompt, timeout: TimeInterval,
        yielding free: (@Sendable () -> Bool)? = nil
    ) async -> Answer {
        let messages = [ChatTurn(role: "system", content: prompt.system), ChatTurn(role: "user", content: prompt.user)]
        let maxTokens = prompt.maxTokens
        return await withTaskGroup(of: Answer.self) { group in
            group.addTask {
                guard let reply = try? await brain.converse(messages, maxTokens: maxTokens) else { return .failed }
                return .reply(reply)
            }

            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                return .failed
            }

            if let free {
                group.addTask {
                    while !Task.isCancelled {
                        if !free() {
                            return .yielded
                        }

                        try? await Task.sleep(nanoseconds: UInt64(yieldCheck * 1_000_000_000))
                    }

                    return .failed
                }
            }

            let first = await group.next() ?? .failed
            group.cancelAll()
            return first
        }
    }
}
