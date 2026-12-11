import Foundation
import ThumbFreeCore

/// What Jarvis did with a request said to the live avatar (`InteractionController.runAvatarRequest`).
public enum AvatarRequestOutcome: Equatable, Sendable {
    /// Done: what Jarvis reported ("Minimizing App Store.").
    case done(String)
    /// Tried, and it didn't work: why.
    case failed(String)
    /// Jarvis is waiting for an answer ("Say “yes” to send it", "Which one?"): the question, to say.
    case asking(String)
    /// Not something Jarvis does: conversation, for the chat brain.
    case notACommand
}

extension InteractionController {
    /// Commands about typing and listening: in a live session they belong to the dictation key and the session itself.
    private static let notForAvatar: Set<CommandKind> = [.startTyping, .stopTyping, .pauseListening, .newLine, .newParagraph]

    /// Dictation's editing words ("delete …", "send it", "scratch that"): said to the avatar they're requests about
    /// what's on screen ("delete this email"), so the AI brain plans them.
    private static let editingWords: Set<CommandKind> = [.scratchThat, .clearBox, .send, .deleteText, .replaceText]

    /// Runs `request`, said to the live avatar, as if said with "Hey Jarvis": a fixed command ("go to Downloads",
    /// "open the App Store"), or, with `plan`, a request the AI brain plans from what's on screen ("minimize the App
    /// Store"). What Jarvis reported decides the outcome, so the avatar only says something was done when it was.
    /// "Yes" and "no" answer a question Jarvis is waiting on. Throws `ControllerBusy` as `handleTranscript` does.
    public func runAvatarRequest(_ request: String, plan: Bool) async throws -> AvatarRequestOutcome {
        guard beginCall("runAvatarRequest") else { throw ControllerBusy(call: "runAvatarRequest") }
        defer { calls.leave() }
        avatarRequestRunning = true
        defer { avatarRequestRunning = false }
        let parsed = parser.parse(request, .command)
        let answers = !parsed.commands.isEmpty
            && parsed.commands.allSatisfy { $0.kind == .confirm || $0.kind == .cancel || $0.kind == .choose }
        if answers && !isAwaitingAnswer {
            // "Yes", "no thanks" or "the first one" with nothing to answer is just conversation.
            return .notACommand
        }

        if !answers {
            // As with "Hey Jarvis": a question waits only for the very next thing said, so a later "yes" in
            // conversation never carries out an old step.
            clearPending()
        }

        if parsed.isEmpty || parsed.isWakeOnly || parsed.dictationText != nil
            || parsed.commands.contains(where: { Self.notForAvatar.contains($0.kind) }) {
            return .notACommand
        }

        let heard = TranscriptText.clean(request)
        let reports = ReportLog()
        let forward = onStatus
        onStatus = { status in
            reports.add(status)
            forward?(status)
        }
        defer { onStatus = forward }

        let editing = parsed.commands.contains { Self.editingWords.contains($0.kind) }
        if let unrecognized = parsed.unrecognized ?? (editing ? parsed.spoken ?? request : nil) {
            guard plan, brainTakes else { return .notACommand }
            let outcome = try await askBrain(parsed.spoken ?? unrecognized, heard)
            if isAwaitingAnswer {
                return .asking(reports.question ?? "Should I go ahead? Say yes or no.")
            }

            switch outcome {
            case .some(true):
                return .done(reports.last(.success) ?? "Done.")
            case .some(false):
                return .failed(reports.last(.warning, .error) ?? "That didn't work.")
            case .none:
                return reports.last(.warning, .error).map { .failed($0) } ?? .notACommand
            }
        }

        brainRequest = parsed.commands.count == 1 ? parsed.spoken : nil
        currentSpoken = parsed.fromLearnedPhrase ? nil : parsed.spoken
        defer {
            brainRequest = nil
            currentSpoken = nil
        }

        let chain = chainSteps(parsed.commands)
        defer { chain?.end() }
        var completed = false
        defer {
            if !completed {
                // Cancelled or failed by an error: nothing points after it.
                stopFollowingFocus()
            }
        }

        for (index, command) in parsed.commands.enumerated() {
            try Task.checkCancellation()
            chain?.running(index)
            let ok = try await execute(command, heard)
            chain?.ran(index, ok: ok, waiting: isAwaitingAnswer)
            trace("avatar command \(Self.name(of: command.kind)) \(ok ? "ok" : "failed")")
            if isAwaitingAnswer {
                // A click that can't be undone, or a choice between matches: Jarvis asks first.
                completed = true
                return .asking(reports.question ?? "Should I go ahead? Say yes or no.")
            }

            if !ok {
                completed = true
                return .failed(reports.last(.warning, .error) ?? "That didn't work.")
            }
        }

        completed = true
        return .done(reports.last(.success, .info) ?? "Done.")
    }
}

/// The statuses Jarvis reported while running one avatar request.
private final class ReportLog: @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [AssistantStatus] = []

    func add(_ status: AssistantStatus) {
        lock.withLock { statuses.append(status) }
    }

    /// The question Jarvis asked last: its latest warning or note (they're how it asks).
    var question: String? {
        lock.withLock { statuses.last { ($0.kind == .warning || $0.kind == .info) && !$0.message.isEmpty }?.message }
    }

    /// The latest message of one of `kinds`, other than "Thinking…" and the like.
    func last(_ kinds: StatusKind...) -> String? {
        lock.withLock {
            statuses.last { kinds.contains($0.kind) && !$0.message.isEmpty && !$0.message.hasSuffix("…") }?.message
        }
    }
}
