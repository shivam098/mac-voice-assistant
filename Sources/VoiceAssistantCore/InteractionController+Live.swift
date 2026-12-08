import Foundation
import ThumbFreeCore
import VoiceAssistantBoard

/// A dictation typed as it's spoken (ThumbFree's live typing, `LiveTyping`): where it goes, read once when it starts,
/// and what has been typed. `InteractionController.startLiveDictation()` makes it; it's used on the controller's queue.
public final class LiveDictation {
    /// Why nothing more of it is typed.
    public enum Stop: Equatable, Sendable {
        /// Another window or text box has the focus now.
        case movedAway

        /// Typing failed: the reason, in a sentence.
        case refused(String)

        /// The phrases changed after some were typed (`LiveTyping.phrasesChanged`).
        case changed

        /// Esc, or pausing.
        case cancelled
    }

    let window: WindowInfo

    /// The focused element when it started (`JarvisDesktop.focusedBox`), to tell whether it still has the focus.
    let focus: AnyObject?

    /// The box as it was read when the dictation started.
    let box: DictationTarget

    /// The box as the dictation is shaped for: with a chat message's held full stop after its text (`resumes`).
    let target: DictationTarget

    /// The box ends with this app's last chat message, typed without its full stop, which is typed first.
    let resumes: Bool

    let newLineKeys: String
    let typing: LiveTyping

    /// The finished phrases with the word list applied, each once: a phrase never changes once given.
    var spelled: [String] = []

    /// It starts as a request the idea board could take ("add … to my to-do list"): nothing is typed while it's
    /// spoken, and its end decides, as for any dictation.
    var held = false

    /// What went into the box, in order: the joining space, a chat message's held full stop, the pieces.
    var typed = ""

    /// Pieces that couldn't be typed after it stopped, filed on the idea board (else kept to copy).
    var untyped = ""

    /// Typing stopped because a password is being typed: what's left isn't filed on the idea board.
    var passwordRefused = false

    init(
        window: WindowInfo, focus: AnyObject?, box: DictationTarget, target: DictationTarget, resumes: Bool,
        newLineKeys: String, typing: LiveTyping
    ) {
        self.window = window
        self.focus = focus
        self.box = box
        self.target = target
        self.resumes = resumes
        self.newLineKeys = newLineKeys
        self.typing = typing
    }

    /// Some of it is in the box.
    public var typedAny: Bool { !typed.isEmpty }

    /// Why nothing more is typed; nil while it's typing.
    public internal(set) var stopped: Stop?
}

extension InteractionController {
    /// Starts a dictation that's typed into the focused box as it's spoken, phrase by phrase. Nil when it's typed at
    /// the end, as any dictation: there's no window or box to type into (the end files it on the idea board), or no
    /// box can be read, it's a password box, a code editor or terminal ("camel case" can run across phrases), text is
    /// selected (the dictation may say how to rewrite it), or, with the idea board, the focus isn't positively a text
    /// box but its text can be read (the end checks whether the text went in, and files it if it didn't).
    public func startLiveDictation() throws -> LiveDictation? {
        guard beginCall("startLiveDictation") else { throw ControllerBusy(call: "startLiveDictation") }
        defer { calls.leave() }
        guard let window = desktop.foregroundWindow() else { return nil }
        switch desktop.checkFocusedField() {
        case .password, .notText, .elevated:
            return nil
        default:
            break
        }

        if let selected = desktop.selectedText(), !selected.isEmpty {
            return nil
        }

        guard let box = desktop.dictationTarget(), !box.code else { return nil }
        if board != nil, let probe = desktop.typingProbe(), !probe.confirmed, probe.fingerprint != nil {
            return nil
        }

        var target = box
        let resumes = resumesChatMessage(box)
        if resumes, let before = box.textBefore {
            // The message before ends a sentence after all: this dictation starts the next.
            target.textBefore = before + "."
        }

        let typing = LiveTyping(
            formatter,
            LiveTypingContext(
                textBefore: target.textBefore, field: Self.field(target), live: true,
                smartFormatting: options.smartFormatting))
        let profile = apps.findProfileForProcess(window.processName, window.title)
        return LiveDictation(
            window: window, focus: desktop.focusedBox(), box: box, target: target, resumes: resumes,
            newLineKeys: profile?.newLineKeys ?? "Shift+Enter", typing: typing)
    }

    /// What has been said so far: the phrases finished at a pause (each as heard, never changing once given) and the
    /// one being said. Types what's final into the dictation's box and returns what to show while it's spoken: the
    /// words not typed yet.
    public func updateLiveDictation(_ live: LiveDictation, phrases: [String], partial: String) throws -> String {
        guard beginCall("updateLiveDictation") else { throw ControllerBusy(call: "updateLiveDictation") }
        defer { calls.leave() }
        spell(phrases, into: live)
        let said = spell(partial)
        if !live.typedAny && !live.held && BoardGrammar.mayFileDictation(LiveText.join(live.spelled, said)) {
            live.held = true
        }

        if live.held || live.stopped != nil {
            return formatDictation(LiveText.join(live.spelled, said), live.target)
        }

        let step = live.typing.update(live.spelled, said)
        type(step.type, live)
        return step.pending
    }

    /// The dictation is over: `phrases` are all of it, those given before and then the rest. False when none of it
    /// was typed while it was spoken: it's then typed as any dictation is (`insertDictation`). Else types the rest into
    /// the same box (a chat message without its final full stop), keeps it in History and for "paste last", and says
    /// what happened; what couldn't be typed goes on the idea board as one note (without a board, or while a password
    /// is being typed, it's kept to copy instead). With `endsSentence` (a streaming model's phrases, which a pause may
    /// cut after a comma or nothing), the last phrase with words ends a sentence: it's never typed before the end.
    public func finishLiveDictation(_ live: LiveDictation, phrases: [String], endsSentence: Bool = false) throws
        -> Bool {
        guard live.typedAny else { return false }
        guard beginCall("finishLiveDictation") else { throw ControllerBusy(call: "finishLiveDictation") }
        defer { calls.leave() }
        spell(phrases, into: live)
        let heard = TranscriptText.clean(LiveText.join(phrases, ""))
        var all = live.spelled
        if endsSentence, let last = all.lastIndex(where: { !formatter.format($0).isEmpty }) {
            all[last] = LiveText.endSentence(all[last])
        }

        var rest = live.typing.finish(all)
        var text = live.typing.finalText

        // The phrases given before changed, so nothing more is typed: what may be filed is only the phrases after
        // those already typed (never typed text again); without a board the whole final text is kept to copy.
        var changedRest: String?
        if live.typing.phrasesChanged {
            live.stopped = live.stopped ?? .changed
            let after = Array(all.dropFirst(live.typing.typedPhrases))
            changedRest = DotNet.trim(live.untyped + " " + formatter.format(LiveText.join(after, "")))
            live.untyped = text
        }

        // A chat message ends without its full stop, which is typed before the next dictation there, if one comes.
        var holds = false
        if options.casualChat && live.box.chat && !live.box.search && live.box.textBefore != nil
            && live.stopped == nil,
           let casual = ChatStyle.withoutFinalFullStop(text), let shortened = ChatStyle.withoutFinalFullStop(rest) {
            text = casual
            rest = shortened
            holds = true
        }

        type(rest, live)
        forgetPhrases()
        typedTail = nil
        lastTranscript = text
        lastDictation = Insertion.normalizeLineEnds(live.box.textBefore).map { before in
            (live.typed, before, live.window.handle, options.clock())
        }
        heldFullStop = holds && live.stopped == nil ? (live.window.handle, live.typed) : nil
        let app = desktop.brainPlatform.kind == .mac ? macAppName(live.window) : live.window.processName
        onDictated?(text, app ?? "", live.window)

        if let stop = live.stopped {
            let untyped = DotNet.trim(live.untyped)
            let why: String?
            switch stop {
            case .movedAway:
                why = "You moved to another window or text box, so typing stopped there."
            case .refused(let reason):
                why = reason
            case .changed:
                why = "The words changed after some were typed."
            case .cancelled:
                why = nil
            }

            let toFile = changedRest ?? untyped
            if let why, !toFile.isEmpty, board != nil, !live.passwordRefused {
                // The safety net: the words that didn't go in go on the idea board, as one note.
                try rescueDictation(toFile, heard, .rest(why))
                lastTranscript = text
            } else if let why {
                if !untyped.isEmpty {
                    keepUntyped(untyped)
                }

                let place = desktop.brainPlatform.keptTextPlace
                let kept = untyped.isEmpty ? "" : " The rest is in \(place) to copy."
                report(.warning, "\(why)\(kept)", heard)
            }
        } else {
            report(.success, "Typed.", heard)
        }

        return true
    }

    /// Esc or pausing ended the dictation: nothing more of it is typed. True when some of it is in the box already.
    public func cancelLiveDictation(_ live: LiveDictation) -> Bool {
        live.stopped = .cancelled
        return live.typedAny
    }

    /// The word list applied to each phrase not seen before.
    private func spell(_ phrases: [String], into live: LiveDictation) {
        for phrase in phrases.dropFirst(live.spelled.count) {
            live.spelled.append(spell(phrase))
        }
    }

    /// Types `piece` into the dictation's box if it still has the focus; else it's kept to copy and nothing more is
    /// typed. The first piece after a chat message whose full stop was held types that full stop first.
    private func type(_ piece: String, _ live: LiveDictation) {
        guard !piece.isEmpty else { return }
        guard live.stopped == nil else {
            live.untyped += piece
            return
        }

        guard stillFocused(live) else {
            live.stopped = .movedAway
            live.untyped += piece
            return
        }

        let text = live.resumes && !live.typedAny ? "." + piece : piece
        do {
            _ = try typeWithNewLines(text, live.newLineKeys)
            if !live.typedAny {
                forgetPhrases()
                typedTail = nil
            }

            live.typed += text
        } catch {
            live.stopped = .refused(Self.typingRefusal(error))
            live.passwordRefused = desktop.refusedForPassword(TypingInterrupted.cause(error))
            guard let partial = error as? TypingInterrupted else {
                live.untyped += piece
                return
            }

            // Its first lines went in: only the lines after them are left.
            let lines = DotNet.split(text, ["\n"])
            if !live.typedAny {
                forgetPhrases()
                typedTail = nil
            }

            live.typed += lines.prefix(partial.typedLines).joined(separator: "\n") + "\n"
            live.untyped += lines.dropFirst(partial.typedLines).joined(separator: "\n")
        }
    }

    /// The dictation's window is still in front, with its box focused (when the box could be told apart).
    private func stillFocused(_ live: LiveDictation) -> Bool {
        guard desktop.foregroundWindow()?.handle == live.window.handle else { return false }
        guard let focus = live.focus else { return true }
        return desktop.isStillFocused(focus) != false
    }

    /// Why typing failed, in a sentence, as the host says it.
    static func typingRefusal(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
