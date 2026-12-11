import Foundation
import ThumbFreeCore
import VoiceAssistantBoard

/// A status line for the pill: the mode, how it went, the message and what was heard, and where the assistant is
/// acting ("Chrome › YouTube › Search") after a navigation command (C#'s `StatusUpdate`; ThumbFreeCore's has no mode
/// or place).
public struct AssistantStatus: Equatable, Sendable {
    public var mode: InteractionMode
    public var kind: StatusKind
    public var message: String
    public var heard: String?
    public var place: String?

    /// What Jarvis is doing when the message itself doesn't say it by its kind: thinking, or pointing without acting.
    /// Nil: the kind says it (a success is done, a warning or an error couldn't be done).
    public var phase: AssistantPhase?

    public init(
        mode: InteractionMode, kind: StatusKind, message: String, heard: String? = nil, place: String? = nil,
        phase: AssistantPhase? = nil
    ) {
        self.mode = mode
        self.kind = kind
        self.message = message
        self.heard = heard
        self.place = place
        self.phase = phase
    }
}

public struct ControllerOptions {
    public var returnToCommandModeAfterSend: Bool

    /// Commands below this average token probability are ignored rather than run or typed.
    public var minCommandConfidence: Float

    /// When true, listening starts in standby and commands need the wake word.
    public var wakeWordEnabled: Bool

    /// How long commands work without repeating the wake word (refreshed by each command), in seconds.
    public var awakeTimeout: TimeInterval

    /// A rephrasing within this many seconds after an unrecognised phrase is learned as its meaning.
    public var learnWindow: TimeInterval

    public var wakeWordLabel: String

    /// The most the AI brain may take to answer, in seconds (C#'s `BrainPlanLimit`). At most a day: more, or
    /// `.infinity`, waits a day.
    public var brainPlanLimit: TimeInterval

    /// How long right after a command another request in command mode still reaches the AI brain without repeating
    /// the wake word, in seconds (`0` disables it).
    public var brainFollowUpTimeout: TimeInterval

    /// Smart formatting for dictation, as ThumbFree does it (on in the app unless Settings turns it off): a corrected
    /// time or day keeps only the correction, and where the box takes line breaks emails and spoken lists are laid out
    /// (`layOutDictation`).
    public var smartFormatting: Bool

    /// "Words I use often" (`Vocabulary.parse`d): exact and near-miss matches in dictation take their spelling, before
    /// the formatter runs.
    public var vocabulary: [String]

    /// Casual style in chat apps (on in the app unless Settings turns it off): a message ends without its full stop
    /// (`ChatStyle`).
    public var casualChat: Bool

    /// Settings › Speed (`AssistantSpeed`): Fast keeps the AI brain's screen, plan and waits short.
    public var speed: AssistantSpeed

    /// How long an action waits after `InteractionController.onPointer` showed where it acts, in seconds, so the
    /// pointer is about there when it happens (0: no wait). The app's is under 150 ms.
    public var pointerLead: TimeInterval
    public var clock: () -> Date

    public init(
        returnToCommandModeAfterSend: Bool = true,
        minCommandConfidence: Float = 0.3,
        wakeWordEnabled: Bool = true,
        awakeTimeout: TimeInterval = 30,
        learnWindow: TimeInterval = 30,
        wakeWordLabel: String = "Hey Jarvis",
        brainPlanLimit: TimeInterval = 60,
        brainFollowUpTimeout: TimeInterval = 0,
        smartFormatting: Bool = false,
        vocabulary: [String] = [],
        casualChat: Bool = false,
        speed: AssistantSpeed = .accurate,
        pointerLead: TimeInterval = 0,
        clock: @escaping () -> Date = { Date() }
    ) {
        self.returnToCommandModeAfterSend = returnToCommandModeAfterSend
        self.minCommandConfidence = minCommandConfidence
        self.wakeWordEnabled = wakeWordEnabled
        self.awakeTimeout = awakeTimeout
        self.learnWindow = learnWindow
        self.wakeWordLabel = wakeWordLabel
        self.brainPlanLimit = brainPlanLimit
        self.brainFollowUpTimeout = brainFollowUpTimeout
        self.smartFormatting = smartFormatting
        self.vocabulary = vocabulary
        self.casualChat = casualChat
        self.speed = speed
        self.pointerLead = pointerLead
        self.clock = clock
    }
}

/// Owns the standby, command and dictation state machine (windows-voice-assistant's InteractionController.cs, with its
/// Navigation and Brain parts in the other two files). Its methods throw what the desktop or the board throws (typing
/// stops there), and `CancellationError` when cancelled.
///
/// It isn't thread-safe, and its async methods aren't isolated to an actor, so the host keeps this contract, as the
/// Windows host does with its one work queue:
/// - One task makes the calls (`handleTranscript`, `tick`, `setListening`, `insertDictation`, `repeatLastTranscript`
///   and `clearUntypedText`) and awaits each before making the next. It also reads `mode`, `target`, `place`,
///   `untypedText` and `lastTranscript`, and asks `worthTranscribingInStandby`, between them. An actor alone isn't
///   enough: it starts another call while one waits at an `await`, and a request to the brain can wait a minute.
/// - A call that starts while another is running is a bug in the host. Debug builds stop at an assertion. Release
///   builds log it (`onTrace`), and the call does nothing and says so, so the two can't race and nothing is lost
///   silently: `handleTranscript` throws `ControllerBusy`, and the host drops the speech and says "Still working on
///   your last request." (it never queues it: a "yes" must not run after a plan); `insertDictation` and
///   `repeatLastTranscript` throw it, and the host keeps the text to type later; `setListening` and
///   `clearUntypedText` return false, and the host calls them again once the running call has ended; `tick` returns
///   false, and the next tick does its work.
/// - While `isBrainRunning`, the host drops speech rather than queueing it (it would run late, on a changed screen),
///   and Esc cancels the task running the call. `isBrainRunning` and `brainChanges` are safe to read from any thread.
/// - The `on…` callbacks run during a call, on its task's thread, which isn't the main thread: the host hops to the
///   main actor for its UI, and never calls back into the controller from a callback (it queues the work instead).
/// - `brain`, `board` and the callbacks are set before the first call.
public final class InteractionController {
    let desktop: JarvisDesktop
    let apps: AppCatalog
    let parser: CommandParser
    let formatter: DictationFormatter
    let options: ControllerOptions
    let memory: PhraseMemory?

    /// The length of each phrase typed, the last at the end, for "scratch that".
    var segments: [Int] = []

    /// The end of what was last typed (or left after an edit), in UTF-16 units, to trust a field's text only while it
    /// still ends this way.
    var typedTail: [UInt16]?
    var targetProfile: AppEntry?
    var boxHadText = false
    var needsLeadingSpace = false
    var endsSentence = true
    var searchField = false

    /// Voice typing's box, read when typing starts: whether it takes line breaks (nil when it doesn't say, or couldn't
    /// be read) and whether it's an email. Where the cursor is, for smart formatting: at a line's start (a list there
    /// needs no line break first) and at the box's start, only white space before it (where an email may begin).
    var targetMultiLine: Bool?
    var targetEmail = false

    /// Voice typing's box is in a chat app (casual style) or a developer app (`CodeCasing`). In casual style a phrase's
    /// full stop is typed only when another phrase follows it (`periodPending`), so a sent message ends without one.
    var targetChat = false
    var targetCode = false
    var periodPending = false

    /// The end of the phrase whose full stop is held (as `typedTail`): the full stop is typed only while the box still
    /// ends this way.
    var heldTail: [UInt16]?

    /// The dictation key's last chat message, typed without its full stop, and its window: a dictation that follows it
    /// there types the full stop first (`resumesChatMessage`).
    var heldFullStop: (window: Int, typed: String)?
    var atLineStart = true
    var atBoxStart = true

    /// Where typing was before each of `segments`, for "scratch that" to put back.
    var placesBefore: [TypingPlace] = []

    /// `needsLeadingSpace` and `endsSentence` were worked out for where the cursor is; false once something else moved
    /// it (keys, push-to-talk, the brain), when "scratch that" back to there decides the space as Windows does.
    var placeKnown = true
    var awakeSince = Date.distantPast
    var pendingUnrecognized: (phrase: String, at: Date)?

    // Navigation: numbered choices, a click waiting for "yes", the current place.
    var choices: [Choice] = []
    var choicesAt = Date.distantPast
    var pendingClick: (element: UiElement, window: WindowInfo, at: Date)?

    // The AI brain.
    var brainPending: BrainPending?
    var brainRequest: String?
    var currentSpoken: String?
    /// A request said to the live avatar is running (`runAvatarRequest`): the avatar says what's reported.
    var avatarRequestRunning = false
    var currentHasChainedStartTyping = false
    let brainActivity = BrainActivity()

    /// Following the keyboard focus after keys moved it, to fly the pointer there (`followFocus`).
    var focusFollow: Task<Void, Never>?

    /// Counts follows of the focus and what ends them: a follow sends its cue only while it's the latest.
    let focusGeneration = FocusGeneration()

    /// An explicit wake without a command: the next utterance is addressed to Jarvis.
    var brainAddressed = false

    /// When the last command succeeded in command mode, so a quick follow-up within `brainFollowUpTimeout` still
    /// reaches the AI brain without repeating the wake word.
    var lastCommandAt: Date?

    /// The board's latest capture as it was when something else was last said or dictated: "undo that" and "no, 6 pm"
    /// are then about that something else, so they no longer reach it.
    var staleCapture: String?

    public var isAwaitingAnswer: Bool { brainPending != nil || pendingClick != nil || !choices.isEmpty }

    /// The public call running now, to catch one that overlaps it (the class's contract).
    let calls = CallGuard()

    /// What a call that overlaps another does besides the log line: fails an assertion (debug builds only). Tests
    /// replace it to watch.
    var overlapped: (String) -> Void = { assertionFailure("InteractionController.\($0) overlapped another call.") }

    public init(
        _ desktop: JarvisDesktop,
        _ apps: AppCatalog,
        _ parser: CommandParser,
        options: ControllerOptions = ControllerOptions(),
        formatter: DictationFormatter = DictationFormatter(),
        memory: PhraseMemory? = nil
    ) {
        self.desktop = desktop
        self.apps = apps
        self.parser = parser
        self.options = options
        self.formatter = formatter
        self.memory = memory
    }

    public var onStatus: ((AssistantStatus) -> Void)?

    /// A dictation the dictation key typed, with the name of its app and its window, or that found no window to go in
    /// ("" and nil): History keeps it, unless the window may be private. Never a dictation a password box refused, nor
    /// "paste last" typing one again.
    public var onDictated: ((_ text: String, _ app: String, _ window: WindowInfo?) -> Void)?

    /// A voice command asked to stop listening: the host turns the microphone off.
    public var onPauseRequested: (() -> Void)?

    /// Something was learned (a rephrasing or an app's use): the host saves the memory.
    public var onMemoryChanged: (() -> Void)?

    /// Content-free diagnostics (command kinds and outcomes, never transcripts) for the log.
    public var onTrace: ((String) -> Void)?

    /// The idea board voice commands add to; nil turns them off.
    public var board: Board?

    /// "show my ideas": the host opens the board (on that list, or the whole board for nil).
    public var onShowBoardRequested: ((BoardList?) -> Void)?

    /// "What's on today": the daily brief to say. Nil: the board's own template (`BoardBrief`), when it's the store.
    public var dailyBrief: (() -> String?)?

    /// Something to say aloud (the daily brief), not while a live avatar request runs: the avatar says it itself.
    public var onSpeak: ((String) -> Void)?

    /// "Weekly review": the host opens the weekly review on the board.
    public var onWeeklyReviewRequested: (() -> Void)?

    /// Numbers to draw on screen (nil hides them).
    public var onChoicesChanged: (([ChoiceBadge]?) -> Void)?

    /// Briefly outline what was just clicked, selected or focused.
    public var onHighlight: ((ScreenRect) -> Void)?

    /// Unlike a highlight, this is emitted only after the desktop successfully clicks a control.
    public var onClicked: ((ScreenRect) -> Void)?

    /// An accepted wake phrase or the explicit wake button, never just microphone activity.
    public var onWake: (() -> Void)?

    /// A control Jarvis is about to act on (a click, a press, focusing a box to type, a menu item, a link, a tab), or
    /// only points at ("show me …", a click waiting for "yes"): the host flies its pointer there. For an action it comes
    /// `ControllerOptions.pointerLead` before the action, so the pointer lands as the action happens. After keys that
    /// move the focus ("go to the address bar", "new tab") it comes once the focus has moved, within a quarter of a
    /// second: then from another task, possibly after the call has ended (`followFocus`), so the keys never wait.
    public var onPointer: ((PointerCue) -> Void)?

    /// A task with several steps (the AI brain's plan, chained commands): its steps as they're planned and run, then
    /// once more when it ends (`StepChecklist.finished`).
    public var onSteps: ((StepChecklist) -> Void)?

    /// The on-device model for requests the fixed commands don't cover; nil keeps the fixed commands only.
    public var brain: BrainModel?

    public internal(set) var mode: InteractionMode = .paused

    /// Dictated text that couldn't be typed (focus moved, the field couldn't be checked). Kept only in memory.
    public internal(set) var untypedText: String?

    /// The last text typed by dictation, for "paste last transcript". Kept only in memory.
    public internal(set) var lastTranscript: String?

    /// Words added since the start ("Add" on a correction, `learnWord`), spelled as the word list's are.
    public private(set) var learnedWords: [String] = []

    /// The last dictation the dictation key typed, where the text before it was known, for `correctedWord`.
    var lastDictation: (typed: String, before: String, window: Int, at: Date)?

    /// The window dictation types into.
    public internal(set) var target: WindowInfo?

    /// How the last `handleTranscript` or `handleHeldCommand` went, for the host's timing line: a fixed command, the AI
    /// brain's plan (and how long it took), or nothing.
    public internal(set) var lastTiming = CommandTiming(outcome: .nothing)

    /// Where the assistant last acted, e.g. "Google Chrome › YouTube › Search".
    public internal(set) var place: String?

    /// The platform's keys for the shortcuts the controller presses itself (select all, delete a word, back…).
    var keys: ShortcutKeys { parser.keys }

    private var idleMode: String {
        options.wakeWordEnabled ? "Say “\(options.wakeWordLabel)” to give a command." : "Listening for a command."
    }

    /// Starts a public call: false when another is still running, which the class's contract rules out. Then the
    /// call is logged, does nothing and says so (debug builds stop at `overlapped`'s assertion first).
    func beginCall(_ name: String) -> Bool {
        if calls.enter() {
            return true
        }

        trace("\(name) overlapped another call: ignored")
        overlapped(name)
        return false
    }

    /// Starts or stops listening. False if another call was still running, so nothing changed: the host calls it again
    /// once that call has ended.
    @discardableResult
    public func setListening(_ listening: Bool) -> Bool {
        guard beginCall("setListening") else { return false }
        defer { calls.leave() }
        if listening {
            if mode == .paused {
                mode = options.wakeWordEnabled ? .standby : .command
                report(.info, idleMode)
            }

            return true
        }

        if mode != .paused {
            mode = .paused
            brainAddressed = false
            lastCommandAt = nil
            report(.info, "Paused. Microphone is off.")
        }

        return true
    }

    /// Forgets `untypedText`. False if another call was still running, so the text is still there: the host calls it
    /// again once that call has ended.
    @discardableResult
    public func clearUntypedText() -> Bool {
        guard beginCall("clearUntypedText") else { return false }
        defer { calls.leave() }
        untypedText = nil
        return true
    }

    /// The wake button addresses the next request just like the wake phrase alone, without inventing a transcript.
    public func wakeFromStandby() {
        guard beginCall("wakeFromStandby") else { return }
        defer { calls.leave() }
        guard mode == .standby else { return }
        clearPending()
        onWake?()
        listenForRequest(heard: nil)
    }

    private func listenForRequest(heard: String?) {
        awake()
        brainAddressed = true
        if brainTakes {
            brain?.prepare()
        }

        trace(heard == nil ? "wake: button" : "wake")
        report(.info, "Yes? Say a command.", heard)
    }

    /// Call periodically: returns to standby when the wake word's command window has expired. False if another call
    /// was still running; the next tick does the work.
    @discardableResult
    public func tick() -> Bool {
        guard beginCall("tick") else { return false }
        defer { calls.leave() }
        expirePending()
        if expireAwake() {
            report(.info, idleMode)
        }

        return true
    }

    /// Handles one utterance. `followsForcedCut`: the audio continues a sentence cut at the length cap, so it is typed
    /// (or ignored) but never run as a command. `dictationTranscript`: while typing, the text to type from a second
    /// model (Hindi and English, say); the command check still uses `transcript`, and it's called only when the
    /// utterance is to be typed. `brainChangesWhenSpoken`: `brainChanges` when the speech started; if the AI brain
    /// started or stopped since, the speech is ignored (it was said before the brain's question or result was shown).
    /// Throws `ControllerBusy` if another call was still running: the speech was dropped.
    /// `unscored`: the transcript comes from a model without token probabilities (Parakeet), so `confidence` means
    /// nothing: the confidence gate is skipped, and instead a request reaches the AI brain only when it's plainly
    /// addressed to Jarvis (the wake word in the same breath, or "Hey Jarvis" alone just before), never from the
    /// follow-up window or because no wake word is needed. Fixed commands still have to match the command grammar, and
    /// one that can't be taken back (`CommandKind.isIrreversible`: send, delete, clear, close, "yes"…) runs only once
    /// `recheck` (the same audio heard again with Whisper) gives the same command with enough confidence; without
    /// `recheck` it's ignored.
    public func handleTranscript(
        _ transcript: String,
        _ confidence: Float,
        followsForcedCut: Bool = false,
        dictationTranscript: (() async throws -> String)? = nil,
        brainChangesWhenSpoken: Int? = nil,
        unscored: Bool = false,
        recheck: (() async throws -> (text: String, confidence: Float))? = nil
    ) async throws {
        guard beginCall("handleTranscript") else { throw ControllerBusy(call: "handleTranscript") }
        defer { calls.leave() }
        lastTiming = CommandTiming(outcome: .nothing)
        if mode == .paused {
            return
        }

        try await handleUtterance(
            transcript, confidence, followsForcedCut: followsForcedCut, dictationTranscript: dictationTranscript,
            brainChangesWhenSpoken: brainChangesWhenSpoken, unscored: unscored, held: false, recheck: recheck)
    }

    // MARK: Hold-to-talk

    /// The hold-to-talk key is held: Jarvis listens for one command, without the wake word. Out of standby or pause it
    /// listens for a command (the pill shows it); while typing, the command is read as if said after "Hey Jarvis".
    /// The AI brain starts loading if it's asleep. Returns the mode before, for `handleHeldCommand` or
    /// `cancelHeldCommand`; nil if another call was still running (nothing changed).
    public func beginHeldCommand() -> InteractionMode? {
        guard beginCall("beginHeldCommand") else { return nil }
        defer { calls.leave() }
        let before = mode
        if mode == .standby || mode == .paused {
            awake()
        } else if mode == .command {
            awakeSince = options.clock()
        }

        if brainTakes {
            brain?.prepare()
        }

        onWake?()
        trace("wake: hold-to-talk key")
        return before
    }

    /// The hold-to-talk key was let go (or Esc pressed) without a command: back to the mode `before`, paused or
    /// standby, so nothing overheard runs as a command without the wake word. False if another call was still running.
    @discardableResult
    public func cancelHeldCommand(_ before: InteractionMode) -> Bool {
        guard beginCall("cancelHeldCommand") else { return false }
        defer { calls.leave() }
        restoreAfterHeld(before)
        return true
    }

    /// What was said while the hold-to-talk key was held, run as a command addressed to Jarvis whatever the mode: a
    /// fixed command, or a request for the AI brain. The key press is the consent, so there's no wake word, and an
    /// `unscored` transcript (Parakeet) isn't held to the confidence gate. `before` is what `beginHeldCommand`
    /// returned: after the command, listening that was paused is paused again, and out of standby it's back to standby
    /// (one hold, one command: nothing overheard afterwards runs without the wake word); the result stays in the pill.
    /// A command that starts typing keeps typing out of standby. Throws `ControllerBusy` if another call was
    /// still running.
    public func handleHeldCommand(
        _ transcript: String, _ confidence: Float, unscored: Bool = false, before: InteractionMode
    ) async throws {
        guard beginCall("handleHeldCommand") else { throw ControllerBusy(call: "handleHeldCommand") }
        defer { calls.leave() }
        lastTiming = CommandTiming(outcome: .nothing)
        defer { restoreAfterHeld(before) }
        if mode == .paused {
            // Paused since the key went down (the microphone was turned off): nothing to run.
            return
        }

        try await handleUtterance(
            transcript, unscored ? 1 : confidence, followsForcedCut: false, dictationTranscript: nil,
            brainChangesWhenSpoken: nil, unscored: unscored, held: true, recheck: nil)
    }

    /// `parsed`'s commands as Whisper hears the same audio (`recheck`), when it's sure (`minCommandConfidence`) and hears
    /// the same commands (kinds, and the keys, words or item they name, case aside); nil otherwise.
    private func recheckCommand(
        _ parsed: ParsedUtterance, _ recheck: (() async throws -> (text: String, confidence: Float))?
    ) async throws -> ParsedUtterance? {
        guard let recheck else { return nil }
        let second = try await recheck()
        guard second.confidence >= options.minCommandConfidence else { return nil }
        let again = parser.parse(second.text, mode)
        func same(_ a: VoiceCommand, _ b: VoiceCommand) -> Bool {
            func fold(_ text: String?) -> String { TranscriptText.normalize(text ?? "") }
            return a.kind == b.kind && fold(a.argument) == fold(b.argument) && fold(a.target?.name) == fold(b.target?.name)
        }

        guard again.commands.count == parsed.commands.count,
              zip(again.commands, parsed.commands).allSatisfy({ same($0, $1) })
        else { return nil }
        return again
    }

    /// Listening that was paused when the hold-to-talk key went down is paused again, whatever the command did (the
    /// microphone is off). Out of standby it's standby again unless the command started typing: one hold, one command.
    /// A question the command asked is answered by holding the key again (or with the wake word).
    private func restoreAfterHeld(_ before: InteractionMode) {
        let back: Bool
        switch before {
        case .paused:
            back = mode != .paused
        case .standby:
            back = mode == .command
        case .command, .dictation:
            back = false
        }

        if back {
            mode = before
            brainAddressed = false
            lastCommandAt = nil
        }
    }

    private func handleUtterance(
        _ transcript: String,
        _ confidence: Float,
        followsForcedCut: Bool,
        dictationTranscript: (() async throws -> String)?,
        brainChangesWhenSpoken: Int?,
        unscored: Bool,
        held: Bool,
        recheck: (() async throws -> (text: String, confidence: Float))?
    ) async throws {
        if let spoken = brainChangesWhenSpoken, spoken != brainChanges {
            trace("speech from while the AI brain was busy: ignored")
            return
        }

        _ = expireAwake()
        var heard = TranscriptText.clean(transcript)
        if followsForcedCut && mode == .dictation {
            // The tail of a sentence cut at the length cap: type it, never treat it as "send" or "stop typing".
            if let dictationTranscript {
                heard = TranscriptText.clean(try await dictationTranscript())
            }

            if !heard.isEmpty {
                _ = try typeDictated(heard, heard)
            }

            return
        }

        var parsed = parser.parse(transcript, mode, addressed: held)
        if let dictationTranscript, mode == .dictation, parsed.isEmpty || parsed.dictationText != nil {
            // Not a command: what the English model heard may be empty or garbled (Hindi), so the second model's text.
            let text = TranscriptText.clean(try await dictationTranscript())
            if !text.isEmpty {
                _ = try typeDictated(text, text)
            }

            return
        }

        let answer = parsed.commands.count == 1 ? parsed.commands[0].kind : nil
        let answers = answer == .confirm || answer == .cancel
        if pendingClick != nil && !answers {
            // A destructive click waits only for the very next utterance to be "yes" (or "no"); anything else drops it.
            pendingClick = nil
        }

        if brainPending != nil && !answers {
            brainPending = nil
            lastCommandAt = nil
            trace("brain: waiting step dropped")
        }

        // The AI brain acts on speech addressed to Jarvis: said with the wake word, right after "Hey Jarvis" on its
        // own, within the short follow-up window right after a command, or when commands need no wake word. Later
        // conversation in the 30 s awake window is never planned.
        let inFollowUp = mode == .command && options.brainFollowUpTimeout > 0
            && lastCommandAt.map { options.clock().timeIntervalSince($0) <= options.brainFollowUpTimeout } == true
        let explicitly = held || parsed.wokeUp || brainAddressed
        let addressed = explicitly || (!unscored && (inFollowUp || !options.wakeWordEnabled))
        brainAddressed = false

        if parsed.isEmpty {
            if mode == .standby && isCommandWithoutWakeWord(transcript) {
                // A real command without the wake word: say why nothing happened instead of staying silent.
                trace("standby: command without wake word")
                report(.info, "Say “\(options.wakeWordLabel)” first, then the command.", heard)
            }

            return
        }

        let unclear = !unscored && confidence < options.minCommandConfidence
        if (!parsed.commands.isEmpty || parsed.isWakeOnly) && unclear {
            trace("low confidence command ignored")
            report(.warning, "Not sure I heard that right — ignored.", heard)
            return
        }

        if unscored && !held && parsed.commands.contains(where: { $0.kind.isIrreversible }) {
            // Heard without a confidence and not said with the key held: Whisper must hear the same command, surely.
            guard let checked = try await recheckCommand(parsed, recheck) else {
                trace("unscored command not confirmed by the recheck: ignored")
                report(.warning, "Not sure I heard that right — ignored.", heard)
                return
            }

            parsed = checked
        }

        if parsed.wokeUp && mode != .dictation && !unclear {
            onWake?()
        }

        if parsed.isWakeOnly {
            if mode != .dictation {
                listenForRequest(heard: heard)
            }

            return
        }

        // While typing, only after the wake word: there "undo that" and "no, 6 pm" are the user's own text.
        if mode != .dictation || parsed.wokeUp || held, try followUpCapture(transcript, heard) {
            return
        }

        noteSomethingElse()

        if let unrecognized = parsed.unrecognized {
            if mode == .standby {
                awake()
            }

            if brainTakes && addressed {
                if unclear {
                    // Unclear speech is never planned and acted on.
                    trace("low confidence request ignored")
                    report(.warning, "Not sure I heard that right — ignored.", heard)
                    return
                }

                // Not a fixed command: the AI brain plans it from what's on screen.
                let outcome = try await askBrain(parsed.spoken ?? unrecognized, heard)
                if outcome == nil {
                    // No plan: a rephrasing that works can still be learned.
                    pendingUnrecognized = (unrecognized, options.clock())
                    lastCommandAt = nil
                } else if outcome == true && !isAwaitingAnswer && mode == .command {
                    lastCommandAt = options.clock()
                } else {
                    lastCommandAt = nil
                }

                if mode == .command {
                    awakeSince = options.clock()
                }

                return
            }

            lastCommandAt = nil
            pendingUnrecognized = (unrecognized, options.clock())
            trace("unrecognized command")
            let message = brain?.availability == .notInstalled
                ? "Not a command I know. Say it another way, or get the AI brain in Settings to ask for anything."
                : brainTakes
                    ? "Not a command I know. Start with “\(options.wakeWordLabel)” to ask the AI brain, or say it "
                        + "another way."
                    : "Not a command I know. Say it another way and I'll remember."
            report(.warning, message, heard)
            return
        }

        if let dictation = parsed.dictationText {
            _ = try typeDictated(dictation, heard)
            return
        }

        if mode == .standby {
            awake()
        }

        if parsed.leavesTyping && mode == .dictation {
            // "Hey Jarvis, next tab" while typing: stop typing first, so dictation never lands in the new place.
            awake()
        }

        var allSucceeded = true

        // A single command that finds nothing ("open the MrBeast video on YouTube" read as an app name) goes to the
        // brain.
        brainRequest = parsed.commands.count == 1 && addressed ? parsed.spoken : nil
        currentSpoken = parsed.fromLearnedPhrase ? nil : parsed.spoken
        currentHasChainedStartTyping = parsed.commands.count == 2 && parsed.commands[1].kind == .startTyping
        let chain = chainSteps(parsed.commands)
        do {
            defer { chain?.end() }
            for (index, command) in parsed.commands.enumerated() {
                try Task.checkCancellation()
                if ![.choose, .confirm, .cancel, .hideNumbers].contains(command.kind) {
                    // Any other command makes numbered choices and pending confirmations stale.
                    clearPending()
                }

                chain?.running(index)
                let ok = try await execute(command, heard)
                if lastTiming.outcome == .nothing {
                    lastTiming = CommandTiming(outcome: .command)
                }

                chain?.ran(index, ok: ok, waiting: isAwaitingAnswer)
                let learned = parsed.fromLearnedPhrase ? " (learned phrase)" : ""
                trace("command \(Self.name(of: command.kind)) \(ok ? "ok" : "failed")\(learned)")
                if !ok {
                    allSucceeded = false
                    break
                }
            }
        } catch {
            // Cancelled (Esc, pausing) or failed: nothing points after it.
            stopFollowingFocus()
            brainRequest = nil
            currentSpoken = nil
            currentHasChainedStartTyping = false
            throw error
        }

        brainRequest = nil
        currentSpoken = nil
        currentHasChainedStartTyping = false
        learnRephrasing(parsed, allSucceeded, heard)

        let cancelled = parsed.commands.contains { $0.kind == .cancel }
        if mode == .command {
            awakeSince = options.clock()
            lastCommandAt = allSucceeded && !cancelled && !isAwaitingAnswer ? awakeSince : nil
        } else {
            lastCommandAt = nil
        }
    }

    /// If the user just said something unrecognised and now rephrased it as a working command, remembers the first
    /// phrase as meaning the second (PhraseMemory only takes pairs sharing a meaningful word).
    private func learnRephrasing(_ parsed: ParsedUtterance, _ succeeded: Bool, _ heard: String) {
        let waiting = pendingUnrecognized
        pendingUnrecognized = nil
        guard let memory, succeeded, let command = parsed.commandText, let pending = waiting,
              options.clock().timeIntervalSince(pending.at) <= options.learnWindow
        else { return }

        if memory.learn(pending.phrase, command) {
            trace("learned a rephrasing")
            onMemoryChanged?()
            report(.info, "Got it — next time “\(pending.phrase)” will do that too.", heard)
        }
    }

    /// Push-to-talk dictation: formats the transcript and types it wherever the cursor is. The user's own key press is
    /// the consent, so only password and administrator windows are refused. Throws `ControllerBusy` if another call
    /// was still running: nothing was typed, and the host keeps the text.
    public func insertDictation(_ transcript: String) throws {
        guard beginCall("insertDictation") else { throw ControllerBusy(call: "insertDictation") }
        defer { calls.leave() }

        noteSomethingElse()

        // Dictation that names a list ("add to my ideas …") is filed on the board instead of typed.
        let cleaned = TranscriptText.clean(transcript)
        if board != nil,
           let intent = BoardGrammar.parse(
               cleaned, now: boardNow(), explicitOnly: true, timeZone: parser.boardTimeZone),
           intent.action == .add {
            _ = try executeBoard(intent, cleaned, source: .dictation)
            return
        }

        let box = desktop.dictationTarget()
        var target = box
        let resumes = resumesChatMessage(box)
        if resumes, let before = box?.textBefore {
            // The message before ends a sentence after all: this dictation starts the next.
            target?.textBefore = before + "."
        }

        let formatted = formatDictation(transcript, target)
        if formatted.isEmpty {
            report(.info, "I didn't catch anything to type.")
            return
        }

        // Only in a box whose text can be read: the next dictation must see that the message is still there.
        var laidOut = layOutDictation(formatted, target)
        var holds = false
        if options.casualChat && target?.chat == true && target?.search != true && box?.textBefore != nil,
           let casual = ChatStyle.withoutFinalFullStop(laidOut) {
            laidOut = casual
            holds = true
        }

        try insertIntoFocused(
            formatted, cleaned, fileIfNoTextBox: true, laidOut: laidOut, textBefore: box?.textBefore,
            resumesFullStop: resumes, holdsFullStop: holds, records: true)
    }

    /// A dictation for the first-run guide's practice box: the text the dictation key would type into a box like
    /// `target` (formatted, laid out and spaced from the text before its cursor), without typing it, filing it on the
    /// board or keeping it (History, paste last, corrections). Throws `ControllerBusy` as `insertDictation` does.
    public func practiceDictation(_ transcript: String, into target: DictationTarget) throws -> String {
        guard beginCall("practiceDictation") else { throw ControllerBusy(call: "practiceDictation") }
        defer { calls.leave() }
        let formatted = formatDictation(transcript, target)
        guard !formatted.isEmpty else { return "" }
        return Insertion.withSpacing(
            Insertion.normalizeLineEnds(target.textBefore), layOutDictation(formatted, target))
    }

    /// The box still ends with the dictation key's last chat message in the same window, typed without its full stop:
    /// the dictation that follows it there types that full stop first.
    func resumesChatMessage(_ box: DictationTarget?) -> Bool {
        guard options.casualChat, box?.chat == true, let held = heldFullStop,
              desktop.foregroundWindow()?.handle == held.window,
              let before = Insertion.normalizeLineEnds(box?.textBefore) else { return false }
        let typed = DotNet.trimEnd(Insertion.normalizeLineEnds(held.typed) ?? held.typed)
        return !typed.isEmpty && DotNet.endsWith(before, typed)
    }

    // MARK: Smart formatting (ThumbFree's text pipeline: thumbfree-mac `LiveTyping.shape`, PLAN.md 3.2–3.3)

    /// The word list's spellings ("git hub" → "GitHub"), then the formatter: continuing the sentence before the cursor,
    /// with no full stop in a search box.
    func formatDictation(_ said: String, _ target: DictationTarget?) -> String {
        let before = Insertion.normalizeLineEnds(target?.textBefore)
        let formatted = formatter.format(
            spell(said), continuesSentence: Insertion.continuesSentence(before), searchField: target?.search ?? false)
        return target?.code == true ? CodeCasing.apply(formatted) : formatted
    }

    /// Near misses of the listed words written the way they're listed (ThumbFree's `Vocabulary.correct`, on the
    /// cleaned phrase).
    func spell(_ said: String) -> String {
        let words = options.vocabulary + learnedWords
        return words.isEmpty ? said : Vocabulary.correct(TranscriptText.clean(said), words)
    }

    /// A word of the last dictation the dictation key typed that has since been written another way in its box (a
    /// spelling fixed by hand: `Corrections.find`), while the same window is in front, within 5 minutes; each such
    /// dictation gives one at most. Nil when there's none, or the box can't be read.
    public func correctedWord() -> (from: String, to: String)? {
        guard beginCall("correctedWord") else { return nil }
        defer { calls.leave() }
        guard let last = lastDictation else { return nil }
        if options.clock().timeIntervalSince(last.at) > 300 {
            lastDictation = nil
            return nil
        }

        guard desktop.foregroundWindow()?.handle == last.window, let now = desktop.dictationTarget()?.textBefore,
              let found = Corrections.find(typed: last.typed, before: last.before, now: now) else { return nil }
        lastDictation = nil
        return found
    }

    /// Spells `word` as written from now on, as a word of "Words I use often" (the app adds it to the list too).
    public func learnWord(_ word: String) {
        let known = (options.vocabulary + learnedWords).contains { DotNet.equalsOrdinalIgnoreCase($0, word) }
        if !known {
            learnedWords.append(word)
        }
    }

    /// After the formatter, as ThumbFree lays dictation out. With smart formatting (never in a search box) a corrected
    /// time or day keeps only the correction, and in a box that takes line breaks (or doesn't say) an email gets its
    /// greeting and sign-off on lines of their own and a spoken list becomes a list, which starts a line unless the
    /// cursor is at the start of one. A box that takes no line breaks gets spaces for them, smart formatting or not.
    func layOutDictation(_ formatted: String, _ target: DictationTarget?) -> String {
        let field = Self.field(target)
        var text = formatted
        if !text.isEmpty && options.smartFormatting && !field.search {
            let before = Insertion.normalizeLineEnds(target?.textBefore)
            let atStart = before != nil && DotNet.isNullOrWhiteSpace(before)
            let corrected = SelfCorrection.apply(text)
            let laid = field.multiLine
                ? DictationLayout.apply(text, LayoutContext(multiLine: true, atStart: atStart, email: field.email))
                : corrected
            let midLine = before.flatMap { $0.unicodeScalars.last }.map { $0 != "\n" } ?? false
            text = !DotNet.ordinalEquals(laid, corrected) && !atStart && midLine ? "\n" + laid : laid
        }

        return Insertion.forField(text, field)
    }

    /// ThumbFree's `FieldInfo` for the box: one that doesn't say whether it takes line breaks is taken to, as on
    /// Windows ("new line" presses the app's new-line keys); a search box takes none.
    static func field(_ target: DictationTarget?) -> FieldInfo {
        let search = target?.search ?? false
        return FieldInfo(
            search: search, multiLine: search ? false : (target?.multiLine ?? true),
            email: !search && target?.email == true)
    }

    /// `layOutDictation` for one voice-typed phrase, with where the cursor is as typing keeps track of it
    /// (`atBoxStart`, `atLineStart`): the box's text isn't read again between phrases. Line breaks become spaces only
    /// in a box read as taking none; one that couldn't be read types them, as before.
    func layOutTyped(_ formatted: String) -> String {
        let singleLine = targetMultiLine == false
        var text = formatted
        if options.smartFormatting && !searchField {
            let corrected = SelfCorrection.apply(formatted)
            let laid = singleLine
                ? corrected
                : DictationLayout.apply(
                    formatted, LayoutContext(multiLine: true, atStart: atBoxStart, email: targetEmail))
            text = !DotNet.ordinalEquals(laid, corrected) && !atBoxStart && !atLineStart ? "\n" + laid : laid
        }

        return singleLine ? Insertion.forField(text, FieldInfo(multiLine: false)) : text
    }

    /// Where the cursor is, from the text before it. Where that isn't known, as ThumbFree takes it: not at the box's
    /// start (no email layout) and not in the middle of a line (no line break before a list).
    func noteCursor(_ textBefore: String?) {
        guard let before = Insertion.normalizeLineEnds(textBefore) else {
            atLineStart = true
            atBoxStart = false
            return
        }

        atLineStart = DotNet.trimEnd(before, [" ", "\t"]).unicodeScalars.last.map { $0 == "\n" } ?? true
        atBoxStart = DotNet.isNullOrWhiteSpace(before)
    }

    /// After `text` is typed at the cursor.
    func noteTyped(_ text: String) {
        if let last = DotNet.trimEnd(text, [" ", "\t"]).unicodeScalars.last {
            atLineStart = last == "\n"
        }

        atBoxStart = atBoxStart && DotNet.isNullOrWhiteSpace(text)
    }

    /// What typing knows of the place it types at: whether a space must come first, whether a sentence ended there,
    /// `atLineStart`, `atBoxStart`, and whether the first two were worked out for it (`placeKnown`).
    struct TypingPlace {
        var needsLeadingSpace: Bool
        var endsSentence: Bool
        var atLineStart: Bool
        var atBoxStart: Bool
        var known: Bool
        var periodPending = false
        var heldTail: [UInt16]?
    }

    var typingPlace: TypingPlace {
        get {
            TypingPlace(
                needsLeadingSpace: needsLeadingSpace, endsSentence: endsSentence, atLineStart: atLineStart,
                atBoxStart: atBoxStart, known: placeKnown, periodPending: periodPending, heldTail: heldTail)
        }
        set {
            needsLeadingSpace = newValue.needsLeadingSpace
            endsSentence = newValue.endsSentence
            atLineStart = newValue.atLineStart
            atBoxStart = newValue.atBoxStart
            placeKnown = newValue.known
            periodPending = newValue.periodPending
            heldTail = newValue.heldTail
        }
    }

    /// A phrase or line breaks `length` long were typed at `place`: "scratch that" takes them back, and typing back
    /// there.
    func noteSegment(_ length: Int, at place: TypingPlace) {
        segments.append(length)
        placesBefore.append(place)
    }

    /// Earlier phrases can no longer be taken back by length, and the cursor is where `textBefore` says, or where it
    /// isn't known (`noteCursor`, and not `placeKnown`).
    func forgetPhrases(textBefore: String? = nil) {
        segments.removeAll()
        placesBefore.removeAll()
        noteCursor(textBefore)
        placeKnown = textBefore != nil
        periodPending = false
        heldTail = nil
    }

    /// Types the last dictated text again into the focused field. Throws `ControllerBusy` if another call was still
    /// running: nothing was typed.
    public func repeatLastTranscript() throws {
        guard beginCall("repeatLastTranscript") else { throw ControllerBusy(call: "repeatLastTranscript") }
        defer { calls.leave() }
        guard let last = lastTranscript, !last.isEmpty else {
            report(.info, "There's no previous dictation yet.")
            return
        }

        // Laid out already: only the box's rules apply again (no line breaks where it takes none).
        let target = desktop.dictationTarget()
        try insertIntoFocused(
            last, nil, laidOut: Insertion.forField(last, Self.field(target)), textBefore: target?.textBefore)
    }

    func execute(_ command: VoiceCommand, _ heard: String) async throws -> Bool {
        if mode == .dictation && [.openApp, .switchToApp, .selectTab, .click, .showNumbers].contains(command.kind) {
            // "Hey Jarvis, go to the first tab" while typing: stop typing first so nothing lands in the new place.
            awake()
        }

        if movesAway(command) {
            // The page or app under the typing target may change: "send" must not press Enter in the new place.
            unbind()
        }

        let argument = command.argument ?? ""
        switch command.kind {
        case .openApp:
            return try await navigate(argument, newWindow: true, heard)
        case .switchToApp:
            return try await navigate(argument, newWindow: false, heard)
        case .openInNewTab, .openInNewWindow:
            return try await openInNewPlace(
                argument, window: command.kind == .openInNewWindow, browser: command.browser, heard)
        case .startTyping:
            return try await startTyping(heard)
        case .focusSearch:
            return try await focusSearch(heard, addressBar: false)
        case .focusAddressBar:
            return try await focusSearch(heard, addressBar: true)
        case .searchFor:
            guard try await focusSearch(heard, addressBar: false), try typeDictated(argument, heard) else {
                return false
            }

            return try send(heard, "Searching.")
        case .pressKeys:
            return try pressChord(argument, heard)
        case .send:
            return try send(heard, "Sent.")
        case .scratchThat:
            guard ensureTargetFocused(heard, nil) else { return false }
            guard let last = segments.popLast() else {
                report(.warning, "Nothing to undo.", heard)
                return false
            }

            let place = placesBefore.popLast()
            try desktop.backspace(last)
            typedTail = nil
            if let place, place.known {
                typingPlace = place
            } else {
                // Something else had moved the cursor before the phrase: the space as Windows decides it.
                needsLeadingSpace = !segments.isEmpty || boxHadText
                atLineStart = place?.atLineStart ?? true
                atBoxStart = place?.atBoxStart ?? false
                periodPending = place?.periodPending ?? false
                heldTail = place?.heldTail
                placeKnown = false
            }
            report(.success, "Removed the last phrase.", heard)
            return true
        case .clearBox:
            guard ensureTargetFocused(heard, nil) else { return false }
            try desktop.pressKeys(keys.selectAll)
            try desktop.backspace(1)
            forgetPhrases(textBefore: "")
            typedTail = nil
            boxHadText = false
            needsLeadingSpace = false
            endsSentence = true
            report(.success, "Cleared.", heard)
            return true
        case .newLine, .newParagraph:
            guard ensureTargetFocused(heard, nil) else { return false }
            let lines = command.kind == .newLine ? 1 : 2

            // A typing, so it's refused where typing is (the Mac's secure input), unlike "press enter".
            try desktop.typeText(String(repeating: "\n", count: lines), newLineKeys: newLineKeys)
            noteSegment(lines, at: typingPlace)
            needsLeadingSpace = false
            endsSentence = true
            atLineStart = true
            placeKnown = true
            periodPending = false
            report(.success, lines == 1 ? "New line." : "New paragraph.", heard)
            return true
        case .stopTyping:
            if mode == .dictation {
                awake()
                report(.info, "Stopped typing. Nothing was sent.", heard)
            }

            return true
        case .pauseListening:
            mode = .paused
            report(.info, "Paused. Microphone is off.", heard)
            onPauseRequested?()
            return false
        case .selectTab:
            return try await selectTab(command.target ?? ElementTarget(name: argument), heard)
        case .click:
            return try await click(command.target ?? ElementTarget(name: argument), heard, minScore: NameMatcher.fuzzy)
        case .focusField:
            return try await focusField(command.target ?? ElementTarget(name: argument), heard)
        case .showNumbers:
            return try await showNumbers(heard)
        case .hideNumbers:
            clearPending()
            report(.info, "Numbers hidden.", heard)
            return true
        case .choose:
            return try await choose(NetText.parseInteger(command.argument ?? "0") ?? 0, heard)
        case .confirm:
            return try await confirmPending(heard)
        case .cancel:
            let hadPending = !choices.isEmpty || pendingClick != nil || brainPending != nil
            clearPending()
            report(.info, hadPending ? "Cancelled." : "Nothing to cancel.", heard)
            return hadPending
        case .deleteText, .replaceText:
            return try editText(command.edit ?? TextEdit(), heard)
        case .rewrite:
            return try await rewriteSelection(argument, heard)
        case .pointTo:
            return try await pointTo(
                command.target ?? ElementTarget(name: argument), question: argument, request: currentSpoken, heard)
        case .board:
            guard let intent = command.board else { return false }
            return try executeBoard(intent, heard)
        }
    }

    /// "delete the last 3 words", "delete the word very", "replace Monday with Tuesday" in the field being typed in
    /// (or, when not typing, the focused field). The text before the cursor decides exactly what to erase; without it,
    /// only "last N words" works (the platform's delete-a-word keys), the rest say why.
    private func editText(_ edit: TextEdit, _ heard: String) throws -> Bool {
        let typing = mode == .dictation
        if typing ? !ensureTargetFocused(heard, nil) : desktop.foregroundWindow() == nil {
            if !typing {
                report(.warning, "There's no window in front.", heard)
            }

            return false
        }

        // Outside typing, the focused field must be checked: keys sent to a file list or a page do other things.
        if !checkField(heard, nil, allowUnknown: typing) {
            return false
        }

        let caret = desktop.readTextBeforeCaret()
        if caret?.hasSelection == true {
            report(
                .warning,
                "Some text is selected. Click where you want to edit (or say “press right”), then say it again.",
                heard)
            return false
        }

        if caret?.editable == false {
            report(.warning, "That isn't a text box I can edit.", heard)
            return false
        }

        // When only the whole text is readable, trust "the cursor is at the end" only if it ends with what was just
        // typed.
        var readable: String?
        if let caret {
            if caret.caretKnown {
                readable = caret.before
            } else if typing, let tail = typedTail, !tail.isEmpty,
                      Array(DotNet.trimEnd(TextEditing.normalizeNewLines(caret.before)).utf16).suffix(tail.count)
                          .elementsEqual(tail) {
                readable = caret.before
            }
        }

        guard let before = readable else {
            if typing && edit.phrase == nil && edit.unit == .word {
                try desktop.pressKeysRepeated(keys.deleteWordBefore, edit.count)
                forgetTypedLengths()
                report(
                    .success, edit.count == 1 ? "Deleted the last word." : "Deleted the last \(edit.count) words.",
                    heard)
                return true
            }

            if typing && edit.phrase == nil && edit.unit == .character {
                try desktop.backspace(edit.count)
                forgetTypedLengths()
                report(
                    .success,
                    edit.count == 1 ? "Deleted the last character." : "Deleted the last \(edit.count) characters.",
                    heard)
                return true
            }

            report(
                .warning,
                "I can't read the text in this box, so I can't find that. Say “delete the last 3 words” or “press "
                    + "backspace”.",
                heard)
            return false
        }

        let planned: EditPlan?
        if let phrase = edit.phrase {
            planned = TextEditing.replaceLast(before, phrase, edit.replacement)
        } else {
            planned = TextEditing.deleteLast(before, edit.unit, edit.count)
        }

        guard let plan = planned else {
            report(
                .warning,
                edit.phrase.map { "I couldn't find “\(Self.short($0, 40))” before the cursor." }
                    ?? "There's nothing before the cursor to delete (or it's too far back).",
                heard)
            return false
        }

        if plan.keepAfter > 0 {
            try desktop.pressKeysRepeated("Left", plan.keepAfter)
        }

        // Select, then delete or type over the selection: the arrow keys move in the app's own units.
        try desktop.pressKeysRepeated("Shift+Left", plan.delete)
        if !plan.insert.isEmpty {
            try desktop.typeText(plan.insert)
        } else {
            try desktop.backspace(1)
        }

        if plan.keepAfter > 0 {
            try desktop.pressKeysRepeated("Right", plan.keepAfter)
        }

        forgetTypedLengths()
        let rest = plan.textAfterEdit
        typedTail = Self.tail(rest)
        boxHadText = !rest.isEmpty
        needsLeadingSpace = !rest.isEmpty && !Self.endsWithWhiteSpace(rest)
        let trimmed = DotNet.trimEnd(rest, [" "])
        endsSentence = trimmed.isEmpty || Self.endsWithAny(trimmed, ".!?\n:")
        forgetPhrases(textBefore: rest)
        report(.success, Self.describeEdit(edit), heard)
        return true
    }

    /// Lengths of earlier phrases no longer match the text, so "scratch that" can't undo by length any more.
    private func forgetTypedLengths() {
        forgetPhrases()
        typedTail = nil
    }

    /// The end of the text (its last 40 UTF-16 units), trimmed, to recognise "the cursor is still where I typed" later.
    static func tail(_ text: String) -> [UInt16]? {
        let trimmed = Array(DotNet.trimEnd(TextEditing.normalizeNewLines(text)).utf16)
        return trimmed.isEmpty ? nil : Array(trimmed.suffix(40))
    }

    func boardNow() -> Date { parser.boardClock() }

    /// In standby, whether a quick, rough transcript of the start of a phrase is worth transcribing in full: it may
    /// hold the wake word, or it is a command said without it (which gets a hint). Everything else (conversation,
    /// videos, meetings) is ignored after the quick pass, which keeps always-on listening cheap. `cutShort`: the quick
    /// pass saw only the start of the phrase, so a long command may not parse yet.
    public func worthTranscribingInStandby(_ rough: String, cutShort: Bool = false) -> Bool {
        !options.wakeWordEnabled || parser.mayContainWakeWord(rough) || isCommandWithoutWakeWord(rough)
            || (cutShort && CommandParser.mayStartCommand(rough))
    }

    // "yes", "no", "two" are everyday words: no hint for those.
    private func isCommandWithoutWakeWord(_ transcript: String) -> Bool {
        parser.parse(transcript, .command).commands.contains {
            ![.confirm, .cancel, .choose, .showNumbers, .hideNumbers, .rewrite].contains($0.kind)
        }
    }

    /// Why a dictation went on the idea board instead of into a box (the safety net), as its status line starts.
    enum Rescue {
        /// Nothing that takes text had the focus, or there was no window.
        case noTextBox

        /// It was typed, and the focused element's text, which can be read, didn't change.
        case didntGoIn

        /// Typing it failed, for this reason (a sentence).
        case typingFailed(String)

        /// Live typing stopped part way (this sentence says why); the rest was filed.
        case rest(String)

        var lead: String {
            switch self {
            case .noTextBox: return "No text box, so I saved it"
            case .didntGoIn: return "It didn't go into a text box, so I saved it"
            case .typingFailed: return "Couldn't type it, so I saved it"
            case .rest(let why): return DotNet.trimEnd(why) + " I saved the rest"
            }
        }

        /// After the status line: why typing failed.
        var after: String {
            if case .typingFailed(let reason) = self, !DotNet.isNullOrWhiteSpace(reason) {
                return " " + DotNet.trim(reason)
            }

            return ""
        }

        var traced: String {
            switch self {
            case .noTextBox: return "no text box"
            case .didntGoIn: return "didn't go in"
            case .typingFailed: return "typing failed"
            case .rest: return "rest of live typing"
            }
        }
    }

    /// The safety net: files a dictation that didn't go into a box on the idea board (`BoardGrammar.forDictation`: a
    /// "remind me" or a named list is honoured, anything else waits in the Inbox, with its words) and says so. It's
    /// kept for "paste last" too.
    func rescueDictation(_ text: String, _ heard: String?, _ why: Rescue) throws {
        guard let note = BoardGrammar.forDictation(text, now: boardNow(), timeZone: parser.boardTimeZone) else {
            report(.info, "I didn't catch anything to save.", heard)
            return
        }

        _ = try executeBoard(note, heard ?? text, rescued: why)
        lastTranscript = text
    }

    /// Adds to the idea board, opens it, or ticks an item off; says what happened. An add whose words named where it
    /// goes (`BoardIntent.triaged`: "add to my ideas …", "remind me … at 5") is filed there, already triaged; anything
    /// else ("note down …", dictation with no text box) goes to the Inbox. Either way the words heard are kept with it.
    /// `rescued`: dictation filed because it didn't go into a box (so `source` is dictation), and why.
    func executeBoard(
        _ intent: BoardIntent, _ heard: String, rescued: Rescue? = nil, source: BoardSource = .voice
    ) throws -> Bool {
        guard let board else {
            report(.warning, "The idea board isn't available.", heard)
            return false
        }

        switch intent.action {
        case .add:
            let list = intent.list ?? .ideas
            let inbox = !intent.triaged || intent.list == nil
            // "Remind me to file taxes today" at 3 pm: its default time has passed, so it goes on Today with no time
            // rather than popping up at once. A clock time said ("today at 9 am") is kept as said.
            let late = intent.due.map { $0 <= boardNow() && !BoardGrammar.hasClockTime(heard) } ?? false
            let capture = BoardCapture(
                stage: late ? .today : inbox ? .inbox : .anytime, source: rescued == nil ? source : .dictation,
                transcript: heard)
            let item = try board.capture(list, intent.text, due: late ? nil : intent.due, as: capture)
            let timed = item.due == nil ? "" : " with time"
            let filed = (inbox ? " to the inbox" : "") + (rescued.map { " (\($0.traced))" } ?? "")
            trace("board add \(list.rawValue)\(timed)\(filed)")
            let quoted = "“\(Self.short(item.text, 50))”."
            let lead = rescued?.lead
            var message: String
            if let due = item.due {
                let saved = lead.map { $0 + (inbox ? " to your Inbox" : "") + ". " } ?? ""
                message = saved + Self.readBack(due, boardNow(), parser.boardTimeZone) + ": " + quoted
            } else if late, let passed = intent.due {
                message = lead.map { $0 + ". " } ?? ""
                message += "Saved to Today with no time ("
                    + Self.invariantDate(passed, "h:mm a", parser.boardTimeZone) + " has passed): " + quoted
            } else if inbox {
                message = (lead.map { $0 + " to your Inbox: " } ?? "Saved to your Inbox: ") + quoted
            } else {
                message = (lead.map { $0 + ". " } ?? "") + "Added to \(Self.listName(list)): " + quoted
            }

            report(.success, message + (rescued?.after ?? ""), heard)
            return true
        case .show:
            onShowBoardRequested?(intent.list)
            report(.info, intent.list.map { "Opening \(Self.listName($0))." } ?? "Opening your idea board.", heard)
            return true
        case .complete:
            let done = try board.completeMatching(intent.text, list: intent.list)
            report(
                done == nil ? .warning : .success,
                done.map { "Done: “\(Self.short($0.text, 50))”." }
                    ?? "I couldn't find “\(Self.short(intent.text, 40))” on your board.",
                heard)
            return done != nil
        case .brief:
            let store = board as? BoardStore
            let template = store.map { BoardBrief($0.views()).text(timeZone: $0.timeZone) }
            guard let brief = dailyBrief?() ?? template else {
                report(.warning, "The daily brief isn't available.", heard)
                return false
            }

            trace("board brief")
            report(.success, brief, heard)
            if !avatarRequestRunning {
                onSpeak?(brief)
            }

            return true
        case .review:
            trace("board weekly review")
            onWeeklyReviewRequested?()
            report(.info, "Opening your weekly review.", heard)
            return true
        }
    }

    /// "Reminder set for Thu 4 Dec, 5:00 PM", with "(in 10 min)" when that's within the hour: the time in full, so
    /// a misheard day or hour shows at once (and "no, 6 pm" can correct it).
    public static func readBack(_ due: Date, _ now: Date, _ timeZone: TimeZone) -> String {
        let soon = due > now && due.timeIntervalSince(now) < 3600
        return "Reminder set for \(ReminderTime.describe(due, timeZone: timeZone))"
            + (soon ? " (\(describeDue(due, now, timeZone)))" : "")
    }

    /// Something other than a follow-up to a capture was said or dictated: the board's latest capture is no longer
    /// the last thing done, so "undo that" doesn't reach it any more.
    func noteSomethingElse() {
        staleCapture = board?.recentCapture(within: BoardStore.correctionWindow)?.item.id
    }

    /// "Undo that" within `BoardStore.undoWindow` of a capture removes it; "no, 6 pm", "make it Friday" within
    /// `BoardStore.correctionWindow` of a reminder moves it (and lets it remind again). Only the board's latest capture
    /// (said, dictated or typed in Quick Entry), and only while nothing else was said or dictated since. True when the
    /// utterance was such a follow-up.
    private func followUpCapture(_ transcript: String, _ heard: String) throws -> Bool {
        guard let board, let recent = board.recentCapture(within: BoardStore.correctionWindow),
              recent.item.id != staleCapture, !recent.item.done,
              let followUp = BoardGrammar.followUp(
                  parser.addressedText(transcript), due: recent.item.due, now: boardNow(),
                  timeZone: parser.boardTimeZone)
        else { return false }

        switch followUp {
        case .undo:
            guard let removed = try board.undoLastCapture(within: BoardStore.undoWindow) else { return false }
            trace("board capture undone")
            report(.success, "Removed “\(Self.short(removed.text, 50))” from your board.", heard)
        case .todayNoTime(let passed):
            guard let moved = try board.moveToTodayWithoutTime(recent.item.id) else { return false }
            trace("board reminder corrected to today")
            report(
                .success,
                "Moved to Today with no time (\(Self.invariantDate(passed, "h:mm a", parser.boardTimeZone)) has "
                    + "passed): “\(Self.short(moved.text, 50))”.",
                heard)
        case .passed:
            trace("board reminder correction refused: passed")
            let stays = recent.item.due.map { " The reminder stays at "
                + ReminderTime.describe($0, timeZone: parser.boardTimeZone) + "." } ?? ""
            report(.warning, "That time has passed." + stays, heard)
        case .reschedule(let due):
            guard let moved = try board.reschedule(recent.item.id, to: due) else { return false }
            trace("board reminder corrected")
            report(
                .success,
                "Reminder moved to \(ReminderTime.describe(due, timeZone: parser.boardTimeZone)): "
                    + "“\(Self.short(moved.text, 50))”.",
                heard)
        }

        if mode == .standby {
            awake()
        }

        if mode == .command {
            awakeSince = options.clock()
            lastCommandAt = awakeSince
        }

        return true
    }

    private static func listName(_ list: BoardList) -> String {
        switch list {
        case .ideas: return "Ideas"
        case .brainstorm: return "Brainstorm"
        case .todo: return "To-do"
        case .reminders: return "Reminders"
        }
    }

    /// "today 5:00 PM", "tomorrow 9:00 AM", "Fri 13 Nov 10:00 AM", "in 10 min", on the wall clock of `timeZone`.
    public static func describeDue(_ due: Date, _ now: Date, _ timeZone: TimeZone) -> String {
        if due > now && due.timeIntervalSince(now) < 3600 {
            let minutes = (due.timeIntervalSince(now) / 60).rounded(.toNearestOrEven)
            return "in \(max(1, Int(minutes))) min"
        }

        let time = invariantDate(due, "h:mm a", timeZone)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: due)).day ?? 0
        switch days {
        case 0: return "today \(time)"
        case 1: return "tomorrow \(time)"
        default: return invariantDate(due, "EEE d MMM ", timeZone) + time
        }
    }

    /// The date as `DateTime.ToString(format, CultureInfo.InvariantCulture)` writes it (English names, "AM" and "PM").
    private static func invariantDate(_ date: Date, _ format: String, _ timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    private static func describeEdit(_ edit: TextEdit) -> String {
        if let phrase = edit.phrase {
            return edit.replacement.map { "Replaced “\(short(phrase, 30))” with “\(short($0, 30))”." }
                ?? "Deleted “\(short(phrase, 40))”."
        }

        let unit = "\(edit.unit)"
        return edit.count == 1 ? "Deleted the last \(unit)." : "Deleted the last \(edit.count) \(unit)s."
    }

    var newLineKeys: String { targetProfile?.newLineKeys ?? "Shift+Enter" }

    func open(_ spokenName: String, newWindow: Bool, _ heard: String) async throws -> Bool {
        switch apps.resolve(spokenName) {
        case .found(let app):
            report(.info, "Opening \(app.name)…", heard)
            let result = try await desktop.openOrActivate(app, newWindow: newWindow)
            if result.success {
                memory?.recordAppUse(app.name)
                onMemoryChanged?()
            }

            guard let opened = result.window else {
                if result.success {
                    // Launched, but which window is the app isn't known, so "start typing" isn't chained into a guess.
                    report(.info, "\(result.message) Say “start typing” when it's ready.", heard)
                    return false
                }

                report(.warning, result.message, heard)
                return false
            }

            if result.success {
                setPlace(opened, placeOf(opened, apps.findProfileForProcess(opened.processName, opened.title)))
            }

            report(result.success ? .success : .warning, result.message, heard, place: result.success ? place : nil)
            return result.success
        case .ambiguous(let names):
            report(.warning, "Which one? \(names.prefix(4).joined(separator: ", "))", heard)
            return false
        case .notFound:
            report(.warning, "I couldn't find an app called “\(spokenName)”.", heard)
            return false
        }
    }

    private func startTyping(_ heard: String) async throws -> Bool {
        guard let window = desktop.foregroundWindow() else {
            report(.warning, "There's no window to type into.", heard)
            return false
        }

        let profile = apps.findProfileForProcess(window.processName, window.title)
        // The app's text area may take the focus now (`AppEntry.textArea`): the pointer goes there.
        followFocus("Type here", window)
        let prepared: TextTargetResult
        do {
            prepared = try await desktop.prepareTextTarget(window, profile: profile)
        } catch {
            stopFollowingFocus()
            throw error
        }

        if !prepared.success || prepared.focusIsEditable == false {
            // Nothing took the focus to type: the box is picked below (and pointed at then), or asked for.
            stopFollowingFocus()
        }

        if !prepared.success {
            report(.warning, prepared.message, heard)
            return false
        }

        if profile?.searchKeys != nil && profile?.textArea == nil && prepared.focusIsEditable == false {
            // Browsers: a known site's box ("start typing" on YouTube is its search box), then the page's own text
            // boxes (the only one, or ask which), else the address or search bar.
            if let site = SiteProfile.forTitle(window.title), try await focusSiteBox(window, site, heard) {
                return true
            }

            if let pickedInPage = try await pickTextBox(window, heard, browser: true) {
                return pickedInPage
            }

            return try await focusSearch(heard, addressBar: false)
        }

        if profile?.textArea == nil && prepared.focusIsEditable == false {
            // Nothing editable has the focus in an app with no profile: pick its text box, or ask which.
            if let picked = try await pickTextBox(window, heard) {
                return picked
            }
        }

        bindTarget(window, profile, boxHadText: prepared.hasTrailingText == true, searchField: false)
        setPlace(window, placeOf(window, profile))
        report(
            .success,
            "Typing into “\(profile?.name ?? displayName(window))”. Say “stop typing” when done.",
            heard,
            place: place)
        return true
    }

    func focusSearch(_ heard: String, addressBar: Bool) async throws -> Bool {
        guard let window = desktop.foregroundWindow() else {
            report(.warning, "There's no window in front.", heard)
            return false
        }

        let profile = apps.findProfileForProcess(window.processName, window.title)
        let name = profile?.name ?? displayName(window)
        if let boxKeys = addressBar ? profile?.addressBarKeys : profile?.searchKeys {
            if !checkField(heard, nil, allowUnknown: true) {
                return false
            }

            try pressFollowingFocus(
                boxKeys, addressBar ? "Go to the address bar" : "Go to the search box", window, alreadyThere: addressBar)
            try await Task.sleep(nanoseconds: 150_000_000)
        } else if addressBar {
            report(.warning, "\(name) doesn't have an address bar I know.", heard)
            return false
        } else {
            followFocus("Go to the search box", window)
            let focused: TextTargetResult
            do {
                focused = try await desktop.focusSearchBox(window)
            } catch {
                stopFollowingFocus()
                throw error
            }

            if !focused.success {
                stopFollowingFocus()
                report(.warning, focused.message, heard)
                return false
            }
        }

        bindTarget(window, profile, boxHadText: false, searchField: true)
        setPlace(window, "\(placeOf(window, profile)) › \(addressBar ? "Address bar" : "Search")")
        report(
            .success,
            addressBar
                ? "In the address bar. Say where to go, then “search”."
                : "In the search box. Say what to search for, then “search”.",
            heard,
            place: place)
        return true
    }

    func bindTarget(_ window: WindowInfo, _ profile: AppEntry?, boxHadText: Bool, searchField: Bool) {
        clearPending()
        target = window
        targetProfile = profile
        typedTail = nil
        self.boxHadText = boxHadText
        needsLeadingSpace = boxHadText
        endsSentence = true

        // The box as dictation's formatting reads it: a search box found by its role or label types like one, and the
        // first phrase continues a sentence the text before the cursor leaves open ("and then" stays lowercase).
        let box = desktop.dictationTarget()
        self.searchField = searchField || box?.search == true
        targetMultiLine = box == nil ? nil : self.searchField ? false : box?.multiLine
        targetEmail = !self.searchField && box?.email == true
        targetChat = !self.searchField && box?.chat == true && box?.textBefore != nil
        targetCode = box?.code == true
        if let before = Insertion.normalizeLineEnds(box?.textBefore) {
            endsSentence = !Insertion.continuesSentence(before)
        }

        forgetPhrases(textBefore: box?.textBefore)
        mode = .dictation
    }

    /// A shortcut or "press …" command. With the Mac's keys, back and forward (⌘[ and ⌘]) change the indentation or
    /// list level in many apps, so they're pressed only in a browser or the file manager (ShortcutKeys says why).
    private func pressChord(_ chord: String, _ heard: String) throws -> Bool {
        if mode == .dictation {
            if !ensureTargetFocused(heard, nil) {
                return false
            }
        } else if desktop.foregroundWindow() == nil {
            report(.warning, "There's no window in front.", heard)
            return false
        }

        if let refusal = backForwardRefusal(chord, keys) {
            trace("back or forward refused outside a browser")
            report(.warning, refusal, heard)
            return false
        }

        if !checkField(heard, nil, allowUnknown: true) {
            return false
        }

        if let caption = focusCaption(for: chord) {
            try pressFollowingFocus(chord, caption, nil)
        } else {
            try desktop.pressKeys(chord)
        }

        // Keys can move the cursor or change the text, so earlier phrases can no longer be undone by length.
        forgetPhrases()
        typedTail = nil
        report(.success, "Pressed \(chord).", heard)
        return true
    }

    /// Why back or forward (as `keys` names them) isn't pressed in the front window, or nil if it may be: only with
    /// keys that act elsewhere too (`ShortcutKeys.backForwardInBrowsersOnly`) and outside a browser and the file
    /// manager.
    func backForwardRefusal(_ chord: String, _ keys: ShortcutKeys) -> String? {
        guard keys.backForwardInBrowsersOnly, DotNet.equalsOrdinalIgnoreCase(chord, keys.back)
            || DotNet.equalsOrdinalIgnoreCase(chord, keys.forward), let window = desktop.foregroundWindow()
        else { return nil }

        let platform = desktop.brainPlatform
        let profile = apps.findProfileForProcess(window.processName, window.title)
        if isBrowser(window, profile) || platform.isFileManager(window.processName) {
            return nil
        }

        let back = DotNet.equalsOrdinalIgnoreCase(chord, keys.back)
        return "\(back ? "Back" : "Forward") works in browsers and \(platform.fileManagerName)."
    }

    private func send(_ heard: String, _ doneMessage: String) throws -> Bool {
        if target == nil {
            report(.warning, "Say “start typing” first.", heard)
            return false
        }

        if !ensureTargetFocused(heard, nil) {
            return false
        }

        let submitKeys = targetProfile?.submitKeys ?? "Enter"
        if DotNet.isNullOrWhiteSpace(submitKeys) {
            report(.warning, "\(targetProfile?.name ?? "") has no send action.", heard)
            return false
        }

        try desktop.pressKeys(submitKeys)
        forgetPhrases(textBefore: "")
        typedTail = nil
        boxHadText = false
        needsLeadingSpace = false
        endsSentence = true
        if mode == .dictation && options.returnToCommandModeAfterSend {
            awake()
        }

        report(.success, doneMessage, heard)
        return true
    }

    /// Formats and types dictated text into the bound target. False if nothing was typed.
    func typeDictated(_ text: String, _ heard: String) throws -> Bool {
        if !ensureTargetFocused(heard, text) {
            return false
        }

        if !checkField(heard, text, allowUnknown: false) {
            return false
        }

        if periodPending {
            // The held full stop belongs to the phrase before the cursor: a message sent with Return, or a box changed
            // by hand, gets none, and typing goes on from what the box has now.
            let before = desktop.readTextBeforeCaret().map { TextEditing.normalizeNewLines($0.before) }
            let fits = before.map { text in
                heldTail.map { Array(text.utf16).suffix($0.count).elementsEqual($0) } ?? false
            } ?? true
            if !fits {
                periodPending = false
                if let before {
                    let trimmed = DotNet.trimEnd(before, [" "])
                    needsLeadingSpace = !before.isEmpty && !Self.endsWithWhiteSpace(before)
                    endsSentence = trimmed.isEmpty || Self.endsWithAny(trimmed, ".!?\n:")
                }
            }
        }

        var shaped = formatter.format(spell(text), continuesSentence: !endsSentence, searchField: searchField)
        if shaped.isEmpty {
            return false
        }

        if targetCode {
            shaped = CodeCasing.apply(shaped)
        }

        var formatted = layOutTyped(shaped)
        var holdsPeriod = false
        if options.casualChat && targetChat, let casual = ChatStyle.withoutFinalFullStop(formatted) {
            // Typed before the next phrase, if one comes: a message sent now ends without it.
            formatted = casual
            holdsPeriod = true
        }

        let space = needsLeadingSpace && formatted.utf16.first != 0x0A ? " " : ""
        let toType = (periodPending ? "." : "") + space + formatted
        noteSegment(try typeWithNewLines(toType, newLineKeys), at: typingPlace)
        typedTail = Self.tail(toType) ?? typedTail
        needsLeadingSpace = !Self.endsWithWhiteSpace(toType)
        endsSentence = holdsPeriod || Self.endsWithAny(toType, ".!?\n:")
        periodPending = holdsPeriod
        heldTail = holdsPeriod ? Self.tail(toType) : nil
        noteTyped(toType)
        placeKnown = true
        lastTranscript = formatted
        report(.success, "Typed.", heard)
        return true
    }

    private func insertIntoFocused(
        _ formatted: String, _ heard: String?, fileIfNoTextBox: Bool = false, laidOut: String? = nil,
        textBefore: String? = nil, resumesFullStop: Bool = false, holdsFullStop: Bool = false, records: Bool = false
    ) throws {
        let front = desktop.foregroundWindow()
        let check = front == nil ? nil : desktop.checkFocusedField()
        let safetyNet = fileIfNoTextBox && board != nil
        if safetyNet && (front == nil || check == .notText) {
            // Nowhere to type: keep the thought on the idea board rather than lose it.
            try rescueDictation(formatted, heard, .noTextBox)
            return
        }

        guard let window = front else {
            if records {
                onDictated?(laidOut ?? formatted, "", nil)
            }

            report(.warning, "There's no window to type into.", heard)
            return
        }

        if !checkField(heard ?? "", formatted, allowUnknown: true, known: check) {
            return
        }

        let text = laidOut ?? formatted
        let profile = apps.findProfileForProcess(window.processName, window.title)
        let toType: String
        if let textBefore {
            // The text before the cursor says exactly whether a space is needed ("(", "@" and line starts take none).
            // A chat message's full stop, held back, comes first (`resumesChatMessage`).
            let resumed = resumesFullStop ? "." + (text.unicodeScalars.first == "\n" ? "" : " ") + text : text
            toType = Insertion.withSpacing(Insertion.normalizeLineEnds(textBefore), resumed)
        } else {
            let leadingSpace = desktop.focusedTextEndsWithNonWhitespace() == true && text.utf16.first != 0x0A
            toType = leadingSpace ? " " + text : text
        }

        // The safety net: what doesn't go into a box goes on the idea board. Where the focus isn't positively a text
        // box but its text can be read, whether the text went in is checked after typing; where it can't be read, it's
        // typed as before and kept for "paste last" only, so nothing is ever filed that may be in the box too.
        let probe = safetyNet ? desktop.typingProbe() : nil
        do {
            _ = try typeWithNewLines(toType, profile?.newLineKeys ?? "Shift+Enter")
        } catch let failure
            where safetyNet && !(failure is CancellationError)
                && !desktop.refusedForPassword(TypingInterrupted.cause(failure)) {
            trace("dictation typing failed: \(type(of: TypingInterrupted.cause(failure)))")
            heldFullStop = nil
            let reason = Self.typingRefusal(failure)
            guard let partial = failure as? TypingInterrupted else {
                try rescueDictation(formatted, heard, .typingFailed(reason))
                return
            }

            // Its first lines went in: only the lines after them are filed, never what's in the box already; "paste
            // last" has all of it.
            let rest = DotNet.trim(DotNet.split(toType, ["\n"]).dropFirst(partial.typedLines).joined(separator: "\n"))
            if rest.isEmpty {
                report(.warning, reason, heard)
            } else {
                try rescueDictation(rest, heard, .rest(reason))
            }

            lastTranscript = text
            return
        }

        if let probe, !probe.confirmed, probe.fingerprint != nil, desktop.typingLanded(probe) == false {
            trace("dictation didn't change the focused element's text")
            heldFullStop = nil
            lastDictation = nil
            try rescueDictation(formatted, heard, .didntGoIn)
            return
        }

        // Push-to-talk text isn't part of the voice "scratch that" history.
        forgetPhrases()
        typedTail = nil
        lastTranscript = text
        lastDictation = textBefore.map { before in
            (toType, Insertion.normalizeLineEnds(before) ?? before, window.handle, options.clock())
        }
        heldFullStop = holdsFullStop ? (window.handle, toType) : nil
        if records {
            let app = desktop.brainPlatform.kind == .mac ? macAppName(window) : window.processName
            onDictated?(text, app ?? "", window)
        }
        report(.success, "Typed.", heard)
    }

    /// Types the text with the desktop pressing the new-line keys for each line break, as one typing
    /// (`JarvisDesktop.typeText(_:newLineKeys:)`). The count of text elements and line breaks.
    func typeWithNewLines(_ text: String, _ newLineKeys: String) throws -> Int {
        try desktop.typeText(text, newLineKeys: newLineKeys)
        let lines = DotNet.split(text, ["\n"])
        return lines.count - 1 + lines.reduce(0) { $0 + NetText.textElementCount($1) }
    }

    /// Refuses password fields and windows that can't take this app's input (on Windows, administrator windows), and,
    /// unless allowed, fields that can't be checked, whose text is kept for the app's menu. The messages use the
    /// platform's words.
    func checkField(_ heard: String, _ pendingText: String?, allowUnknown: Bool, known: AssistantFieldCheck? = nil)
        -> Bool {
        let check = known ?? desktop.checkFocusedField()
        let refused: String?
        switch check {
        case .password:
            refused = "That's a password field — I won't type there."
        case .elevated:
            refused = desktop.brainPlatform.elevatedRefusal
        case .unknown where !allowUnknown:
            let place = desktop.brainPlatform.keptTextPlace
            refused = "I couldn't check the focused field, so nothing was typed. The text is in \(place)."
        default:
            refused = nil
        }

        guard let refusal = refused else { return true }
        if let pendingText, check == .unknown {
            keepUntyped(pendingText)
        }

        report(.warning, refusal, heard)
        return false
    }

    /// Refuses to act if the bound window is no longer in front, keeping any dictated text in memory.
    func ensureTargetFocused(_ heard: String, _ pendingText: String?) -> Bool {
        let foreground = desktop.foregroundWindow()
        if let target, target.sameWindow(foreground) {
            return true
        }

        if let pendingText {
            keepUntyped(pendingText)
        }

        if mode == .dictation {
            awake()
        }

        report(
            .warning,
            pendingText == nil
                ? "Focus moved to another window, so I didn't do that. Say “start typing” to continue."
                : "Focus moved to another window, so nothing was typed. Say “start typing” to continue.",
            heard)
        return false
    }

    func keepUntyped(_ text: String) {
        untypedText = untypedText.map { $0.isEmpty ? text : $0 + " " + text } ?? text
    }

    func awake() {
        mode = .command
        awakeSince = options.clock()
    }

    private func expireAwake() -> Bool {
        if options.wakeWordEnabled && mode == .command
            && options.clock().timeIntervalSince(awakeSince) > options.awakeTimeout {
            mode = .standby
            lastCommandAt = nil
            return true
        }

        return false
    }

    /// What the pill calls a window without a profile: on Windows its title, which names the app there ("Untitled -
    /// Notepad"), else its process; on the Mac, where titles don't, its app's name (`macAppName`), else its title.
    func displayName(_ window: WindowInfo) -> String {
        if desktop.brainPlatform.kind == .mac, let app = macAppName(window) {
            return app
        }

        return DotNet.isNullOrWhiteSpace(window.title) ? window.processName : window.title
    }

    func report(
        _ kind: StatusKind, _ message: String, _ heard: String? = nil, place: String? = nil, phase: AssistantPhase? = nil
    ) {
        onStatus?(AssistantStatus(mode: mode, kind: kind, message: message, heard: heard, place: place, phase: phase))
    }

    func trace(_ text: String) {
        onTrace?(text)
    }

    /// A command kind as the C# writes it in traces ("OpenApp").
    static func name(of kind: CommandKind) -> String { DotNet.upperFirst("\(kind)") }

    /// `text[^1]` is white space (a half of a surrogate pair isn't).
    static func endsWithWhiteSpace(_ text: String) -> Bool {
        guard let last = text.utf16.last, let scalar = Unicode.Scalar(last) else { return false }
        return DotNet.isWhiteSpace(scalar)
    }

    /// `text[^1]` is one of `characters` (ASCII).
    static func endsWithAny(_ text: String, _ characters: String) -> Bool {
        guard let last = text.utf16.last else { return false }
        return characters.utf16.contains(last)
    }

    /// At most `max` UTF-16 units, cut with "…" (half of an emoji cut off is U+FFFD, as in `BrainSafety.cleanText`).
    static func short(_ text: String, _ max: Int) -> String {
        let units = Array(text.utf16)
        if units.count <= max {
            return text
        }

        return DotNet.trimEnd(NetText.string(utf16: units[..<Swift.max(0, max - 1)])) + "…"
    }
}

/// The brain's running flag and change count, which other threads read (C#'s `Volatile` and `Interlocked`).
final class BrainActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var changes = 0

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return changes
    }

    func set(running: Bool) {
        lock.lock()
        defer { lock.unlock() }
        self.running = running
        changes += 1
    }
}

/// Thrown by the interaction controller's `handleTranscript`, `insertDictation` and `repeatLastTranscript` when they
/// start while another of its calls is still running, which its contract rules out: the call did nothing. For speech
/// the host says "Still working on your last request." and never queues it; for push-to-talk it keeps the text.
public struct ControllerBusy: Error, Equatable, Sendable {
    /// The call that did nothing ("insertDictation").
    public let call: String
}

/// Whether a public call of the interaction controller is running, so one that overlaps it can be caught.
final class CallGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false

    /// Marks a call as running: false if one already is.
    func enter() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if running {
            return false
        }

        running = true
        return true
    }

    func leave() {
        lock.lock()
        defer { lock.unlock() }
        running = false
    }
}
