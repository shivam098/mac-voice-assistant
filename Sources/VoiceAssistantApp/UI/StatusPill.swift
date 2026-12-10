import Foundation
import ThumbFreeCore
import ThumbFreeMac
import VoiceAssistantCore

/// The status panel below the notch (windows-voice-assistant `OverlayWindow`): whether the assistant is
/// waiting for "Hey Jarvis", listening for a command, typing or paused; a dictation's level meter, the words heard so
/// far and "Transcribing…"; and messages, with what was heard and where the assistant acted. The glass notch is
/// visible only during an interaction; the plain panel can also stay on in standby. `Model` decides what it shows,
/// with the same states, texts, colours and timings as Windows; `Panel` puts that on screen. ThumbFree's pill (ThumbFreeMac `Pill`)
/// is the dictation-only version of the same Windows pill and shares its colours.
public enum StatusPill {
    /// The activity while a dictation records: the level meter, the words heard so far and how to finish (Windows'
    /// `DictationLabels.Listening`, which the assistant host sends).
    public static let listening = "Listening…"

    /// The activity once a recording has stopped, while its speech is turned into text (`DictationLabels.Transcribing`).
    public static let transcribing = "Transcribing…"

    /// The activity while the hold-to-talk key is held: the level meter shows, and letting go sends what was said.
    public static let holdToTalk = AssistantPhase.listeningUntilRelease.label

    /// The activity while speech is heard before it's a command (`AssistantHost`'s "Hearing you…").
    public static let hearing = "Hearing you…"

    /// What the app says once the pill is minimized (Windows' tray balloon; the Mac's is `MenuBar.showBalloon`).
    public static let minimizedNote =
        "The status pill now appears only while you dictate or give a command. "
        + "Menu bar icon › Always show status pill brings it back."

    static let expandedGlassTitle = "Show expanded notch details"
    static let compactGlassNote =
        "The notch still shows your live words and results. Menu bar icon › Show expanded notch details "
        + "also shows what Jarvis heard and where it acted."

    enum Surface { case hidden, wakeTarget, plain, glass }

    /// The pill's colours (OverlayWindow.xaml), with ThumbFree's names where the pills share one.
    public enum Colours {
        public static let typing = Colour.recording
        public static let command = Colour(0x4C8DF6)
        public static let standby = Colour(0x8AB4F8)
        public static let paused = Colour.muted
        public static let busy = Colour.busy
        public static let place = Colour(0x8AB4F8)
        /// A live avatar session.
        public static let live = Colour(0xA78BFA)
    }

    /// What the pill draws now. Nil parts aren't shown.
    public struct Display: Equatable, Sendable {
        /// "Say “Hey Jarvis” · tap Fn to dictate", "Listening…", "Transcribing" (its dots follow), another activity, or
        /// "Starting…" before the first mode.
        public let mode: String
        /// After "Transcribing": "", ".", ".." or "...", in a slot of their own so the text doesn't move.
        public let dots: String?
        /// The dot before the text; nil while listening, when the level meter takes its place.
        public let dot: Colour?
        /// The dot fades in and out (`Model.pulseTime` each way) while transcribing.
        public let dotPulses: Bool
        /// The level meter's five bars, in points (4 to 18), while listening.
        public let bars: [Double]?
        /// "HI + EN" while dictation is in Hindi + English.
        public let badge: String?
        /// "📍 Chrome › YouTube": where the latest message's command left the assistant.
        public let place: String?
        /// The words heard so far.
        public let preview: String?
        /// Dimmed while transcribing.
        public let previewOpacity: Double
        /// How long the dictation has recorded and how to finish, while listening: "0:07 · Fn to finish · Esc to
        /// cancel" (ThumbFree's "0:07 · tap when you're done").
        public let hint: String?
        public let message: String?
        public let messageColour: Colour
        /// "Heard: “…”".
        public let heard: String?
        /// What Jarvis is doing, in a word: "Listening", "Thinking", "Pointing", "Acting", "Speaking", "Done" or
        /// "Couldn't" (`AssistantPhase.label`); nil when the mode says it all.
        public var state: AssistantPhase? = nil
        /// What was said: “open Mail”, as it's heard (`youSaidIsPartial`, dimmed) and then as it was understood.
        public var youSaid: String? = nil
        public var youSaidIsPartial = false
    }

    /// What the pill shows: Windows' OverlayWindow without the window, so it can be tested. The panel calls
    /// `fadeStatus` `messageTime` after the latest `showStatus`, and `advanceDots` every `dotsInterval` while
    /// transcribing.
    public struct Model: Equatable, Sendable {
        /// How long a message, what was heard and the place stay after the latest status.
        public static let messageTime: TimeInterval = 6
        /// How often the dots after "Transcribing" move.
        public static let dotsInterval: TimeInterval = 0.35
        /// How long the dot takes to fade out, or back in, while transcribing.
        public static let pulseTime: TimeInterval = 0.5
        /// The pill fades in over 140 ms when it appears, and out over 220 ms when it goes.
        public static let fadeInMilliseconds = 140
        public static let fadeOutMilliseconds = 220
        /// The most of the words heard that's shown (the latest), in UTF-16 units as on Windows.
        public static let previewLimit = 150

        /// The level meter's bars, middle tallest.
        static let barWeights: [Double] = [0.55, 0.8, 1.0, 0.8, 0.55]

        /// There's no wake word, so listening for a command is the resting state: it doesn't keep a minimized pill on
        /// screen.
        public let commandModeIsIdle: Bool
        /// The dictation key, as the texts name it ("Fn", "Right Option").
        public var keyName: String
        public private(set) var mode = InteractionMode.paused
        /// A mode has been shown; until then the pill says "Starting…".
        public private(set) var started = false
        /// `StatusPill.listening`, `StatusPill.transcribing`, or another short label such as "Hearing you…"; nil while
        /// there's none.
        public private(set) var activity: String?
        /// A dictation owns the pill, from its recording until its text is typed.
        public private(set) var dictating = false
        /// The voice level, 0 to 1: up at once, down gently.
        public private(set) var level: Double = 0
        public private(set) var bars = Model.heights(0) { 1 }
        public private(set) var dotCount = 0
        /// Whole seconds the dictation has recorded (`advanceListeningTime`), from 0 at each new recording.
        public private(set) var listeningSeconds = 0
        public private(set) var preview: String?
        public private(set) var message: String?
        public private(set) var messageKind = StatusKind.info
        public private(set) var heard: String?
        public private(set) var place: String?
        /// What the latest status, the pointer or the voice said Jarvis is doing (`showPhase`); goes with the message.
        public private(set) var phase: AssistantPhase?
        /// What was said, for the "you said" line: the words so far while they're heard (`showHeardSoFar`), then the
        /// words the latest status was about.
        public private(set) var youSaid: String?
        public private(set) var youSaidIsPartial = false
        public private(set) var hinglish = false
        public private(set) var accurate = false
        public private(set) var minimized: Bool
        /// The live avatar session, while one runs: the pill shows it (a dictation still takes precedence).
        public private(set) var avatar: AvatarSessionStatus?
        /// On screen: always unless minimized, and then while busy. The minimize button takes it off at once, busy or
        /// not, until the next change brings it back.
        public private(set) var isShown: Bool

        /// - Parameter minimized: Starts minimized (the pill's state flag), so it doesn't show first.
        public init(commandModeIsIdle: Bool = false, keyName: String = "Fn", minimized: Bool = false) {
            self.commandModeIsIdle = commandModeIsIdle
            self.keyName = keyName
            self.minimized = minimized
            isShown = !minimized
        }

        /// Something to show that keeps a minimized pill on screen: typing, listening for a command (when that isn't
        /// the resting state), an activity, the words heard, a message or what was heard.
        public var isBusy: Bool {
            mode == .dictation || (mode == .command && !commandModeIsIdle) || activity != nil || preview != nil
                || message != nil || heard != nil || avatar != nil || youSaid != nil
        }

        /// "Transcribing" with its moving dots is showing.
        public var isTranscribing: Bool { activity == StatusPill.transcribing }

        private var confirmedWake = false

        /// The mode the latest status was shown in.
        private var messageMode = InteractionMode.paused

        /// A command's result is still showing though listening went straight back to standby (a hold-to-talk
        /// command): the glass stays until the result fades, as it does in the command window.
        private var resultLingers = false

        mutating func woke() {
            fadeStatus()
            showMode(.command)
            confirmedWake = true
        }

        func surface(glassEnabled: Bool, canWake: Bool) -> Surface {
            guard glassEnabled else { return isShown ? .plain : .hidden }
            if dictating || mode == .dictation || avatar != nil || resultLingers { return .glass }
            if mode == .command && (commandModeIsIdle ? activity != nil || heard != nil : confirmedWake) {
                return .glass
            }
            return canWake && started && mode == .standby ? .wakeTarget : .hidden
        }

        /// Minimizes the pill or brings it back (Windows' `Minimized`). True when that changed it.
        @discardableResult
        public mutating func setMinimized(_ minimized: Bool) -> Bool {
            guard self.minimized != minimized else { return false }
            self.minimized = minimized
            updateVisibility()
            return true
        }

        /// The minimize button: minimized, and off the screen at once, busy or not. True when it wasn't minimized.
        @discardableResult
        public mutating func minimizeNow() -> Bool {
            let changed = setMinimized(true)
            isShown = false
            return changed
        }

        /// Shows `mode`, or `activity` instead when there is one (Windows' `ShowMode`). A dictation's
        /// `StatusPill.listening` shows the level meter and how to finish, then its `StatusPill.transcribing` animates
        /// until the text is typed; meanwhile the voice's activities don't replace them.
        public mutating func showMode(_ mode: InteractionMode, activity: String? = nil) {
            var activity = activity
            if dictating, let label = activity, label != StatusPill.listening, label != StatusPill.transcribing {
                // A dictation owns the pill until its text is typed; voice activity must not hide its meter.
                activity = self.activity
            }

            let wasListening = self.activity == StatusPill.listening
            let wasHeld = self.activity == StatusPill.holdToTalk
            let wasTranscribing = self.activity == StatusPill.transcribing
            let wasDictationTranscribing = dictating && wasTranscribing
            if self.mode == .command && mode == .standby && message != nil && messageMode == .command {
                resultLingers = true
            } else if mode != .standby {
                resultLingers = false
            }

            self.mode = mode
            if mode == .standby || mode == .paused { confirmedWake = false }
            self.activity = activity
            started = true
            let listening = activity == StatusPill.listening
            let transcribing = activity == StatusPill.transcribing

            // Only the Transcribing that follows a dictation's recording belongs to it (commands are transcribed too).
            dictating = listening || (transcribing && dictating)
            let held = activity == StatusPill.holdToTalk
            if (listening && !wasListening) || (held && !wasHeld) {
                level = 0
                bars = Self.heights(0) { 1 }
                listeningSeconds = 0
            }

            if transcribing && !wasTranscribing {
                dotCount = 0
            }

            if wasDictationTranscribing && !dictating {
                // The words heard stayed on screen while transcribing; the typed text replaces them.
                preview = nil
            }

            updateVisibility()
        }

        /// Moves the level meter while a dictation records (`level` from 0 to 1). `jitter` (0 to 1) wobbles the bars a
        /// little.
        public mutating func showInputLevel(_ level: Float, jitter: () -> Double = { Double.random(in: 0..<1) }) {
            guard activity == StatusPill.listening || activity == StatusPill.holdToTalk else { return }

            // Rise at once, fall back gently, like a VU meter.
            let now = Double(level)
            let falling: Double = self.level * 0.6 + now * 0.4
            self.level = now > self.level ? now : falling
            bars = Self.heights(self.level, jitter: jitter)
        }

        /// A status line (Windows' `ShowStatus`): its mode, and its message in the kind's colour with what was heard and
        /// where, until `fadeStatus`. A dictation's recording or transcription stays on screen meanwhile.
        public mutating func showStatus(_ update: AssistantStatus) {
            showMode(update.mode, activity: dictating ? activity : nil)

            // A new status in standby isn't a command's result.
            resultLingers = false
            messageMode = update.mode
            message = update.message.isEmpty ? nil : update.message
            messageKind = update.kind
            heard = update.heard.flatMap { (words: String) -> String? in words.isEmpty ? nil : "Heard: “\(words)”" }
            youSaid = update.heard.flatMap { (words: String) -> String? in words.isEmpty ? nil : words }
            youSaidIsPartial = false
            phase = update.phase ?? Self.phase(of: update.kind)
            // The place shows with the message that put the assistant there, so it is never stale.
            place = update.place.flatMap { (spot: String) -> String? in spot.isEmpty ? nil : "📍 \(spot)" }
            updateVisibility()
        }

        /// The message, what was heard and the place go, `messageTime` after the latest status.
        public mutating func fadeStatus() {
            message = nil
            heard = nil
            place = nil
            resultLingers = false
            phase = nil
            youSaid = nil
            youSaidIsPartial = false
            updateVisibility()
        }

        /// What Jarvis is doing now, from something other than a status line: acting or pointing as the pointer flies,
        /// speaking. It goes with the message (`fadeStatus`), or with the next status.
        public mutating func showPhase(_ phase: AssistantPhase) {
            self.phase = phase
            updateVisibility()
        }

        /// The words heard so far while a request is spoken (hold-to-talk streams them), dimmed until the status says
        /// what was heard; nil or empty clears them.
        public mutating func showHeardSoFar(_ text: String?) {
            guard let text, !text.isEmpty else {
                if youSaidIsPartial {
                    youSaid = nil
                    youSaidIsPartial = false
                }

                updateVisibility()
                return
            }

            youSaid = Self.latestWords(text)
            youSaidIsPartial = true
            updateVisibility()
        }

        /// A status's kind as what came of it, when the status doesn't say: done, or couldn't.
        static func phase(of kind: StatusKind) -> AssistantPhase? {
            switch kind {
            case .success: return .done
            case .warning, .error: return .failed
            case .info: return nil
            }
        }

        /// What Jarvis is doing now, in a word: from the activity while there's one, else from `phase`.
        var state: AssistantPhase? {
            switch activity {
            case StatusPill.listening?, StatusPill.hearing?: return .listening
            case StatusPill.holdToTalk?: return .listeningUntilRelease
            case StatusPill.transcribing?: return .thinking
            default: return phase
            }
        }

        /// The "HI + EN" badge while dictation is in Hindi + English ("HI + EN · accurate" with the larger model).
        public mutating func setDictationLanguage(hinglish: Bool, accurate: Bool) {
            self.hinglish = hinglish
            self.accurate = accurate
        }

        /// The words heard so far while a dictation records; nil or empty hides them, except while that dictation is
        /// transcribed, when the last words stay until its text is typed. Long text keeps its latest words. Hides the
        /// message and what was heard.
        public mutating func showPreview(_ text: String?) {
            guard let text, !text.isEmpty else {
                if dictating && activity == StatusPill.transcribing {
                    // Keep the last words on screen until the transcription is typed.
                    return
                }

                preview = nil
                updateVisibility()
                return
            }

            preview = Self.latestWords(text)
            message = nil
            heard = nil
            resultLingers = false
            updateVisibility()
        }

        /// The live avatar session's status, or nil once it ends. Listening and speaking move the level meter.
        public mutating func showAvatarSession(
            _ status: AvatarSessionStatus?, jitter: () -> Double = { Double.random(in: 0..<1) }
        ) {
            avatar = status
            // A dictation's own meter isn't overwritten while it records.
            if !dictating, let status, status.phase == .listening || status.phase == .speaking {
                bars = Self.heights(status.level, jitter: jitter)
            }

            updateVisibility()
        }

        /// The dots after "Transcribing" move on: "", ".", "..", "...", then "" again.
        public mutating func advanceDots() {
            dotCount = (dotCount + 1) % 4
        }

        /// A second more of recording, while a dictation records (the panel calls it every second).
        public mutating func advanceListeningTime() {
            guard activity == StatusPill.listening else { return }
            listeningSeconds += 1
        }

        /// "0:07", "1:05", "10:00".
        static func elapsed(_ seconds: Int) -> String {
            let seconds = max(0, seconds)
            let rest = seconds % 60
            return "\(seconds / 60):\(rest < 10 ? "0" : "")\(rest)"
        }

        public var display: Display {
            var shown = baseDisplay
            if avatar != nil && !dictating {
                // The live session's own words say what it's doing.
                return shown
            }

            shown.state = state
            shown.youSaid = youSaid.map { "“\($0)”" }
            shown.youSaidIsPartial = youSaidIsPartial
            return shown
        }

        private var baseDisplay: Display {
            let listening = activity == StatusPill.listening || activity == StatusPill.holdToTalk
            let transcribing = activity == StatusPill.transcribing
            var text: String
            var dot: Colour
            if !started {
                text = "Starting…"
                dot = Colours.paused
            } else {
                switch mode {
                case .dictation:
                    text = "Typing — say “stop typing” when done"
                    dot = Colours.typing
                case .command:
                    text = "Listening for a command"
                    dot = Colours.command
                case .standby:
                    text = "Say “Hey Jarvis” · tap \(keyName) to dictate"
                    dot = Colours.standby
                case .paused:
                    text = "Paused · tap \(keyName) to dictate"
                    dot = Colours.paused
                }
            }

            if let activity {
                text = transcribing ? Self.trimmingEllipsis(activity) : activity
                dot = listening ? Colours.typing : Colours.busy
            }

            let colour: Colour
            switch messageKind {
            case .warning: colour = .warning
            case .error: colour = .error
            case .success: colour = .ready
            case .info: colour = .text
            }

            if let avatar, !dictating {
                return avatarDisplay(avatar, colour: colour)
            }

            // Each part on its own, so the call below stays quick to type-check.
            let dots: String? = transcribing ? String(repeating: ".", count: dotCount) : nil
            let shownDot: Colour? = listening ? nil : dot
            let shownBars: [Double]? = listening ? bars : nil
            let language: String = accurate ? "HI + EN · accurate" : "HI + EN"
            let badge: String? = hinglish ? language : nil
            let previewOpacity: Double = transcribing ? 0.6 : 1
            let hint: String? = activity == StatusPill.listening
                ? "\(Self.elapsed(listeningSeconds)) · \(keyName) to finish · Esc to cancel" : nil
            return Display(
                mode: text, dots: dots, dot: shownDot, dotPulses: transcribing, bars: shownBars, badge: badge,
                place: place, preview: preview, previewOpacity: previewOpacity, hint: hint, message: message,
                messageColour: colour, heard: heard)
        }

        /// A live avatar session: "Live · Listening" with the level meter, "Live · Thinking · Copilot CLI" and the words
        /// heard, "Live · Speaking" with the reply's start, or "Live · Say “Hey Jarvis” to talk" once conversation
        /// mode has ended. Messages still show under it.
        private func avatarDisplay(_ avatar: AvatarSessionStatus, colour: Colour) -> Display {
            let metered = avatar.phase == .listening || avatar.phase == .speaking
            let dot: Colour
            switch avatar.phase {
            case .listening, .speaking: dot = Colours.live
            case .waitingForWake: dot = Colours.standby
            case .starting, .thinking, .acting: dot = Colours.busy
            }

            let hint: String? = switch avatar.phase {
            case .listening: "Conversation mode · goes quiet after 30 s"
            case .waitingForWake: "Live session on · anything else is ignored"
            default: nil
            }

            let pulses = avatar.phase == .thinking || avatar.phase == .acting || avatar.phase == .starting
            return Display(
                mode: "Live · \(avatar.label)", dots: nil, dot: metered ? nil : dot, dotPulses: pulses,
                bars: metered ? bars : nil, badge: nil, place: nil, preview: avatar.detail, previewOpacity: 1,
                hint: hint, message: message, messageColour: colour, heard: nil)
        }

        /// Always on screen unless minimized; minimized, only while busy (Windows' `UpdateVisibility`).
        private mutating func updateVisibility() {
            isShown = !minimized || isBusy
        }

        /// The bars' heights for `level`: 4 points, up to 18 for the middle one at full level, each wobbling by up to
        /// 20% once there's sound (Windows' `SetBars`; ThumbFreeMac `Pill.Model.heights`, which isn't public).
        static func heights(_ level: Double, jitter: () -> Double) -> [Double] {
            var values: [Double] = []
            for weight in barWeights {
                let wobble: Double = level > 0.05 ? 0.8 + jitter() * 0.4 : 1
                let height: Double = min(max(level * weight * wobble, 0), 1)
                values.append(4 + 14 * height)
            }

            return values
        }

        /// The last `previewLimit` UTF-16 units after "…", from the first word that starts in them (Windows'
        /// `ShowPreview`). A cut never splits a character made of two units. ThumbFreeMac `Pill.Model.latestWords`,
        /// which isn't public.
        static func latestWords(_ text: String) -> String {
            let units = Array(text.utf16)
            guard units.count > previewLimit else { return text }
            let start = units.count - previewLimit
            var from = start
            if let space = units[start...].firstIndex(of: 0x20), space > 0, space < units.count - 1 {
                from = space + 1
            }

            while from < units.count, UTF16.isTrailSurrogate(units[from]) {
                from += 1
            }

            return "…" + String(decoding: units[from...], as: UTF16.self)
        }

        /// "Transcribing…" without its "…" (C#'s `TrimEnd('…')`): the moving dots take its place.
        static func trimmingEllipsis(_ text: String) -> String {
            var trimmed = Substring(text)
            while trimmed.hasSuffix("…") {
                trimmed = trimmed.dropLast()
            }

            return String(trimmed)
        }
    }
}
