import Foundation
import ThumbFreeCore

/// Rewriting the selected text by voice (the Mac's addition): "Hey Jarvis, make this more formal", or the instruction
/// said with the dictation key while text is selected (`RewriteGrammar`). As with the AI brain's plans, only speech
/// addressed to Jarvis rewrites, and with nothing selected it's a request for the brain ("make it bigger"). The brain
/// rewrites the selection without the white space at its ends, which stays, and the result is typed over it, so the
/// app's undo takes it back; in a box that takes no line breaks they become spaces. Nothing is replaced when the
/// window or the selection changed meanwhile, when the rewrite was cut off, in a password box, in a command window
/// (Terminal), where typing doesn't replace the selection, or over a picture or attachment, which typing would lose.
/// Traces give sizes, never words.
extension InteractionController {
    /// The most text, in UTF-16 units, rewritten at once: a few paragraphs, which the model answers within its
    /// context (`LlamaServerClient.rewriteMaxTokens`).
    static let rewriteLimit = 3000

    /// The dictation key's text asks to rewrite the selected text ("make this shorter"), and the AI brain can: true
    /// without reading the screen. `rewriteDictation` then decides.
    public func mayRewrite(_ transcript: String) -> Bool {
        brainTakes && RewriteGrammar.instruction(transcript) != nil
    }

    /// The dictation key's text, when it asks to rewrite the selected text and there's a selection: rewritten, and
    /// true or false as `rewriteSelection` says. Nil when it's a dictation to type as usual (nothing selected, or not
    /// an instruction). Throws `ControllerBusy` as `insertDictation` does.
    public func rewriteDictation(_ transcript: String) async throws -> Bool? {
        guard brainTakes, let instruction = RewriteGrammar.instruction(transcript) else { return nil }
        guard beginCall("rewriteDictation") else { throw ControllerBusy(call: "rewriteDictation") }
        defer { calls.leave() }
        guard let selected = desktop.selectedText(), !DotNet.isNullOrWhiteSpace(selected) else { return nil }
        return try await rewrite(selected, instruction, TranscriptText.clean(transcript))
    }

    /// "Hey Jarvis, make this more formal": the selected text, rewritten. Only speech addressed to Jarvis rewrites, as
    /// only it is planned; with nothing selected, it goes to the brain as any request ("make it bigger").
    func rewriteSelection(_ instruction: String, _ heard: String) async throws -> Bool {
        guard brainTakes else {
            report(.info, "Rewriting needs the AI brain: switch it on in Settings (a one-time download).", heard)
            return false
        }

        guard let request = takeBrainRequest() else {
            trace("rewrite: not addressed")
            report(.info, "Say “\(options.wakeWordLabel)” first, then what to do with the selected text.", heard)
            return false
        }

        guard let selected = desktop.selectedText(), !DotNet.isNullOrWhiteSpace(selected) else {
            trace("rewrite: nothing selected; asking the brain")
            return try await askBrain(request, heard) ?? false
        }

        return try await rewrite(selected, instruction, heard)
    }

    private func rewrite(_ selected: String, _ instruction: String, _ heard: String) async throws -> Bool {
        guard let brain, let window = desktop.foregroundWindow() else {
            report(.warning, "There's no window to rewrite in.", heard)
            return false
        }

        if desktop.isCommandWindow(window) {
            report(.warning, "I don't rewrite text in a terminal or command window.", heard)
            return false
        }

        if !checkField(heard, nil, allowUnknown: true) {
            return false
        }

        guard !selected.contains("\u{FFFC}") else {
            report(.info, "That selection has a picture or an attachment in it, which a rewrite would lose.", heard)
            return false
        }

        guard selected.utf16.count <= Self.rewriteLimit else {
            report(.info, "That's too much to rewrite at once. Select a paragraph or two.", heard)
            return false
        }

        // A triple-clicked paragraph comes with its line break: only the text between is rewritten.
        let (lead, core, trail) = Self.edges(selected)

        brainActivity.set(running: true)
        defer { brainActivity.set(running: false) }
        report(
            .info,
            brain.availability == .ready ? "Rewriting…" : "Waking up the AI brain (a few seconds the first time)…",
            heard)
        let reply: String
        do {
            reply = try await withinBrainLimit { try await brain.rewrite(core, as: instruction) }
        } catch {
            if error is CancellationError && Task.isCancelled {
                trace("rewrite: stopped")
                report(.info, "Stopped.", heard)
                return false
            }

            if error is BrainRewriteTooLong {
                trace("rewrite: too long for the model")
                report(.warning, "That's too long to rewrite at once. Select less text.", heard)
                return false
            }

            if error is CancellationError || error is BrainPlanTimeout {
                trace("rewrite: no answer in time")
                report(.warning, "The AI brain took too long. Try again, or select less text.", heard)
                return false
            }

            trace("rewrite: failed (\(type(of: error)))")
            report(.warning, "The AI brain isn't working right now. Try again in a moment.", heard)
            return false
        }

        let text = RewritePrompt.rewritten(reply, original: core)
        guard !text.isEmpty else {
            trace("rewrite: empty reply")
            report(.warning, "The AI brain gave nothing back. Try saying it another way.", heard)
            return false
        }

        // Typing replaces only what's selected now: the same window, with the same text selected.
        guard window.sameWindow(desktop.foregroundWindow()), desktop.selectedText() == selected else {
            report(.warning, "The selection changed, so I didn't replace it.", heard)
            return false
        }

        if text == core {
            report(.info, "It already reads that way: nothing to change.", heard)
            return true
        }

        // Esc while the selection was read again: nothing is typed.
        if Task.isCancelled {
            trace("rewrite: stopped")
            report(.info, "Stopped.", heard)
            return false
        }

        // A box that takes no line breaks gets spaces, so no new-line key submits a form or sends a message.
        let typed = Insertion.forField(lead + text + trail, Self.field(desktop.dictationTarget()))
        let profile = apps.findProfileForProcess(window.processName, window.title)
        _ = try typeWithNewLines(typed, profile?.newLineKeys ?? "Shift+Enter")
        forgetPhrases()
        typedTail = nil
        trace("rewrite: \(selected.utf16.count) to \(typed.utf16.count) chars")
        let undo = desktop.brainPlatform.kind == .mac ? "⌘Z" : "Ctrl+Z"
        report(
            .success,
            typed.contains("\n") ? "Rewritten. \(undo) undoes it a step at a time." : "Rewritten. \(undo) undoes it.",
            heard)
        return true
    }

    /// The white space at the start and at the end of `text`, and what's between.
    static func edges(_ text: String) -> (lead: String, core: String, trail: String) {
        let units = Array(text.unicodeScalars)
        guard let first = units.firstIndex(where: { !$0.properties.isWhitespace }),
              let last = units.lastIndex(where: { !$0.properties.isWhitespace }) else { return (text, "", "") }
        func string(_ slice: ArraySlice<Unicode.Scalar>) -> String {
            var view = String.UnicodeScalarView()
            view.append(contentsOf: slice)
            return String(view)
        }

        return (string(units[..<first]), string(units[first...last]), string(units[(last + 1)...]))
    }

    /// The model's rewrite, or `BrainPlanTimeout` after `ControllerOptions.brainPlanLimit`, as a plan's.
    private func withinBrainLimit(_ work: @escaping @Sendable () async throws -> String) async throws -> String {
        // At most a day, which also stands for .infinity ("no limit"), so the sleep's nanoseconds stay in range.
        let limit = min(max(0, options.brainPlanLimit), 86_400)
        return try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                return nil
            }

            defer { group.cancelAll() }
            guard let first = try await group.next(), let reply = first else { throw BrainPlanTimeout() }
            return reply
        }
    }
}
