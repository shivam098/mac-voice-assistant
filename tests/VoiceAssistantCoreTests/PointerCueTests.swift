import Foundation
import ThumbFreeCore
import XCTest
@testable import VoiceAssistantCore

private let mail = WindowInfo(handle: 40, processId: 4, processName: "mail", title: "New Message")
private let browser = WindowInfo(handle: 60, processId: 6, processName: "browser", title: "Docs - Browser")
private let notepad = WindowInfo(handle: 50, processId: 5, processName: "notepad", title: "Untitled - Notepad")

private func box(_ x: Double, _ y: Double, _ width: Double = 120, _ height: Double = 30) -> ScreenRect {
    ScreenRect(x: x, y: y, width: width, height: height)
}

private let dontSave = UiElement(id: 1, name: "Don't Save", role: .button, rect: box(400, 300))
private let cancel = UiElement(id: 2, name: "Cancel", role: .button, rect: box(530, 300))
private let docs = UiElement(id: 3, name: "Docs", role: .link, rect: box(20, 80, 60, 20))
private let archive = UiElement(id: 4, name: "Archive", role: .button, rect: box(700, 40, 80, 24))
private let discard = UiElement(id: 5, name: "Delete draft", role: .button, rect: box(800, 40, 90, 24))
private let saveMenu = UiElement(id: 6, name: "Save As…", role: .menuItem, rect: box(30, 2, 60, 20))
private let subject = UiElement(id: 7, name: "Subject", role: .textBox, rect: box(100, 160, 600, 24))

/// A desktop with Mail's new message in front: what's clicked, focused and opened goes into `log`, as do the pointer
/// cues (`cue:…`), so their order can be checked.
private final class CueDesktop: JarvisDesktop {
    var foreground: WindowInfo? = mail
    private let lock = NSLock()
    private var entries: [String] = []
    private var focusedRect: ScreenRect?
    private var delay: TimeInterval?
    private var movesAt: TimeInterval?
    private var movesTo: ScreenRect?
    private var slow: TimeInterval = 0
    private var reads = 0

    /// How long each read of the focus after the first takes (Accessibility waiting on the app).
    var slowReads: TimeInterval {
        get { lock.withLock { slow } }
        set { lock.withLock { slow = newValue } }
    }

    /// How long listing what can be clicked takes.
    var listDelay: TimeInterval = 0

    /// What `prepareTextTarget` says: whether the focus takes text, or that the task was cancelled.
    var focusIsEditable: Bool? = true
    var prepareThrows = false

    /// What happened, in order; the pointer's cues come from another task after keys.
    var log: [String] { lock.withLock { entries } }

    func record(_ entry: String) { lock.withLock { entries.append(entry) } }

    /// The focused element's frame now, and where the next keys move it (after `delay` seconds; nil: nowhere, so
    /// nothing has the focus then).
    func focus(_ now: ScreenRect?, keysMoveItTo next: ScreenRect?, after delay: TimeInterval = 0) {
        lock.withLock {
            focusedRect = now
            movesTo = next
            self.delay = delay
            movesAt = nil
        }
    }

    func focusedFrame() -> ScreenRect? {
        let wait: TimeInterval = lock.withLock {
            reads += 1
            return reads > 1 ? slow : 0
        }

        if wait > 0 {
            Thread.sleep(forTimeInterval: wait)
        }

        return lock.withLock {
            if let at = movesAt, ProcessInfo.processInfo.systemUptime >= at {
                focusedRect = movesTo
                movesAt = nil
            }

            return focusedRect
        }
    }
    var clickable: [Int: [UiElement]] = [mail.handle: [dontSave, cancel, docs, archive, discard]]
    var boxes: [Int: [UiElement]] = [mail.handle: [subject]]
    var menus: [UiElement] = [saveMenu]
    /// Runs as each click happens (a test cancels the plan there).
    var onClick: (() -> Void)?
    var brainPlatform: BrainPlatform { .windows }

    func foregroundWindow() -> WindowInfo? { foreground }

    func openOrActivate(_ app: AppEntry, newWindow: Bool) async throws -> DesktopResult {
        record("open:\(app.name)")
        foreground = notepad
        return .ok("ok", window: notepad)
    }

    func prepareTextTarget(_ window: WindowInfo, profile: AppEntry?) async throws -> TextTargetResult {
        moveFocusNow()
        if prepareThrows {
            throw CancellationError()
        }

        return TextTargetResult(success: true, message: "", hasTrailingText: false, focusIsEditable: focusIsEditable)
    }

    func focusSearchBox(_ window: WindowInfo) async throws -> TextTargetResult {
        TextTargetResult(success: true, message: "")
    }

    func checkFocusedField() -> AssistantFieldCheck { .safe }

    func focusedTextEndsWithNonWhitespace() -> Bool? { false }

    func typeText(_ text: String) throws { record("type:\(text)") }

    func pressKeys(_ chord: String) throws {
        record("keys:\(chord)")
        moveFocusNow()
    }

    /// Keys, or the app's text area being focused, move the focus as `focus(_:keysMoveItTo:after:)` said.
    private func moveFocusNow() {
        lock.withLock {
            // The focus moves `delay` seconds after the keys.
            if let delay {
                movesAt = ProcessInfo.processInfo.systemUptime + delay
                self.delay = nil
            }
        }
    }

    func backspace(_ count: Int) throws {}

    func windowRect(_ window: WindowInfo) -> ScreenRect? { ScreenRect(x: 0, y: 0, width: 1000, height: 700) }

    func listClickable(_ window: WindowInfo) async throws -> [UiElement] {
        if listDelay > 0 {
            try await Task.sleep(nanoseconds: UInt64(listDelay * 1_000_000_000))
        }

        return clickable[window.handle] ?? []
    }

    func listMenuItems(_ window: WindowInfo) async throws -> [UiElement] { window.handle == mail.handle ? menus : [] }

    func listTextBoxes(_ window: WindowInfo) async throws -> [UiElement] { boxes[window.handle] ?? [] }

    func click(_ element: UiElement) async throws -> DesktopResult {
        record("click:\(element.id)")
        onClick?()
        return .ok("ok")
    }

    func focusTextBox(_ box: UiElement) async throws -> TextTargetResult {
        record("focus:\(box.id)")
        return TextTargetResult(success: true, message: "", hasTrailingText: false, focusIsEditable: true)
    }
}

/// A model that answers with the queued plans.
private final class PlanBrain: BrainModel, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String] = []
    var availability = BrainAvailability.ready

    func enqueue(_ reply: String) { lock.withLock { replies.append(reply) } }

    func complete(_ messages: [ChatTurn]) async throws -> String {
        try lock.withLock {
            guard !replies.isEmpty else { throw CancellationError() }
            return replies.removeFirst()
        }
    }
}

/// What Jarvis shows of what it does: the pointer's target and caption before each action (`onPointer`), "show me"
/// requests that only point (their grammar too), and the steps of a task with several (`onSteps`).
final class PointerCueTests: XCTestCase {
    private var desktop: CueDesktop!
    private var controller: InteractionController!
    private var statuses: StatusLog!
    private var cues: LockedCues!
    private var steps: Recorder<StepChecklist>!
    private var brain: PlanBrain!
    private let parser = CommandParser()

    override func setUp() {
        super.setUp()
        desktop = CueDesktop()
        controller = makeController()
    }

    private func makeController(lead: TimeInterval = 0, brain withBrain: Bool = false) -> InteractionController {
        let notepadApp = AppEntry(name: "Notepad", launch: "notepad.exe", processNames: ["notepad"])
        let browserApp = AppEntry(
            name: "Browser", launch: "browser", processNames: ["browser"], searchKeys: "Cmd+L", addressBarKeys: "Cmd+L")
        let controller = InteractionController(
            desktop, AppCatalog([notepadApp, browserApp]), CommandParser(keys: .mac),
            options: ControllerOptions(wakeWordEnabled: false, pointerLead: lead))
        statuses = StatusLog()
        cues = LockedCues()
        steps = Recorder<StepChecklist>()
        controller.onStatus = statuses.add
        controller.onPointer = { [desktop, cues] cue in
            desktop?.record("cue:\(cue.caption)")
            cues?.add(cue)
        }
        controller.onSteps = steps.add
        if withBrain {
            brain = PlanBrain()
            controller.brain = brain
        }

        controller.setListening(true)
        return controller
    }

    private func say(_ text: String) async throws {
        try await controller.handleTranscript(text, 0.9)
    }

    private func point(_ heard: String, mode: InteractionMode = .command) -> VoiceCommand? {
        let commands = parser.parse(heard, mode).commands
        return commands.count == 1 && commands[0].kind == .pointTo ? commands[0] : nil
    }

    // MARK: The grammar

    func testShowMeQuestionsPointAtTheControlNamed() {
        let cases = [
            ("Where is the Save button?", "save"), ("Where's Don't Save?", "dont save"),
            ("Show me where the subject field is.", "subject"), ("Point to Archive.", "archive"),
            ("Point at the send button", "send"), ("Show me the Send button.", "send"),
            ("Can you show me the archive icon please", "archive"), ("How do I save this file?", "save"),
            ("How do I click Don't Save?", "dont save"), ("Show me how to archive this email.", "archive"),
            ("Where can I find the Docs link?", "docs"), ("Hey Jarvis, where is the Cancel button?", "cancel"),
        ]
        for (heard, name) in cases {
            XCTAssertEqual(point(heard)?.target?.name, name, heard)
        }

        XCTAssertTrue(CommandParser.isHowQuestion(point("How do I save this file?")?.argument ?? ""))
        XCTAssertFalse(CommandParser.isHowQuestion(point("Where is the Save button?")?.argument ?? ""))
        XCTAssertEqual(point("Where is the second Reply button on the left?")?.target,
                       ElementTarget(name: "reply", region: .left, ordinal: 2))
    }

    func testShowMeDoesNotStealOtherCommands() {
        let board = parser.parse("Show me my reminders.", .command).commands
        XCTAssertEqual(board.map(\.kind), [.board])
        XCTAssertEqual(parser.parse("Show the board.", .command).commands.map(\.kind), [.board])
        XCTAssertEqual(parser.parse("Show me Notepad.", .command).commands, [VoiceCommand(.switchToApp, "notepad")])
        XCTAssertEqual(parser.parse("Show me the numbers.", .command).commands, [VoiceCommand(.showNumbers)])
        XCTAssertEqual(parser.parse("Show me the second tab.", .command).commands.map(\.kind), [.selectTab])
        XCTAssertNil(point("Show me what was above."))
        XCTAssertNil(point("How do I"))

        // While typing, only after the wake word.
        let typed = parser.parse("Where is the Save button?", .dictation)
        XCTAssertEqual(typed.commands, [])
        XCTAssertEqual(typed.dictationText, "Where is the Save button?")
        XCTAssertNotNil(point("Hey Jarvis, where is the Save button?", mode: .dictation))
    }

    // MARK: The pointer before actions

    func testAClickFliesThePointerThereFirst() async throws {
        try await say("Click Cancel.")
        XCTAssertEqual(desktop.log, ["cue:Click “Cancel”", "click:2"])
        XCTAssertEqual(cues.all, [PointerCue(rect: cancel.rect, caption: "Click “Cancel”", intent: .act)])
    }

    func testCaptionsSayWhatJarvisDoes() async throws {
        try await say("Click Docs.")
        try await say("Click Save As.")
        try await say("Start typing in the subject box.")
        XCTAssertEqual(cues.all.map(\.caption), ["Open “Docs”", "Choose “Save As…”", "Type in “Subject”"])
        XCTAssertEqual(cues.all.map(\.rect), [docs.rect, saveMenu.rect, subject.rect])
        XCTAssertEqual(desktop.log, ["cue:Open “Docs”", "click:3", "cue:Choose “Save As…”", "click:6",
                                     "cue:Type in “Subject”", "focus:7"])
    }

    func testAClickWaitingForYesOnlyPoints() async throws {
        try await say("Click delete draft.")
        XCTAssertEqual(desktop.log, ["cue:Click “Delete draft”?"])
        XCTAssertEqual(cues.all.last?.intent, .show)
        XCTAssertEqual(statuses.last?.kind, .warning)
        XCTAssertEqual(statuses.last?.phase, .confirming, "waiting for yes, not a failure")
        try await say("Yes.")
        XCTAssertEqual(desktop.log.suffix(2), ["cue:Click “Delete draft”", "click:5"])
        XCTAssertEqual(cues.all.last?.intent, .act)
    }

    func testThePointerHoldsTheActionBackOnlyBriefly() async throws {
        controller = makeController(lead: 10)
        let started = Date()
        try await say("Click Cancel.")
        XCTAssertEqual(desktop.log, ["cue:Click “Cancel”", "click:2"])
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "the lead is capped at 150 ms")
        XCTAssertEqual(InteractionController.maxPointerLead, 0.15)
    }

    func testNoPointerForAControlWithoutAPlace() async throws {
        desktop.clickable[mail.handle] = [UiElement(id: 9, name: "Send", role: .button, rect: box(0, 0, 0, 0))]
        try await say("Click send.")
        XCTAssertEqual(desktop.log, ["click:9"])
    }

    // MARK: The pointer after keys that move the focus

    private let page = ScreenRect(x: 0, y: 0, width: 1000, height: 700)
    private let addressBar = ScreenRect(x: 200, y: 40, width: 500, height: 28)

    /// Waits up to a second for the pointer's cues to reach `count`.
    private func cuesAfterKeys(_ count: Int = 1) async throws -> [PointerCue] {
        for _ in 0..<50 where cues.all.count < count {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        return cues.all
    }

    func testTheAddressBarCommandPointsWhereTheKeysMovedTheFocus() async throws {
        desktop.foreground = browser
        desktop.focus(page, keysMoveItTo: addressBar)
        try await say("Go to the address bar.")
        XCTAssertEqual(statuses.last?.kind, .success)
        let shown = try await cuesAfterKeys()
        XCTAssertEqual(
            shown, [PointerCue(rect: addressBar, caption: "Go to the address bar", intent: .act, followsFocus: true)])
        XCTAssertEqual(desktop.log, ["keys:Cmd+L", "cue:Go to the address bar"], "the keys first, then the pointer")
    }

    func testThePointerFollowsTheKeysWithoutHoldingThemBack() async throws {
        desktop.foreground = browser
        desktop.focus(page, keysMoveItTo: addressBar, after: 0.12)
        let started = ProcessInfo.processInfo.systemUptime
        try await say("New tab.")
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 0.1, "the command didn't wait for the focus")
        XCTAssertEqual(desktop.log, ["keys:Cmd+T"])
        XCTAssertEqual(statuses.last?.message, "Pressed Cmd+T.")
        let shown = try await cuesAfterKeys()
        XCTAssertEqual(shown.map(\.caption), ["New tab"])
        XCTAssertEqual(shown.map(\.rect), [addressBar])
    }

    func testNothingShowsWithoutATarget() async throws {
        desktop.foreground = browser
        // Keys with nowhere to point: scrolling, closing a tab.
        desktop.focus(page, keysMoveItTo: addressBar)
        try await say("Scroll down.")
        try await say("Close the tab.")
        // The focus didn't move, went nowhere, moved onto the whole page, or moved too late.
        desktop.focus(addressBar, keysMoveItTo: addressBar)
        try await say("New tab.")
        desktop.focus(addressBar, keysMoveItTo: ScreenRect(x: 0, y: 0, width: 990, height: 690))
        try await say("New tab.")
        desktop.focus(page, keysMoveItTo: addressBar, after: 0.5)
        try await say("New tab.")
        desktop.focus(page, keysMoveItTo: nil)
        try await say("Go to the address bar.")
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(cues.all, [])
        XCTAssertEqual(desktop.log.filter { $0.hasPrefix("keys:") }.count, 6)
    }

    func testAFocusThatWasThereAlreadyIsPointedAtOnceTheWaitIsOver() async throws {
        desktop.foreground = browser
        desktop.focus(addressBar, keysMoveItTo: addressBar)
        let started = ProcessInfo.processInfo.systemUptime
        try await say("Go to the address bar.")
        let shown = try await cuesAfterKeys()
        XCTAssertEqual(shown.map(\.rect), [addressBar])
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 0.6)
    }

    func testStartTypingPointsAtTheBoxTheAppFocused() async throws {
        // As an app does, a moment after it's asked.
        desktop.focus(page, keysMoveItTo: subject.rect, after: 0.03)
        try await say("Start typing.")
        XCTAssertEqual(controller.mode, .dictation)
        let shown = try await cuesAfterKeys()
        XCTAssertEqual(shown, [PointerCue(rect: subject.rect, caption: "Type here", intent: .act, followsFocus: true)])
    }

    func testTheBrainsFindKeysGetThePointerToo() async throws {
        controller = makeController(brain: true)
        desktop.focus(page, keysMoveItTo: ScreenRect(x: 600, y: 60, width: 220, height: 24), after: 0.03)
        brain.enqueue(planReply("", [("press", "Ctrl+F", "")]))
        try await say("Find something on this page.")
        XCTAssertEqual(desktop.log.first, "keys:Ctrl+F")
        let shown = try await cuesAfterKeys()
        XCTAssertEqual(shown.map(\.caption), ["Find"])
    }

    /// A read of the focus can take a while: a follow that ended meanwhile (the next step clicked) sends nothing, so
    /// the pointer never jumps back from the click to where the keys went.
    func testAFollowEndedDuringASlowReadSendsNothing() async throws {
        controller = makeController(brain: true)
        desktop.slowReads = 0.15
        desktop.listDelay = 0.08
        desktop.focus(page, keysMoveItTo: addressBar)
        brain.enqueue(planReply("", [("press", "Tab", ""), ("click", "Cancel", "")]))
        try await say("Tab to the next field, then cancel.")
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(desktop.log, ["keys:Tab", "cue:Click “Cancel”", "click:2"])
        XCTAssertEqual(cues.all.map(\.caption), ["Click “Cancel”"])
    }

    func testACancelledStartTypingPointsNowhere() async throws {
        desktop.focus(page, keysMoveItTo: subject.rect)
        desktop.prepareThrows = true
        do {
            try await say("Start typing.")
            XCTFail("the cancellation goes through")
        } catch is CancellationError {}

        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(cues.all, [])
    }

    func testEscAfterKeysDropsTheirPointer() async throws {
        desktop.foreground = browser
        desktop.focus(page, keysMoveItTo: addressBar, after: 0.1)
        try await say("New tab.")
        controller.dropFocusPointer()
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(cues.all, [])
    }

    /// Keys sent after Esc (the command's task is cancelled, but the keys were on their way) get no pointer.
    func testKeysAfterEscGetNoPointer() async throws {
        desktop.foreground = browser
        // The cursor is in the address bar already: a live follow would point there at the end of its wait.
        desktop.focus(addressBar, keysMoveItTo: addressBar)
        let command = Task { [controller] in
            withUnsafeCurrentTask { $0?.cancel() }
            controller!.followFocus("Go to the address bar", browser, alreadyThere: true)
        }
        await command.value
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(cues.all, [])
    }

    /// When nothing took the focus to type, "start typing" picks the box itself (and points at it then) or asks
    /// which: the old focus, unchanged, is never pointed at as "Type here".
    func testStartTypingWithoutATextFocusPointsOnlyAtTheBoxItPicks() async throws {
        desktop.foreground = browser
        desktop.focusIsEditable = false
        desktop.focus(addressBar, keysMoveItTo: addressBar)
        desktop.boxes[browser.handle] = [subject]
        try await say("Start typing.")
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(cues.all.map(\.caption), ["Type in “Subject”"])

        try await say("Stop typing.")
        desktop.boxes[browser.handle] = [subject, UiElement(id: 8, name: "Body", role: .textBox, rect: box(100, 220, 600, 200))]
        try await say("Start typing.")
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(cues.all.map(\.caption), ["Type in “Subject”"], "“Which box?” points nowhere")
        XCTAssertEqual(statuses.last?.message, "Which box? Say the number.")
    }

    func testAClickRightAfterKeysReplacesTheirPointer() async throws {
        desktop.foreground = browser
        desktop.clickable[browser.handle] = [cancel]
        desktop.focus(page, keysMoveItTo: addressBar, after: 0.1)
        try await say("New tab.")
        try await say("Click Cancel.")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(cues.all.map(\.caption), ["Click “Cancel”"])
    }

    // MARK: Show me

    func testShowMePointsWithoutClicking() async throws {
        try await say("Where is the Don't Save button?")
        XCTAssertEqual(desktop.log, ["cue:Click “Don't Save”"])
        XCTAssertEqual(cues.all.last?.intent, .show)
        XCTAssertEqual(cues.all.last?.hold, 3)
        XCTAssertEqual(statuses.last?.kind, .success)
        XCTAssertEqual(statuses.last?.phase, .pointing)
        XCTAssertEqual(statuses.last?.message, "Click “Don't Save” — I'm pointing at it.")
    }

    func testShowMeFindsTextBoxesAndMenuItemsToo() async throws {
        try await say("Show me where the subject field is.")
        XCTAssertEqual(cues.all.last?.caption, "Type in “Subject”")
        desktop.menus = [UiElement(id: 8, name: "Export as PDF…", role: .menuItem, rect: box(0, 0, 0, 0))]
        try await say("How do I export as PDF?")
        XCTAssertEqual(cues.all.count, 1, "a closed menu has no place to point at")
        XCTAssertEqual(statuses.last?.message, "Choose “Export as PDF…” in the menu bar.")
        XCTAssertEqual(desktop.log, ["cue:Type in “Subject”"], "nothing is clicked or focused")
    }

    func testShowMeSaysSoWhenNothingMatches() async throws {
        try await say("Where is the Publish button?")
        XCTAssertEqual(desktop.log, [])
        XCTAssertEqual(statuses.last?.kind, .warning)
        XCTAssertEqual(statuses.last?.message, "I couldn't find “publish” on this screen.")
    }

    func testShowMeAsksTheBrainWhenTheNameIsntOnScreen() async throws {
        controller = makeController(brain: true)
        brain.enqueue(planReply("Archive it with this button.", [("click", "Archive", "")]))
        try await say("How do I get rid of this email?")
        XCTAssertEqual(statuses.all.first { $0.message == "Thinking…" }?.phase, .thinking)
        XCTAssertEqual(desktop.log, ["cue:Click “Archive”"], "the plan only points")
        XCTAssertEqual(statuses.last?.message, "Archive it with this button.")
        XCTAssertEqual(statuses.last?.phase, .pointing)

        brain.enqueue(planReply("", [("click", "Publish", "")]))
        try await say("How do I publish this?")
        XCTAssertEqual(statuses.last?.message, "I couldn't find that on this screen.")
        XCTAssertEqual(desktop.log.count, 1)
    }

    // MARK: Steps

    func testAPlanShowsItsStepsAsTheyRun() async throws {
        controller = makeController(brain: true)
        brain.enqueue(planReply("Archived.", [("click", "Cancel", ""), ("click", "Archive", "")]))
        try await say("Cancel that and archive the email.")
        XCTAssertEqual(desktop.log, ["cue:Click “Cancel”", "click:2", "cue:Click “Archive”", "click:4"])
        XCTAssertEqual(steps.all.map { $0.steps.map(\.state) }, [
            [.pending, .pending], [.running, .pending], [.done, .pending], [.done, .running], [.done, .done],
            [.done, .done],
        ])
        XCTAssertEqual(steps.all.last?.steps.map(\.title), ["Click “Cancel”", "Click “Archive”"])
        XCTAssertEqual(steps.all.map(\.finished), [false, false, false, false, false, true])
        XCTAssertEqual(steps.all.first?.window, ScreenRect(x: 0, y: 0, width: 1000, height: 700))
    }

    func testAFailedStepIsMarkedAndEndsTheChecklist() async throws {
        controller = makeController(brain: true)
        brain.enqueue(planReply("", [("click", "Cancel", ""), ("click", "Publish", ""), ("click", "Archive", "")]))
        try await say("Cancel, publish and archive it.")
        let last = try XCTUnwrap(steps.all.last)
        XCTAssertTrue(last.finished)
        XCTAssertEqual(last.steps.map(\.state), [.done, .failed, .pending])
        XCTAssertEqual(desktop.log, ["cue:Click “Cancel”", "click:2"])
    }

    func testAPlanCancelledBetweenStepsStillEndsItsChecklist() async throws {
        controller = makeController(brain: true)
        brain.enqueue(planReply("", [("click", "Cancel", ""), ("click", "Archive", "")]))
        desktop.onClick = { cancelCurrentTask() }
        let request = Task { try await self.say("Cancel that and archive the email.") }
        try await request.value
        XCTAssertEqual(desktop.log, ["cue:Click “Cancel”", "click:2"])
        XCTAssertEqual(statuses.last?.message, "Stopped.")
        let last = try XCTUnwrap(steps.all.last)
        XCTAssertTrue(last.finished, "so the checklist goes")
        XCTAssertEqual(last.steps.map(\.state), [.done, .failed])
    }

    func testAPlanCancelledAfterYesStillEndsItsChecklist() async throws {
        controller = makeController(brain: true)
        brain.enqueue(planReply("", [("click", "Cancel", ""), ("click", "Delete draft", ""), ("click", "Archive", "")]))
        try await say("Cancel, delete the draft and archive it.")
        XCTAssertEqual(statuses.last?.phase, .confirming)
        XCTAssertEqual(steps.all.last?.steps.map(\.state), [.done, .waiting, .pending])
        XCTAssertEqual(steps.all.last?.finished, true)

        desktop.onClick = { cancelCurrentTask() }
        let yes = Task { try await self.say("Yes.") }
        try await yes.value
        XCTAssertEqual(desktop.log.suffix(1), ["click:5"])
        let last = try XCTUnwrap(steps.all.last)
        XCTAssertTrue(last.finished)
        XCTAssertEqual(last.steps.map(\.state), [.done, .done, .failed])
    }

    func testAOneStepPlanHasNoChecklist() async throws {
        controller = makeController(brain: true)
        brain.enqueue(planReply("", [("click", "Archive", "")]))
        try await say("Archive the email.")
        XCTAssertEqual(steps.all, [])
    }

    func testChainedCommandsShowTheirSteps() async throws {
        try await say("Open Notepad and start typing.")
        XCTAssertEqual(steps.all.last?.steps, [TaskStep("Open “notepad”", .done), TaskStep("Start typing", .done)])
        XCTAssertEqual(steps.all.last?.finished, true)
        XCTAssertEqual(steps.all.first?.steps.map(\.state), [.pending, .pending])
    }

    func testAvatarRequestsGetThePointerToo() async throws {
        let outcome = try await controller.runAvatarRequest("click cancel", plan: false)
        XCTAssertEqual(outcome, .done("Clicked “Cancel”."))
        XCTAssertEqual(desktop.log, ["cue:Click “Cancel”", "click:2"])
    }
}

/// The pointer's cues, from the controller's task or from the task following the focus.
private final class LockedCues: @unchecked Sendable {
    private let lock = NSLock()
    private var cues: [PointerCue] = []

    var all: [PointerCue] { lock.withLock { cues } }

    func add(_ cue: PointerCue) { lock.withLock { cues.append(cue) } }
}
