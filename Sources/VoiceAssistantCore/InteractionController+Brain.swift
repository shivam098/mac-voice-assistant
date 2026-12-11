import Foundation
import ThumbFreeCore

/// The AI brain (windows-voice-assistant's InteractionController.Brain.cs and docs/design/ai-brain.md): requests the
/// fixed commands don't cover ("open the MrBeast video on YouTube") are planned by an on-device model from a summary of
/// the screen, then run step by step with the assistant's own abilities. The limits are enforced here whatever the
/// model says: no typing or keys in command windows, no Win+R, web links only, a "yes" before anything that sends,
/// deletes, closes or types a lot, at most 8 steps and 30 seconds. Traces name tools, never words or names.
extension InteractionController {
    static let brainRunLimit: TimeInterval = 30

    /// True while the brain is planning or acting, so Esc can stop it. Safe to read from any thread.
    public var isBrainRunning: Bool { brainActivity.isRunning }

    /// Changes whenever the brain starts or stops work. Read it when speech starts and pass it with the transcript
    /// (`brainChangesWhenSpoken`), so speech that began before the brain's last start or stop is ignored: a "yes" said
    /// before it asked never answers it. Safe to read from any thread.
    public var brainChanges: Int { brainActivity.count }

    /// Fast mode (Settings › Speed).
    var fast: Bool { options.speed == .fast }

    /// What a message about something the brain couldn't do adds in Fast mode: Accurate may manage it.
    var fastHint: String { fast ? " " + AssistantSpeed.fastModeHint : "" }

    var brainTakes: Bool {
        guard let availability = brain?.availability else { return false }
        return availability != .off && availability != .notInstalled
    }

    enum StepResult: Equatable {
        case done
        case stop

        /// Nothing in the newly opened window matched a blind click planned before it opened.
        case notFoundOnNewScreen

        /// Asked a question or waiting for "yes": the plan stops without failing.
        case waiting
    }

    /// One plan as it runs, shared by its steps and by a step waiting for "yes".
    final class BrainRun {
        let request: String
        var heard: String
        var say: String
        var started: Date
        let browser: WebBrowser?
        let onlyPages: Bool

        /// The place shown before the plan ran: the final message shows the place only if a step changed it.
        let placeBefore: String?

        /// Windows (by handle) where this plan typed into a box that isn't a search box: there any send key or click
        /// needs a "yes", so typing into a search box afterwards can't clear it.
        var messageTypedIn = Set<Int>()

        /// Characters (UTF-16 units) typed by this plan so far: more than the limit in all needs a "yes".
        var typedChars = 0

        /// Whether the immediately preceding step opened or focused an app or web page, so a blind step right after it
        /// that misses can re-scan once without ever repeating an already-run action.
        var changedWindow = false
        var lastOpenedLink: WebLink?
        var replanned = false
        var stepsRun = 0
        var replacementSteps: [BrainStep]?

        /// The plan's steps as the checklist shows them (`onSteps`), from the first planned; `checklistBase` is where
        /// the steps running now start in it (a new screen read again replaces the rest).
        var checklist: [TaskStep] = []
        var checklistBase = 0

        /// The front window as the plan started, for the checklist to attach to.
        var window: ScreenRect?

        /// The checklist last sent was a finished one: the panel will go by itself.
        var checklistEnded = false

        init(
            request: String = "", heard: String, say: String, started: Date, placeBefore: String?,
            browser: WebBrowser? = nil, onlyPages: Bool = false
        ) {
            self.request = request
            self.heard = heard
            self.say = say
            self.started = started
            self.placeBefore = placeBefore
            self.browser = browser
            self.onlyPages = onlyPages
        }
    }

    struct BrainPending {
        var steps: [BrainStep]
        var next: Int
        var run: BrainRun
        var window: WindowInfo
        var at: Date
    }

    /// The brain takes the request in place of a fixed command that found nothing (once per utterance).
    func takeBrainRequest() -> String? {
        let request = brainTakes ? brainRequest : nil
        brainRequest = nil
        return request
    }

    /// Plans the request and runs the plan. Nil when there was no plan: the model failed or answered nonsense (already
    /// reported), or, with `onlyPages`, the plan opened no page (not reported: the caller carries on). Otherwise
    /// whether the plan ran to the end (or stopped to ask something). `onlyPages`: the request asked for a page ("open
    /// X in a new tab"), so only the steps that open one run.
    func askBrain(
        _ request: String, _ heard: String, onlyPages: Bool = false, in browser: WebBrowser? = nil,
        pointOnly: Bool = false
    ) async throws -> Bool? {
        guard let brain else { return nil }
        brainRequest = nil
        brainActivity.set(running: true)
        defer { brainActivity.set(running: false) }
        let started = ProcessInfo.processInfo.systemUptime
        func elapsed() -> Int { Int((ProcessInfo.processInfo.systemUptime - started) * 1000) }
        do {
            report(
                .info,
                brain.availability == .ready ? "Thinking…" : "Waking up the AI brain (a few seconds the first time)…",
                heard, phase: .thinking)
            let screen = try await describeScreen(request)
            trace(
                "brain: screen of \(screen.scanned) windows, \(screen.items) items, \(screen.text.utf16.count) chars "
                    + "in \(elapsed()) ms")

            let reply: String
            do {
                reply = try await complete(brain, BrainPrompt.messages(screen.text, request))
            } catch {
                if error is CancellationError && Task.isCancelled {
                    throw error
                }

                if error is CancellationError || error is BrainPlanTimeout {
                    trace("brain: no answer in time")
                    report(.warning, "The AI brain took too long. Try again, or say it another way." + fastHint, heard)
                    return nil
                }

                // The model is another process: any failure there means "no plan", never a crash here.
                trace("brain: failed (\(type(of: error)))")
                report(.warning, "The AI brain isn't working right now. Try again in a moment.", heard)
                return nil
            }

            let plan: BrainPlan
            switch BrainPlan.parse(reply) {
            case .success(let parsed):
                plan = parsed
            case .failure(let unusable):
                trace("brain: unusable reply (\(unusable.reason))")
                report(.warning, "I couldn't work out how to do that. Try saying it another way." + fastHint, heard)
                return nil
            }

            lastTiming = CommandTiming(outcome: .plan, planMs: elapsed())

            var steps = BrainPlan.tidy(plan.steps)
            var say = plan.say
            let tools = steps.map { BrainPlan.nameOf($0.tool) }.joined(separator: ", ")
            let dropped = steps.count < plan.steps.count
                ? " (\(plan.steps.count - steps.count) new-tab step dropped)"
                : ""
            trace("brain: plan [\(tools)] in \(elapsed()) ms\(dropped)")
            if pointOnly {
                // "Show me …": the plan only says where to point; none of it runs.
                return try await pointFromPlan(steps, say, heard)
            }

            if onlyPages {
                guard let pages = BrainPlan.onlyPages(steps) else {
                    // "A new GitHub tab" planned as switching to the GitHub app and clicking there: never what was
                    // asked.
                    trace("brain: the plan opens no page; not run")
                    return nil
                }

                if pages.count < steps.count {
                    // The model's sentence may describe the dropped steps ("Switched to WhatsApp and opened GitHub").
                    trace("brain: \(steps.count - pages.count) step(s) besides opening the page dropped")
                    say = ""
                }

                steps = pages
            }

            if !steps.isEmpty {
                // Windows and pages are about to change: "send" must not press Enter in a typing target left behind.
                clearPending()
                unbind()
            }

            let run = BrainRun(
                request: request, heard: heard, say: say, started: options.clock(), placeBefore: place,
                browser: browser, onlyPages: onlyPages)
            return try await runPlan(run, steps, 0, confirmedFirst: false)
        } catch is CancellationError where Task.isCancelled {
            stopFollowingFocus()
            trace("brain: stopped")
            report(.info, "Stopped.", heard)
            return false
        }
    }

    /// The model's reply, or `BrainPlanTimeout` after `ControllerOptions.brainPlanLimit` (C#'s linked token that
    /// cancels after 60 s). Fast mode asks for a shorter one.
    private func complete(_ brain: BrainModel, _ messages: [ChatTurn]) async throws -> String {
        // At most a day, which also stands for .infinity ("no limit"), so the sleep's nanoseconds stay in range.
        let limit = min(max(0, options.brainPlanLimit), 86_400)
        let fast = self.fast
        return try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                fast
                    ? try await brain.complete(messages, maxTokens: BrainPlan.fastMaxTokens)
                    : try await brain.complete(messages)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                return nil
            }

            defer { group.cancelAll() }
            guard let first = try await group.next(), let reply = first else { throw BrainPlanTimeout() }
            return reply
        }
    }

    /// "yes" after the brain asked: runs the waiting step and the rest of the plan. Nil if nothing was waiting.
    func resumeBrain(_ heard: String) async throws -> Bool? {
        guard let pending = brainPending else { return nil }
        brainPending = nil
        if options.clock().timeIntervalSince(pending.at) > Self.pendingTimeout {
            report(.info, "That waited too long, so I didn't do it. Ask again.", heard)
            return false
        }

        if !pending.window.sameWindow(desktop.foregroundWindow()) {
            report(.warning, "Focus moved to another window, so I didn't do that.", heard)
            return false
        }

        pending.run.heard = heard
        pending.run.started = options.clock()
        brainActivity.set(running: true)
        defer { brainActivity.set(running: false) }
        do {
            return try await runPlan(pending.run, pending.steps, pending.next, confirmedFirst: true)
        } catch is CancellationError where Task.isCancelled {
            stopFollowingFocus()
            trace("brain: stopped")
            report(.info, "Stopped.", heard)
            return false
        }
    }

    func runPlan(_ run: BrainRun, _ steps: [BrainStep], _ start: Int, confirmedFirst: Bool) async throws -> Bool {
        if steps.isEmpty {
            // Chat or a question about something: the answer is the whole reply.
            report(
                .success,
                run.say.isEmpty ? "I'm not sure what to do there. Try saying it another way." : run.say,
                run.heard)
            return !run.say.isEmpty
        }

        // However the plan stops (cancelled between steps, a re-read screen that threw, a return below), the
        // checklist ends, so it never stays on the screen.
        run.checklistEnded = false
        defer { endSteps(run) }
        if run.checklist.isEmpty {
            let platform = desktop.brainPlatform
            run.checklist = steps.map { TaskStep(TaskStep.title(of: $0, platform)) }
            run.checklistBase = 0
            run.window = frontWindowRect()
            sendSteps(run)
        }

        var currentSteps = steps
        var index = start
        var useConfirmedFirst = confirmedFirst
        while index < currentSteps.count {
            try Task.checkCancellation()
            if options.clock().timeIntervalSince(run.started) > Self.brainRunLimit {
                trace("brain: time limit")
                stopFollowingFocus()
                markStep(run, index, .failed)
                report(.warning, "That was taking too long, so I stopped.", run.heard)
                return false
            }

            let step = currentSteps[index]
            markStep(run, index, .running)
            let result: StepResult
            do {
                result = try await runStep(run, currentSteps, index, confirmed: useConfirmedFirst && index == start)
            } catch {
                stopFollowingFocus()
                markStep(run, index, .failed)
                throw error
            }

            useConfirmedFirst = false
            trace("brain: \(BrainPlan.nameOf(step.tool)) \(result == .notFoundOnNewScreen ? .stop : result)")
            if result == .notFoundOnNewScreen, let replacement = run.replacementSteps {
                run.replacementSteps = nil
                replaceSteps(run, from: index, with: replacement)
                currentSteps = replacement
                index = 0
                continue
            }

            if result == .stop || result == .notFoundOnNewScreen {
                stopFollowingFocus()
                markStep(run, index, .failed)
                return false
            }

            if result == .waiting {
                markStep(run, index, .waiting)
                return true
            }

            markStep(run, index, .done)

            run.stepsRun += 1
            run.lastOpenedLink = Self.stepPageLink(step)
            run.changedWindow = [.openApp, .focusWindow, .openUrl, .webSearch].contains(step.tool)

            // When the model only emitted open_app because the app wasn't on screen yet, re-scan once so a trailing
            // "and then …" action can run on the newly opened window.
            if index == currentSteps.count - 1 && currentSteps.count == 1 && step.tool == .openApp
                && Self.hasFollowUpClause(run.request),
               let continuation = try await replanRemaining(run), !continuation.isEmpty {
                replaceSteps(run, from: index + 1, with: continuation)
                currentSteps = continuation
                index = 0
                continue
            }

            index += 1
        }

        sendSteps(run, finished: true)

        // A named destination was reported by the opener, not by the model guessing which browser took the page.
        if run.browser != nil { return true }
        let moved = Self.differs(place, run.placeBefore)
        report(.success, run.say.isEmpty ? "Done." : run.say, run.heard, place: moved ? place : nil)
        return true
    }

    private static func hasFollowUpClause(_ request: String) -> Bool {
        let lower = DotNet.lowerInvariant(request)
        return DotNet.contains(lower, " and then ") || DotNet.contains(lower, " then ")
            || DotNet.contains(lower, " and ")
    }

    /// Re-scans the newly opened screen at most once per request and asks the brain for the remaining steps, capped at
    /// `BrainPlan.maxSteps - run.stepsRun`. Returns nil quietly when no brain reply is available, and in Fast mode,
    /// which plans once.
    private func replanRemaining(_ run: BrainRun) async throws -> [BrainStep]? {
        guard let brain, !fast, !run.replanned, !run.onlyPages, !run.request.isEmpty else { return nil }
        let remainingBudget = BrainPlan.maxSteps - run.stepsRun
        guard remainingBudget > 0 else { return nil }
        run.replanned = true
        let screen = try await describeScreen(run.request)
        let currentApp = desktop.foregroundWindow().map { brainAppName($0) } ?? "the app"
        let prompt = "[Already opened \(currentApp), now in front; do only the remaining step(s)] \(run.request)"
        let reply: String
        do {
            reply = try await complete(brain, BrainPrompt.messages(screen.text, prompt))
        } catch is CancellationError where Task.isCancelled {
            throw CancellationError()
        } catch {
            return nil
        }

        guard case .success(let parsed) = BrainPlan.parse(reply) else { return nil }
        var fresh = BrainPlan.tidy(parsed.steps)
        let front = desktop.foregroundWindow()
        while let first = fresh.first {
            if let front, (first.tool == .openApp || first.tool == .focusWindow),
               windowScore(Self.first(first.target, first.text), front) >= NameMatcher.partial {
                fresh.removeFirst()
                continue
            }

            if let lastLink = run.lastOpenedLink, Self.stepPageLink(first) == lastLink {
                fresh.removeFirst()
                continue
            }

            break
        }

        if fresh.count > remainingBudget {
            fresh = Array(fresh.prefix(remainingBudget))
        }

        if !parsed.say.isEmpty && !fresh.isEmpty {
            run.say = parsed.say
        }

        let tools = fresh.map { BrainPlan.nameOf($0.tool) }.joined(separator: ", ")
        trace("brain: replanned [\(tools)]")
        return fresh
    }

    private static func stepPageLink(_ step: BrainStep) -> WebLink? {
        switch step.tool {
        case .openUrl:
            return BrainSafety.normalizeUrl(first(step.target, step.text))
        case .webSearch:
            let (site, query) = step.text.isEmpty ? ("google", step.target) : (step.target, step.text)
            return query.isEmpty ? nil : BrainSafety.searchUrl(site, query).url
        default:
            return nil
        }
    }

    func runStep(_ run: BrainRun, _ steps: [BrainStep], _ index: Int, confirmed: Bool) async throws -> StepResult {
        let step = steps[index]
        let heard = run.heard
        switch step.tool {
        case .focusWindow:
            return try await brainFocus(Self.first(step.target, step.text), heard) ? .done : .stop
        case .openApp:
            return try await brainOpenApp(Self.first(step.target, step.text), heard) ? .done : .stop
        case .openUrl:
            guard let url = BrainSafety.normalizeUrl(Self.first(step.target, step.text)) else {
                report(.warning, "I only open web links (http or https).", heard)
                return .stop
            }

            return try await openPage(url, "Opening \(url.host)…", heard, last: index == steps.count - 1, in: run.browser)
        case .webSearch:
            let (site, query) = step.text.isEmpty ? ("google", step.target) : (step.target, step.text)
            if query.isEmpty {
                report(.warning, "I didn't catch what to search for.", heard)
                return .stop
            }

            let search = BrainSafety.searchUrl(site, query)
            return try await openPage(
                search.url, "Searching \(search.site) for “\(Self.short(query, 40))”…", heard,
                last: index == steps.count - 1, in: run.browser)
        case .click:
            return try await brainClick(run, steps, index, confirmed: confirmed)
        case .typeText:
            return try await brainType(run, steps, index, confirmed: confirmed)
        case .press:
            return try await brainPress(run, steps, index, confirmed: confirmed)
        case .scroll:
            guard let scrolled = desktop.foregroundWindow() else {
                report(.warning, "There's no window in front.", heard)
                return .stop
            }

            if desktop.isCommandWindow(scrolled) {
                // Page Up in a console brings back an earlier command.
                refuseCommandWindow(scrolled, typing: false, heard)
                return .stop
            }

            if !checkField(heard, nil, allowUnknown: true) {
                return .stop
            }

            let up = NetText.containsOrdinalIgnoreCase(Self.first(step.target, step.text), "up")
            try desktop.pressKeys(up ? keys.scrollUp : keys.scrollDown)
            report(.success, up ? "Scrolled up." : "Scrolled down.", heard)
            return .done
        case .ask:
            let question = Self.first(step.text, step.target, run.say)
            report(.info, question.isEmpty ? "Can you say that another way?" : question, heard)
            return .waiting
        }
    }

    /// A window from the screen by title or app name; else a tab with that name, or the app if it isn't open.
    func brainFocus(_ target: String, _ heard: String) async throws -> Bool {
        if target.isEmpty {
            report(.warning, "I didn't catch which window.", heard)
            return false
        }

        // The best score, the front-most window of those with it (C#'s OrderByDescending, then ThenBy the index).
        let scored = try await desktop.listWindows()
            .map { (window: $0.window, score: windowScore(target, $0.window)) }
            .filter { $0.score >= NameMatcher.partial }
        let found = scored.map(\.score).max().flatMap { best in scored.first { $0.score == best }?.window }
        guard let match = found else {
            if let tab = try await trySelectNamedTab(target, heard) {
                return tab
            }

            if case .found = apps.resolve(target) {
                return try await open(target, newWindow: false, heard)
            }

            report(.warning, "I couldn't find a window called “\(Self.short(target, 40))”.", heard)
            return false
        }

        if !match.sameWindow(desktop.foregroundWindow()) {
            let result = try await desktop.activateWindow(match)
            trace("brain: window \(result.success ? "activated" : "not activated")")
            if !result.success {
                report(.warning, result.message, heard)
                return false
            }
        }

        setPlace(match, placeOf(match, apps.findProfileForProcess(match.processName, match.title)))
        return true
    }

    private func windowScore(_ target: String, _ window: WindowInfo) -> Int {
        max(
            max(NameMatcher.score(target, window.title), TargetResolver.tabScore(target, window.title)),
            NameMatcher.score(target, brainAppName(window)))
    }

    func brainOpenApp(_ name: String, _ heard: String) async throws -> Bool {
        if name.isEmpty {
            report(.warning, "I didn't catch which app.", heard)
            return false
        }

        if apps.resolve(name) == .notFound, let tab = try await trySelectNamedTab(name, heard) {
            // "open YouTube" when YouTube is a tab, not an app.
            return tab
        }

        return try await open(name, newWindow: true, heard)
    }

    /// Opens the page. Steps after it act on the browser, so if the browser didn't come to the front the plan stops
    /// there rather than clicking or typing in the window that's still in front.
    func openPage(
        _ url: WebLink, _ message: String, _ heard: String, last: Bool, in browser: WebBrowser? = nil
    ) async throws -> StepResult {
        if let browser {
            return try await openWebPage(url, "Opened \(url.host) in \(browser.rawValue).", heard, in: browser)
                ? .done : .stop
        }
        let result = try await desktop.openURL(url)
        trace("brain: page \(result.success ? "opened" : "not opened")")
        if !result.success {
            report(.warning, result.message, heard)
            return .stop
        }

        guard let browser = result.window else {
            report(
                .info,
                last ? message : "Opened the page, but the browser didn't come to the front, so I stopped there.",
                heard)
            return last ? .done : .waiting
        }

        setPlace(browser, appLabel(browser, apps.findProfileForProcess(browser.processName, browser.title)))
        report(.info, message, heard)
        return .done
    }

    func brainClick(_ run: BrainRun, _ steps: [BrainStep], _ index: Int, confirmed: Bool) async throws -> StepResult {
        let name = Self.first(steps[index].target, steps[index].text)
        let heard = run.heard
        guard let window = desktop.foregroundWindow() else {
            report(.warning, "There's no window in front.", heard)
            return .stop
        }

        if name.isEmpty {
            report(.warning, "I didn't catch what to click.", heard)
            return .stop
        }

        let target = ElementTarget(name: name)
        switch try await resolveClickable(window, target, minScore: NameMatcher.partial, includeMenus: false) {
        case .single(let element):
            return try await runBrainClickElement(element, run, steps, index, window, confirmed: confirmed)
        case .ambiguous(let elements):
            offerAmbiguousElements(elements, window, name, heard)
            return .waiting
        case .noMatch:
            break
        }

        // Clicking a text box means putting the cursor in it (checked before the app's menu bar, so "Search" or "Find"
        // focuses the window's search box rather than invoking a menu command).
        let boxes = try await desktop.listTextBoxes(window)
        if case .single(let box) = TargetResolver.resolveElement(
            boxes, target, desktop.windowRect(window), minScore: NameMatcher.partial) {
            try await pointBeforeActing(box.rect, PointerCue.caption(for: box))
            let focused = try await desktop.focusTextBox(box)
            if !focused.success {
                report(.warning, focused.message, heard)
                return .stop
            }

            onHighlight?(box.rect)
            return .done
        }

        let menus = try await desktop.listMenuItems(window)
        if !menus.isEmpty {
            if desktop.isCommandWindow(window) {
                if case .noMatch = TargetResolver.resolveElement(menus, target, nil, minScore: NameMatcher.partial) {
                } else {
                    refuseCommandWindow(window, typing: false, heard)
                    return .stop
                }
            } else {
                switch TargetResolver.resolveElement(menus, target, nil, minScore: NameMatcher.partial) {
                case .single(let item):
                    return try await runBrainClickElement(item, run, steps, index, window, confirmed: confirmed)
                case .ambiguous(let items):
                    if let clipboard = items.first(where: { BrainSafety.isClipboardMenuItem($0.name) }) {
                        let label = Self.short(NameMatcher.cleanElementName(clipboard.name), 40)
                        trace("brain: refused clipboard menu item")
                        report(.warning, BrainSafety.clipboardMenuRefusal(label), heard)
                        return .stop
                    }

                    offerAmbiguousElements(items, window, name, heard)
                    return .waiting
                case .noMatch:
                    break
                }
            }
        }

        if run.changedWindow && !run.replanned && !run.onlyPages && run.stepsRun < BrainPlan.maxSteps,
           let replacement = try await replanRemaining(run), !replacement.isEmpty {
            run.replacementSteps = replacement
            return .notFoundOnNewScreen
        }

        let app = appLabel(window, apps.findProfileForProcess(window.processName, window.title))
        report(.warning, "I couldn't find “\(Self.short(name, 40))” in \(app)." + fastHint, heard)
        return .stop
    }

    private func runBrainClickElement(
        _ element: UiElement, _ run: BrainRun, _ steps: [BrainStep], _ index: Int, _ window: WindowInfo,
        confirmed: Bool
    ) async throws -> StepResult {
        let heard = run.heard
        let label = Self.short(NameMatcher.cleanElementName(element.name), 40)
        if element.role == .menuItem && desktop.isCommandWindow(window) {
            refuseCommandWindow(window, typing: false, heard)
            return .stop
        }

        if element.role == .menuItem && BrainSafety.isClipboardMenuItem(element.name) {
            trace("brain: refused clipboard menu item")
            report(.warning, BrainSafety.clipboardMenuRefusal(label), heard)
            return .stop
        }

        // After typing a message here, any click could send it. The file manager hides known extensions, so any
        // file there could be a program.
        let platform = desktop.brainPlatform
        if !confirmed
            && (TargetResolver.isDestructive(element.name) || BrainSafety.isSendLike(element.name, platform)
                || BrainSafety.runsProgram(element.name, platform)
                || BrainSafety.isShellItem(window, element.role, platform)
                || (element.role == .menuItem && BrainSafety.isCloseOrRevertMenuItem(element.name))
                || run.messageTypedIn.contains(window.handle)) {
            if !element.rect.isEmpty {
                onHighlight?(element.rect)
                pointWithoutActing(element.rect, PointerCue.caption(for: element) + "?")
            }

            return askFirst(run, steps, index, window, "Click “\(label)”?")
        }

        return try await clickVerified(element, window, label, heard) ? .done : .stop
    }

    func brainType(_ run: BrainRun, _ steps: [BrainStep], _ index: Int, confirmed: Bool) async throws -> StepResult {
        let step = steps[index]
        let heard = run.heard

        // type_text(text); some models also name the box in "target", or put the text there.
        let (boxName, text) = step.text.isEmpty ? ("", step.target) : (step.target, step.text)
        guard let window = desktop.foregroundWindow() else {
            report(.warning, "There's no window to type into.", heard)
            return .stop
        }

        if text.isEmpty {
            report(.warning, "I didn't catch what to type.", heard)
            return .stop
        }

        if desktop.isCommandWindow(window) {
            refuseCommandWindow(window, typing: true, heard)
            return .stop
        }

        let length = text.utf16.count
        if !confirmed && run.typedChars + length > BrainSafety.maxTypedWithoutAsking {
            let app = appLabel(window, apps.findProfileForProcess(window.processName, window.title))
            return askFirst(run, steps, index, window, "Type \(length) characters into \(app)?")
        }

        let profile = apps.findProfileForProcess(window.processName, window.title)
        let chosen = try await findTypingBox(window, profile, boxName, heard)
        if !chosen.found {
            return .stop
        }

        let browser = isBrowser(window, profile)
        let focus = desktop.describeFocus()
        let boxLabel = chosen.label ?? focus?.name
        if refuseTypingAt(browser, focus, boxLabel, heard) {
            return .stop
        }

        let search = BrainSafety.isSearchBox(boxLabel)
        if search && BrainSafety.isRefusedAddress(text) {
            // Search boxes that take addresses open them: a browser's new-tab page, the address bar of a browser no
            // list knows ("Search or enter address").
            trace("brain: refused an address in a search box")
            report(.warning, "I don't type web addresses into search boxes. Ask me to open the page instead.", heard)
            return .stop
        }

        if !checkField(heard, text, allowUnknown: false) {
            return .stop
        }

        forgetPhrases()
        noteSegment(try typeWithNewLines(text, profile?.newLineKeys ?? "Shift+Enter"), at: typingPlace)

        // Bound like "start typing" (without switching to typing), so "send", "scratch that" and "new line" act on it.
        target = window
        targetProfile = profile
        typedTail = Self.tail(text)
        boxHadText = false
        needsLeadingSpace = !Self.endsWithWhiteSpace(text)
        endsSentence = Self.endsWithAny(text, ".!?")
        searchField = search
        targetMultiLine = nil
        targetEmail = false
        targetChat = false
        targetCode = false
        noteTyped(text)
        placeKnown = true
        run.typedChars += length
        if !search {
            run.messageTypedIn.insert(window.handle)
        }

        let box = boxLabel.map { $0.isEmpty ? "Text box" : Self.short(NameMatcher.cleanElementName($0), 30) }
            ?? "Text box"
        setPlace(window, "\(placeOf(window, profile)) › \(box)")
        report(.success, "Typed “\(Self.short(text, 40))”.", heard, place: place)
        return .done
    }

    /// Puts the cursor where the plan types: the box it named, else whatever already takes text, else the page's main
    /// box (a known site's, the only one, or the one named like a message or search box). Returns the name of the box
    /// it chose, or nil when the cursor was already in one (the caller asks the desktop what has the focus).
    func findTypingBox(_ window: WindowInfo, _ profile: AppEntry?, _ boxName: String, _ heard: String) async throws
        -> (found: Bool, label: String?) {
        var listed: [UiElement]?
        if !boxName.isEmpty {
            let named = try await desktop.listTextBoxes(window)
            listed = named
            let resolution = TargetResolver.resolveElement(
                named, ElementTarget(name: boxName), desktop.windowRect(window), minScore: NameMatcher.partial)
            switch resolution {
            case .single(let box):
                return try await focusBox(box, heard)
            case .ambiguous(let boxes):
                return try await focusBox(boxes[0], heard)
            case .noMatch:
                break
            }
        }

        followFocus("Type here", window)
        let prepared: TextTargetResult
        do {
            prepared = try await desktop.prepareTextTarget(window, profile: profile)
        } catch {
            stopFollowingFocus()
            throw error
        }

        if !prepared.success || prepared.focusIsEditable == false {
            // Nothing took the focus to type: a box is picked below (and pointed at then), or none is.
            stopFollowingFocus()
        }

        if !prepared.success {
            report(.warning, prepared.message, heard)
            return (false, nil)
        }

        if prepared.focusIsEditable != false {
            // The caller reads the focused box's name.
            return (true, nil)
        }

        let boxes: [UiElement]
        if let listed {
            boxes = listed
        } else {
            boxes = try await desktop.listTextBoxes(window)
        }

        let browser = isBrowser(window, profile)
        let candidates = boxes.filter { !browser || !Self.isAddressBar($0) }
        var pick: UiElement?
        if let site = SiteProfile.forTitle(window.title) {
            for name in site.textBoxNames where pick == nil {
                pick = TargetResolver.sortReadingOrder(candidates.filter {
                    NameMatcher.score(name, NameMatcher.cleanElementName($0.name)) >= NameMatcher.words
                }).first
            }
        }

        if pick == nil && candidates.count == 1 {
            pick = candidates[0]
        }

        if pick == nil {
            let generic = candidates.filter { box in
                Self.genericBoxNames.contains {
                    NameMatcher.score($0, NameMatcher.cleanElementName(box.name)) >= NameMatcher.words
                }
            }
            pick = generic.count == 1 ? generic[0] : nil
        }

        guard let box = pick else {
            report(.warning, "I couldn't tell where to type. Say “start typing in the … box” first.", heard)
            return (false, nil)
        }

        return try await focusBox(box, heard)
    }

    func focusBox(_ box: UiElement, _ heard: String) async throws -> (found: Bool, label: String?) {
        try await pointBeforeActing(box.rect, PointerCue.caption(for: box))
        let focused = try await desktop.focusTextBox(box)
        if !focused.success {
            report(.warning, focused.message, heard)
            return (false, nil)
        }

        onHighlight?(box.rect)
        return (true, box.name)
    }

    /// A key the model asked for. Plans name keys the Windows way (`BrainSafety` says why). The chord is judged once
    /// (`BrainSafety.keyPress`), and only the keys judged are pressed: on the Mac its Mac chord, which the messages
    /// name, judged by the Mac's rules too. Back and forward work only in a browser there, as for the voice commands,
    /// and a key that submits is judged by the default button it would press too. Windows' maximize keys zoom the
    /// window there instead (`brainZoom`). The chords that change the tab or page are known by their Windows names, as
    /// in the C#.
    func brainPress(_ run: BrainRun, _ steps: [BrainStep], _ index: Int, confirmed: Bool) async throws -> StepResult {
        let heard = run.heard
        let platform = desktop.brainPlatform
        let named = Self.first(steps[index].target, steps[index].text)
        guard let chord = BrainSafety.normalizeChord(named) else {
            report(.warning, "I can't press “\(Self.short(named, 20))”.", heard)
            return .stop
        }

        let press = BrainSafety.keyPress(chord, platform)
        if press.zooms {
            return try await brainZoom(heard)
        }

        let shown = press.shown
        guard let toPress = press.pressable else {
            trace("brain: refused keys")
            report(.warning, "I won't press \(shown): \(press.refusal ?? "a Mac has no key for it").", heard)
            return .stop
        }

        guard let window = desktop.foregroundWindow() else {
            report(.warning, "There's no window in front.", heard)
            return .stop
        }

        if desktop.isCommandWindow(window) {
            refuseCommandWindow(window, typing: false, heard)
            return .stop
        }

        if let refusal = backForwardRefusal(toPress, platform.kind == .mac ? .mac : .windows) {
            trace("brain: back or forward refused outside a browser")
            report(.warning, refusal, heard)
            return .stop
        }

        // What Enter, Space or a letter does depends on what has the focus: a letter in a box types it.
        let submit = BrainSafety.isSubmitChord(chord)
        let character = BrainSafety.isCharacterKey(chord)
        let browser = isBrowser(window, apps.findProfileForProcess(window.processName, window.title))
        let focus = submit || character ? desktop.describeFocus() : nil
        if let focus, focus.editable, refuseTypingAt(browser, focus, focus.name, heard) {
            return .stop
        }

        if character && focus == nil && browser {
            // It could land in the address bar.
            trace("brain: refused keys, focus unknown")
            report(.warning, "I couldn't tell where \(shown) would go, so I didn't press it.", heard)
            return .stop
        }

        // On the Mac the default button's question comes first: Return presses that button even with a box focused.
        if !confirmed && submit,
           let question = defaultButtonQuestion(shown) ?? submitQuestion(run, window, shown, focus) {
            return askFirst(run, steps, index, window, question)
        }

        // On the Mac, Backspace asks unless the focus is a text box.
        let deciding = press.focusDecides ? (focus ?? desktop.describeFocus()) : focus
        if !confirmed && press.needsConfirmation(focus: deciding) {
            return askFirst(run, steps, index, window, "Press \(shown)?")
        }

        if !checkField(heard, nil, allowUnknown: true) {
            return .stop
        }

        if character, let focus, focus.editable {
            // Counted like type_text, so Enter in that box later asks first.
            run.typedChars += 1
            if !BrainSafety.isSearchBox(focus.name) {
                run.messageTypedIn.insert(window.handle)
            }
        }

        if let caption = focusCaption(for: toPress) {
            try pressFollowingFocus(toPress, caption, window)
        } else {
            try desktop.pressKeys(toPress)
        }

        forgetPhrases()
        typedTail = nil
        if Self.tabChangingChords(.windows).contains(chord) {
            unbind()
        }

        report(.success, "Pressed \(shown).", heard)
        return .done
    }

    /// Windows' maximize keys on the Mac (`BrainKeyPress.zooms`): the window in front, read as the step runs, is
    /// zoomed instead and nothing is pressed, so the checks for keys and typing don't apply, as for a click. As a step
    /// of the plan it keeps the brain's checks: the step and time limits, and after a "yes" the same window in front.
    func brainZoom(_ heard: String) async throws -> StepResult {
        guard let window = desktop.foregroundWindow() else {
            report(.warning, "There's no window in front.", heard)
            return .stop
        }

        let result = try await desktop.zoom(window)
        trace("brain: window \(result.success ? "zoomed" : "not zoomed")")
        if !result.success {
            report(.warning, result.message, heard)
            return .stop
        }

        report(.success, result.message, heard)
        return .done
    }

    /// On the Mac, Return presses the front window's default button whatever has the focus (an alert's "Erase"), so a
    /// key that submits needs a "yes" when that button sends, deletes or runs something, and when it can't be read
    /// or has no name (its title couldn't be read). Nil when it may go ahead, and always on Windows, where the C#
    /// doesn't read it. `chord` is as the messages name it.
    func defaultButtonQuestion(_ chord: String) -> String? {
        let platform = desktop.brainPlatform
        guard platform.kind == .mac else { return nil }
        let unreadable = "Press \(chord)? I can't see the window's default button."
        switch desktop.describeDefaultButton() {
        case .noButton:
            return nil
        case .unknown:
            trace("brain: default button unknown")
            return unreadable
        case .named(let name):
            let label = Self.short(DotNet.trim(NameMatcher.cleanElementName(name)), 30)
            if label.isEmpty {
                trace("brain: default button unnamed")
                return unreadable
            }

            let risky = TargetResolver.isDestructive(name) || BrainSafety.isSendLike(name, platform)
                || BrainSafety.runsProgram(name, platform)
            return risky ? "Press \(chord)? It could press “\(label)”." : nil
        }
    }

    /// Whether Enter, Space or Alt+S needs a "yes" first: after the plan typed a message in this window ("Send it?"),
    /// in any text box that isn't a search box (it may hold a draft), on a button that sends, deletes or runs
    /// something, and when what has the focus is unknown. Nil when it may go ahead. `chord` is as the messages name it.
    func submitQuestion(_ run: BrainRun, _ window: WindowInfo, _ chord: String, _ focus: FocusInfo?) -> String? {
        if run.messageTypedIn.contains(window.handle) {
            return "Send it?"
        }

        guard let focus else { return "Press \(chord)?" }
        let name = Self.short(NameMatcher.cleanElementName(focus.name), 30)
        if focus.editable {
            if BrainSafety.isSearchBox(focus.name) {
                return nil
            }

            return name.isEmpty ? "Press \(chord)?" : "Press \(chord) in “\(name)”?"
        }

        let platform = desktop.brainPlatform
        let risky = TargetResolver.isDestructive(focus.name) || BrainSafety.isSendLike(focus.name, platform)
            || BrainSafety.runsProgram(focus.name, platform)
        return risky ? "Press \(chord) on “\(name)”?" : nil
    }

    /// Typing (type_text, or a letter key into a box) goes only into the page in a browser, never into the browser's
    /// own address, search or find bar (they open file:, local and script addresses), nor into a terminal inside an
    /// app. The platform's browsers are `JarvisDesktop.brainPlatform`'s.
    func refuseTypingAt(_ browser: Bool, _ focus: FocusInfo?, _ boxLabel: String?, _ heard: String) -> Bool {
        if focus?.addressBar == true || (browser && focus?.inPage != true) {
            trace("brain: refused typing outside the page")
            report(
                .warning,
                "I only type into the page, never the browser's address bar. Ask me to open the page or search "
                    + "instead.",
                heard)
            return true
        }

        if BrainSafety.isCommandBox(boxLabel) || BrainSafety.isCommandBox(focus?.name) {
            trace("brain: refused typing in a command box")
            report(
                .warning,
                "I don't type where text runs as a command. Say “start typing” to dictate there yourself.",
                heard)
            return true
        }

        return false
    }

    /// A web browser, whether or not the app list has it (Brave, Opera, Vivaldi…), by the platform's list.
    func isBrowser(_ window: WindowInfo, _ profile: AppEntry?) -> Bool {
        profile?.addressBarKeys != nil || BrainSafety.isBrowser(window, desktop.brainPlatform)
    }

    /// Says why the brain doesn't type or press keys in this window. The C# names File Explorer; the platform's file
    /// manager is `BrainPlatform.fileManagerName` (Finder on the Mac).
    func refuseCommandWindow(_ window: WindowInfo, typing: Bool, _ heard: String) {
        trace(typing ? "brain: refused typing in a command window" : "brain: refused keys in a command window")
        let places = desktop.brainPlatform
        let fileManager = places.isFileManager(window.processName)
        let message: String
        switch (fileManager, typing) {
        case (true, true):
            message = "I don't type in \(places.fileManagerName): it can start programs. Say “start typing” to dictate "
                + "there yourself."
        case (true, false):
            message = "I don't press keys in \(places.fileManagerName): they can start programs or delete files."
        case (false, true):
            message = "I don't type into command windows. Say “start typing” to dictate there yourself."
        case (false, false):
            message = "I don't press keys in command windows."
        }

        report(.warning, message, heard)
    }

    func askFirst(_ run: BrainRun, _ steps: [BrainStep], _ index: Int, _ window: WindowInfo, _ question: String)
        -> StepResult {
        brainPending = BrainPending(steps: steps, next: index, run: run, window: window, at: options.clock())
        if mode == .command {
            // The whole wait is available for the answer.
            awakeSince = options.clock()
        }

        trace("brain: \(BrainPlan.nameOf(steps[index].tool)) waits for yes")
        report(.warning, "\(question) Say “yes” to go ahead, or “no”.", run.heard, phase: .confirming)
        return .waiting
    }

    /// The windows (front first) and, for a few of them, what can be clicked or typed into: the screen text the model
    /// plans from. Never logged. The C# reads the chosen windows at once; here they're read one after the other, in
    /// the same order. Fast mode reads less (`ScreenSummary.Limits.fast`), and the menu bar only when the request
    /// names a menu.
    func describeScreen(_ request: String) async throws -> (text: String, scanned: Int, items: Int) {
        let limits: ScreenSummary.Limits = fast ? .fast : .accurate
        let readsMenus = !fast || ScreenSummary.namesMenu(request)
        let listed = try await desktop.listWindows()
        var windows = Array(listed.prefix(limits.maxWindows))
        if windows.isEmpty, let front = desktop.foregroundWindow() {
            // Platforms without a window list: at least the window in front.
            windows.append(DesktopWindow(window: front, show: .normal, rect: desktop.windowRect(front)))
        }

        let toScan = ScreenSummary.chooseWindowsToScan(windows, request, limits: limits) { brainAppName($0) }
        let frontHandle = windows.first?.window.handle
        var items: [Int: [UiElement]] = [:]
        for scanned in toScan {
            let clickable = try await desktop.listClickable(scanned.window)
            let boxes = try await desktop.listTextBoxes(scanned.window)
            let menus = readsMenus && scanned.window.handle == frontHandle && !desktop.isCommandWindow(scanned.window)
                ? try await desktop.listMenuItems(scanned.window)
                : []
            items[scanned.window.handle] = clickable + boxes + menus
        }

        let text = ScreenSummary.format(windows, items, request, limits: limits) { brainAppName($0) }
        return (text, toScan.count, items.values.reduce(0) { $0 + $1.count })
    }

    func brainAppName(_ window: WindowInfo) -> String {
        appLabel(window, apps.findProfileForProcess(window.processName, window.title))
    }

    static func first(_ values: String...) -> String { values.first { !$0.isEmpty } ?? "" }

    /// `a != b` for C#'s strings: ordinal, nil only equal to nil.
    private static func differs(_ a: String?, _ b: String?) -> Bool {
        switch (a, b) {
        case (nil, nil): return false
        case let (x?, y?): return !DotNet.ordinalEquals(x, y)
        default: return true
        }
    }
}

/// The model gave no answer within `ControllerOptions.brainPlanLimit`.
struct BrainPlanTimeout: Error {}
