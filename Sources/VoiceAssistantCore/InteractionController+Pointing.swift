import Foundation
import ThumbFreeCore

/// Showing what Jarvis does (`onPointer`, `onSteps`) and "show me" requests (`pointTo`): the pointer flies to the
/// control an action is about to use, and the steps of a task with several show as a checklist.
extension InteractionController {
    /// The most an action waits for the pointer (`ControllerOptions.pointerLead`), in seconds.
    static let maxPointerLead: TimeInterval = 0.15

    /// Shows where Jarvis is about to act, then waits `pointerLead` so the pointer is there as it acts.
    func pointBeforeActing(_ rect: ScreenRect, _ caption: String) async throws {
        guard !rect.isEmpty, let onPointer else { return }
        // Bumps the generation under its lock: a follow's cue already sent comes before this one, none after.
        stopFollowingFocus()
        onPointer(PointerCue(rect: rect, caption: caption, intent: .act))
        let lead = min(max(0, options.pointerLead), Self.maxPointerLead)
        if lead > 0 {
            try await Task.sleep(nanoseconds: UInt64(lead * 1_000_000_000))
        }
    }

    /// Points at a control without acting on it (a click waiting for "yes", "show me …").
    func pointWithoutActing(_ rect: ScreenRect, _ caption: String) {
        guard !rect.isEmpty else { return }
        stopFollowingFocus()
        onPointer?(PointerCue(rect: rect, caption: caption, intent: .show))
    }

    // MARK: Following the focus

    /// The longest the pointer waits for keys to move the focus, in seconds, and how often it looks.
    static let focusWait: TimeInterval = 0.25
    static let focusPollInterval: TimeInterval = 0.04

    /// What pressing `chord` is called when it moves the focus somewhere worth pointing at: a new tab's address bar,
    /// the find bar, the address bar, the next control. Nil for keys with nowhere to point (scrolling, closing a tab,
    /// back, copy), which show nothing.
    func focusCaption(for chord: String) -> String? {
        let pressed = DotNet.lowerInvariant(chord)
        if pressed == DotNet.lowerInvariant(keys.newTab) {
            return "New tab"
        }

        switch pressed {
        case "cmd+f", "ctrl+f": return "Find"
        case "cmd+l", "ctrl+l", "alt+d", "f6": return "Go to the address bar"
        case "tab": return "Press Tab"
        case "shift+tab": return "Press Shift+Tab"
        default: return nil
        }
    }

    /// Presses `chord`, then flies the pointer to wherever the focus goes (`followFocus`); the keys never wait for it.
    func pressFollowingFocus(_ chord: String, _ caption: String, _ window: WindowInfo?, alreadyThere: Bool = false)
        throws {
        followFocus(caption, window, alreadyThere: alreadyThere)
        do {
            try desktop.pressKeys(chord)
        } catch {
            stopFollowingFocus()
            throw error
        }
    }

    /// Starts watching the keyboard focus, just before keys or a focus change are sent: in another task, the focused
    /// element's frame is read at once (as the keys go out), then every `focusPollInterval` for `focusWait` at most.
    /// The first frame that differs gets the pointer with `caption`. Nothing shows when the focus didn't move, except
    /// with `alreadyThere` ("go to the address bar" when the cursor is in it already): the last frame then, at the
    /// end. Never a frame that's most of `window` (a page or a document, nowhere in particular), and nothing when
    /// nothing has the focus. Nothing waits for it. `window`: the one the keys go to, when known; else the one in front
    /// is read there. A later follow, `stopFollowingFocus`, a pointer on a control and `dropFocusPointer` each end it:
    /// a cue is sent only while its follow is the latest (`FocusGeneration`).
    func followFocus(_ caption: String, _ window: WindowInfo?, alreadyThere: Bool = false) {
        stopFollowingFocus()
        // A follow that would start after Esc (the command's task is cancelled already) shows nothing.
        guard !Task.isCancelled, let onPointer else { return }
        let watch = FocusWatch(
            desktop: desktop, window: window, caption: caption, alreadyThere: alreadyThere,
            generation: focusGeneration, follow: focusGeneration.next(), pointer: onPointer)
        focusFollow = Task.detached(priority: .userInitiated) { await watch.run() }
    }

    /// Ends the follow of the focus, if one is running: it sends nothing from now on.
    func stopFollowingFocus() {
        focusGeneration.next()
        focusFollow?.cancel()
        focusFollow = nil
    }

    /// Ends the follow of the focus from any thread (Esc, pausing): it sends nothing from now on.
    public func dropFocusPointer() {
        focusGeneration.next()
    }

    /// Whether the focused element's frame, read after the keys, is somewhere to point: it has a size and isn't most
    /// of the window (a web page or a document).
    static func isFocusTarget(_ frame: ScreenRect, window: ScreenRect?) -> Bool {
        guard !frame.isEmpty else { return false }
        if let window, !window.isEmpty, frame.width * frame.height > 0.5 * window.width * window.height {
            return false
        }

        return true
    }

    // MARK: Show me

    /// "Where is the Save button", "how do I save this", "show me the Send button": finds the control as a click would
    /// (in the window, then its menu bar, then its text boxes; the AI brain when nothing matches and it's on), points
    /// at it and says what to do there. Nothing is clicked or typed. `question` is the normalized question
    /// (`CommandParser.isHowQuestion` asks more of a name's match), `request` what was said, for the AI brain.
    func pointTo(_ target: ElementTarget, question: String, request: String?, _ heard: String) async throws -> Bool {
        guard let window = desktop.foregroundWindow() else {
            report(.warning, "There's no window in front.", heard)
            return false
        }

        let minScore = CommandParser.isHowQuestion(question) ? NameMatcher.words : NameMatcher.fuzzy
        if let found = try await findForPointing(window, target, minScore: minScore) {
            trace("point: found \(DotNet.upperFirst("\(found.element.role)"))")
            showWhere(found.element, of: found.count, nil, heard)
            return true
        }

        if brainTakes {
            // The AI brain says what it found, or why it couldn't.
            return try await askBrain(request ?? question, heard, pointOnly: true) ?? false
        }

        trace("point: not found")
        report(.warning, "I couldn't find “\(Self.describe(target))” on this screen.", heard)
        return false
    }

    /// The control a click on `target` would use (else a text box called that), and how many matched as well.
    func findForPointing(_ window: WindowInfo, _ target: ElementTarget, minScore: Int) async throws
        -> (element: UiElement, count: Int)? {
        switch try await resolveClickable(window, target, minScore: minScore) {
        case .single(let element):
            return (element, 1)
        case .ambiguous(let elements):
            if let first = TargetResolver.sortReadingOrder(elements).first {
                return (first, elements.count)
            }
        case .noMatch:
            break
        }

        if target.name.isEmpty {
            return nil
        }

        let boxes = try await desktop.listTextBoxes(window)
        switch TargetResolver.resolveElement(boxes, target, desktop.windowRect(window), minScore: minScore) {
        case .single(let box):
            return (box, 1)
        case .ambiguous(let matches):
            return TargetResolver.sortReadingOrder(matches).first.map { ($0, matches.count) }
        case .noMatch:
            return nil
        }
    }

    /// Points at `element` and says what to do there: "Click “Save” — I'm pointing at it." `say`: the AI brain's own
    /// answer, said instead when there is one.
    func showWhere(_ element: UiElement, of count: Int, _ say: String?, _ heard: String) {
        let caption = PointerCue.caption(for: element)
        pointWithoutActing(element.rect, caption)
        let message: String
        if element.rect.isEmpty {
            message = element.role == .menuItem
                ? "\(caption) in the menu bar."
                : "\(caption). I can't tell where it is on the screen."
        } else if count > 1 {
            message = "\(caption) — I'm pointing at the first of \(count)."
        } else {
            message = "\(caption) — I'm pointing at it."
        }

        let answer = say.map(DotNet.trim) ?? ""
        report(.success, answer.isEmpty ? message : answer, heard, phase: .pointing)
    }

    /// "Show me" with the AI brain's plan: points at the first control the plan would use that's on this screen, or
    /// says the keys to press; nothing in the plan runs. False when the plan's controls aren't on this screen.
    func pointFromPlan(_ steps: [BrainStep], _ say: String, _ heard: String) async throws -> Bool {
        let window = desktop.foregroundWindow()
        let platform = desktop.brainPlatform
        for step in steps {
            switch step.tool {
            case .click:
                let name = Self.first(step.target, step.text)
                guard let window, !name.isEmpty else { continue }
                if let found = try await findForPointing(
                    window, ElementTarget(name: name), minScore: NameMatcher.partial) {
                    trace("point: brain found \(DotNet.upperFirst("\(found.element.role)"))")
                    showWhere(found.element, of: found.count, say, heard)
                    return true
                }
            case .typeText:
                let boxName = step.text.isEmpty ? "" : step.target
                guard let window, !boxName.isEmpty else { continue }
                let boxes = try await desktop.listTextBoxes(window)
                if case .single(let box) = TargetResolver.resolveElement(
                    boxes, ElementTarget(name: boxName), desktop.windowRect(window), minScore: NameMatcher.partial) {
                    showWhere(box, of: 1, say, heard)
                    return true
                }
            case .press:
                guard let chord = BrainSafety.normalizeChord(Self.first(step.target, step.text)) else { continue }
                let press = BrainSafety.keyPress(chord, platform)
                guard press.pressable != nil else { continue }
                report(.success, say.isEmpty ? "Press \(press.shown)." : say, heard, phase: .pointing)
                return true
            case .openApp, .focusWindow:
                let name = Self.first(step.target, step.text)
                if let window, NameMatcher.score(name, brainAppName(window)) >= NameMatcher.partial {
                    continue
                }

                report(.info, "That's in “\(Self.short(name, 40))”. Open it first, then ask me again.", heard)
                return true
            case .ask:
                let question = Self.first(step.text, step.target, say)
                report(.info, question.isEmpty ? "Can you say that another way?" : question, heard)
                return true
            case .openUrl, .webSearch, .scroll:
                continue
            }
        }

        if steps.isEmpty && !say.isEmpty {
            // A question about something rather than the screen: the answer is the whole reply.
            report(.success, say, heard)
            return true
        }

        trace("point: brain found nothing on screen")
        report(.warning, "I couldn't find that on this screen.", heard)
        return false
    }

    // MARK: The checklist

    /// The checklist of a plan as it runs: sent while it has several steps.
    func sendSteps(_ run: BrainRun, finished: Bool = false) {
        run.checklistEnded = finished
        guard run.checklist.count > 1 else { return }
        onSteps?(StepChecklist(steps: run.checklist, finished: finished, window: run.window))
    }

    /// Ends the plan's checklist when it stopped without saying so (cancelled, or an error between steps): the step
    /// running, else the next one, failed.
    func endSteps(_ run: BrainRun) {
        guard !run.checklistEnded else { return }
        // The plan stopped without saying so: nothing it started points after it.
        stopFollowingFocus()
        guard run.checklist.count > 1 else { return }
        if let running = run.checklist.firstIndex(where: { $0.state == .running }) {
            run.checklist[running].state = .failed
        } else if let next = run.checklist.firstIndex(where: { $0.state == .pending }) {
            run.checklist[next].state = .failed
        }

        sendSteps(run, finished: true)
    }

    /// Sets the state of the checklist's step for the plan's step at `index`.
    func markStep(_ run: BrainRun, _ index: Int, _ state: TaskStep.State) {
        let at = run.checklistBase + index
        guard run.checklist.indices.contains(at) else { return }
        run.checklist[at].state = state
        sendSteps(run, finished: state == .failed || state == .waiting)
    }

    /// The plan's steps from `index` on were replaced by `steps` (a new screen was read again).
    func replaceSteps(_ run: BrainRun, from index: Int, with steps: [BrainStep]) {
        let at = min(run.checklist.count, run.checklistBase + index)
        let platform = desktop.brainPlatform
        run.checklist = Array(run.checklist[..<at]) + steps.map { TaskStep(TaskStep.title(of: $0, platform)) }
        run.checklistBase = at
        sendSteps(run)
    }

    /// The front window's frame, for the checklist to attach to.
    func frontWindowRect() -> ScreenRect? {
        desktop.foregroundWindow().flatMap { desktop.windowRect($0) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The checklist of commands said together ("open Notes and start typing"); nil for a single command.
    func chainSteps(_ commands: [VoiceCommand]) -> ChainSteps? {
        guard commands.count > 1, let onSteps else { return nil }
        return ChainSteps(commands.map { TaskStep(TaskStep.title(of: $0)) }, window: frontWindowRect(), send: onSteps)
    }
}

/// The checklist of commands said together, as they run (`InteractionController.chainSteps`).
final class ChainSteps {
    private var steps: [TaskStep]
    private let window: ScreenRect?
    private let send: (StepChecklist) -> Void
    private var ended = false

    init(_ steps: [TaskStep], window: ScreenRect?, send: @escaping (StepChecklist) -> Void) {
        self.steps = steps
        self.window = window
        self.send = send
        send(StepChecklist(steps: steps, window: window))
    }

    func running(_ index: Int) {
        set(index, .running, finished: false)
    }

    /// How the command at `index` went: done, waiting for an answer, or failed (which ends the task).
    func ran(_ index: Int, ok: Bool, waiting: Bool) {
        set(index, ok ? .done : waiting ? .waiting : .failed, finished: !ok || waiting)
        if !ok || waiting {
            ended = true
        }
    }

    /// The task ended (all ran, or it threw): a step still running failed.
    func end() {
        guard !ended else { return }
        ended = true
        for i in steps.indices where steps[i].state == .running {
            steps[i].state = .failed
        }

        send(StepChecklist(steps: steps, finished: true, window: window))
    }

    private func set(_ index: Int, _ state: TaskStep.State, finished: Bool) {
        guard steps.indices.contains(index), !ended else { return }
        steps[index].state = state
        send(StepChecklist(steps: steps, finished: finished, window: window))
    }
}

/// The latest follow of the focus (`InteractionController.followFocus`), counted under a lock: a follow sends its cue
/// only while no later follow, stop or pointer has come, checked and sent in one step.
final class FocusGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var latest = 0

    /// A new generation: every follow before it is over.
    @discardableResult
    func next() -> Int {
        lock.withLock {
            latest += 1
            return latest
        }
    }

    /// Runs `send` if `follow` is still the latest, under the lock. False when it isn't.
    @discardableResult
    func send(if follow: Int, _ send: () -> Void) -> Bool {
        lock.withLock {
            guard follow == latest else { return false }
            send()
            return true
        }
    }

    func isLatest(_ follow: Int) -> Bool { lock.withLock { follow == latest } }
}

/// One watch of the keyboard focus (`InteractionController.followFocus`), off the controller's task. The desktop's
/// `focusedFrame` may be called from any thread.
private struct FocusWatch: @unchecked Sendable {
    let desktop: JarvisDesktop
    let window: WindowInfo?
    let caption: String
    let alreadyThere: Bool
    let generation: FocusGeneration
    let follow: Int
    let pointer: (PointerCue) -> Void

    private var over: Bool { Task.isCancelled || !generation.isLatest(follow) }

    func run() async {
        let started = ProcessInfo.processInfo.systemUptime
        let before = desktop.focusedFrame()
        let area = (window ?? desktop.foregroundWindow()).flatMap { desktop.windowRect($0) }
        var last: ScreenRect?
        while !over {
            try? await Task.sleep(nanoseconds: UInt64(InteractionController.focusPollInterval * 1_000_000_000))
            if over || ProcessInfo.processInfo.systemUptime - started > InteractionController.focusWait {
                break
            }

            // A read takes up to 0.1 s: a follow ended meanwhile sends nothing (`point`).
            last = desktop.focusedFrame()
            if over {
                return
            }

            if let frame = last, frame != before {
                if InteractionController.isFocusTarget(frame, window: area) {
                    point(frame)
                }

                return
            }
        }

        if alreadyThere, let frame = last, frame == before, InteractionController.isFocusTarget(frame, window: area) {
            point(frame)
        }
    }

    private func point(_ frame: ScreenRect) {
        guard !Task.isCancelled else { return }
        generation.send(if: follow) {
            pointer(PointerCue(rect: frame, caption: caption, intent: .act, followsFocus: true))
        }
    }
}
