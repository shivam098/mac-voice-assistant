import Foundation
import ThumbFreeCore
import XCTest
@testable import VoiceAssistantCore

private let screen = ScreenRect(x: 0, y: 0, width: 1920, height: 1040)

/// A rectangle, as BrainTests' `R(x, y, w, h)` (its width defaults to 300).
private func r(_ x: Double, _ y: Double, _ width: Double = 300, _ height: Double = 30) -> ScreenRect {
    ScreenRect(x: x, y: y, width: width, height: height)
}

private let mrBeast = UiElement(
    id: 104, name: "I Survived 50 Hours In Antarctica - MrBeast - 98M views", role: .link, rect: r(200, 200))

private let youTubeHome = [
    UiElement(id: 101, name: "Home", role: .link, rect: r(10, 100, 100)),
    UiElement(id: 102, name: "Shorts", role: .link, rect: r(10, 140, 100)),
    UiElement(id: 103, name: "Search", role: .button, rect: r(700, 20, 40)),
    mrBeast,
    UiElement(id: 105, name: "Why Is This Bridge Twisted? - Veritasium - 4.1M views", role: .link, rect: r(520, 200)),
]

private let youTubeSearchBox = UiElement(id: 110, name: "Search", role: .textBox, rect: r(300, 20, 390))

/// BrainTests.cs's model: it answers with the queued replies, throws, or waits until cancelled, and keeps the
/// conversations it was given.
private final class FakeBrain: BrainModel, @unchecked Sendable {
    private struct NoReply: Error {}

    private let lock = NSLock()
    private var replies: [String] = []
    private var received: [[ChatTurn]] = []
    private var limits: [Int?] = []
    private var preparedCount = 0
    private var failure: Error?
    private var hangs = false

    var availability = BrainAvailability.ready

    /// What `complete` throws (C#'s `Throw`).
    var error: Error? {
        get { locked { failure } }
        set { locked { failure = newValue } }
    }

    /// `complete` waits until its task is cancelled (C#'s `Hang`).
    var hang: Bool {
        get { locked { hangs } }
        set { locked { hangs = newValue } }
    }

    var calls: [[ChatTurn]] { locked { received } }

    /// Each request's reply limit: nil for `complete`'s own.
    var maxTokens: [Int?] { locked { limits } }

    func complete(_ messages: [ChatTurn], maxTokens: Int) async throws -> String {
        locked { limits.append(maxTokens) }
        return try await reply(messages)
    }

    var lastRequest: String { calls.last?.last?.content ?? "" }

    var prepared: Int { locked { preparedCount } }

    func enqueue(_ reply: String) {
        locked { replies.append(reply) }
    }

    func prepare() {
        locked { preparedCount += 1 }
    }

    func complete(_ messages: [ChatTurn]) async throws -> String {
        locked { limits.append(nil) }
        return try await reply(messages)
    }

    private func reply(_ messages: [ChatTurn]) async throws -> String {
        let (waits, failing) = begin(messages)
        if waits {
            try await Task.sleep(nanoseconds: 3_600_000_000_000)
        }

        if let failing {
            throw failing
        }

        guard let reply = nextReply() else { throw NoReply() }
        return reply
    }

    private func begin(_ messages: [ChatTurn]) -> (Bool, Error?) {
        locked {
            received.append(messages)
            return (hangs, failure)
        }
    }

    private func nextReply() -> String? {
        locked { replies.isEmpty ? nil : replies.removeFirst() }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

/// BrainTests.cs's desktop: windows, their elements and text boxes, tabs, apps, and what has the focus.
private final class BrainDesktop: JarvisDesktop {
    let brainPlatform: BrainPlatform

    /// The browser that comes to the front when a page opens.
    let browser: WindowInfo
    var windows: [DesktopWindow] = []
    var foreground: WindowInfo?
    var actions: [String] = []
    var clickable: [Int: [UiElement]] = [:]
    var menuItems: [Int: [UiElement]] = [:]
    var boxes: [Int: [UiElement]] = [:]
    var apps: [String: WindowInfo] = [:]
    var tabs: [BrowserTab] = []
    var focusedName: String?

    /// Overrides whether the focused control takes text (otherwise: a box was focused, or the window has none).
    var focusEditable: Bool?
    var pageComesToFront = true
    var onActivate: (() -> Void)?

    /// Boxes that are the browser's own rather than the page's: its address bar, in any language.
    var browserBars: Set<String> = ["Address and search bar", "Adress- und Suchleiste"]

    /// The front window's default button (none, as in the C# tests, unless a test sets one).
    var defaultButton = DefaultButtonInfo.noButton

    /// Apps' names by process, as the Mac desktop reports them.
    var appNames: [String: String] = [:]

    /// Why zooming the window in front fails; nil: it fills the screen.
    var zoomFailure: String?

    init(_ platform: BrainPlatform, browser: WindowInfo) {
        brainPlatform = platform
        self.browser = browser
    }

    func listTabs() async throws -> [BrowserTab] { tabs }

    func selectTab(_ tab: BrowserTab) async throws -> DesktopResult {
        actions.append("tab:\(tab.id)")
        foreground = tab.window
        return .ok("ok", window: tab.window)
    }

    func foregroundWindow() -> WindowInfo? { foreground }

    func openOrActivate(_ app: AppEntry, newWindow: Bool) async throws -> DesktopResult {
        actions.append("open:\(app.name)")
        foreground = apps[app.name]
        if let opened = foreground {
            windows.removeAll { $0.window.handle == opened.handle }
            windows.insert(DesktopWindow(window: opened, show: .normal, rect: screen, workArea: screen), at: 0)
        }

        return .ok("ok", window: foreground)
    }

    func prepareTextTarget(_ window: WindowInfo, profile: AppEntry?) async throws -> TextTargetResult {
        let editable = focusEditable ?? (boxes[window.handle] == nil || focusedName != nil)
        return TextTargetResult(success: true, message: "", hasTrailingText: false, focusIsEditable: editable)
    }

    func focusSearchBox(_ window: WindowInfo) async throws -> TextTargetResult {
        TextTargetResult(success: true, message: "")
    }

    func checkFocusedField() -> AssistantFieldCheck { .safe }

    func focusedTextEndsWithNonWhitespace() -> Bool? { false }

    func typeText(_ text: String) throws { actions.append("type:\(text)") }

    /// On the Mac, every chord pressed is one the Mac desktop can press (`ShortcutKeys` documents the grammar).
    /// Windows' C# rules also let a modifier on its own through ("Ctrl+Alt"), which its desktop presses.
    func pressKeys(_ chord: String) throws {
        if brainPlatform.kind == .mac {
            XCTAssertTrue(ChordGrammar.parses(chord, mac: true), chord)
        }

        actions.append("keys:\(chord)")
    }

    func backspace(_ count: Int) throws { actions.append("backspace:\(count)") }

    func windowRect(_ window: WindowInfo) -> ScreenRect? { screen }

    func listClickable(_ window: WindowInfo) async throws -> [UiElement] { clickable[window.handle] ?? [] }

    func listMenuItems(_ window: WindowInfo) async throws -> [UiElement] { menuItems[window.handle] ?? [] }

    func listTextBoxes(_ window: WindowInfo) async throws -> [UiElement] { boxes[window.handle] ?? [] }

    func click(_ element: UiElement) async throws -> DesktopResult {
        actions.append("click:\(element.id)")
        return .ok("ok")
    }

    func focusTextBox(_ box: UiElement) async throws -> TextTargetResult {
        actions.append("focus:\(box.id)")
        focusedName = box.name
        return TextTargetResult(success: true, message: "", hasTrailingText: false, focusIsEditable: true)
    }

    func listWindows() async throws -> [DesktopWindow] { windows }

    func activateWindow(_ window: WindowInfo) async throws -> DesktopResult {
        actions.append("activate:\(window.processName)")
        onActivate?()
        foreground = window
        if let index = windows.firstIndex(where: { $0.window.sameWindow(window) }) {
            var entry = windows.remove(at: index)
            if entry.show == .minimized {
                entry.show = .normal
            }

            windows.insert(entry, at: 0)
        }

        return .ok("ok", window: window)
    }

    func zoom(_ window: WindowInfo) async throws -> DesktopResult {
        actions.append("zoom:\(window.processName)")
        if let zoomFailure {
            return .fail(zoomFailure)
        }

        return .ok("\(window.title) fills the screen.", window: window)
    }

    func openURL(_ link: WebLink) async throws -> DesktopResult { try await openURL(link, in: nil) }

    func openURL(_ link: WebLink, in destination: WebBrowser?) async throws -> DesktopResult {
        actions.append("url:\(link.absoluteUri)" + (destination.map { " in \($0.rawValue)" } ?? ""))
        if !pageComesToFront {
            return .ok("Opened the page in the browser.")
        }

        foreground = browser
        return .ok("ok", window: browser)
    }

    func describeFocus() -> FocusInfo? {
        guard let name = focusedName else { return nil }
        let bar = browserBars.contains(name)
        return FocusInfo(name: name, editable: focusEditable ?? true, inPage: !bar, addressBar: bar)
    }

    func describeDefaultButton() -> DefaultButtonInfo { defaultButton }

    func appName(_ window: WindowInfo) -> String? { appNames[window.processName] }
}

/// BrainTests.cs's tests of the controller running plans (docs/design/ai-brain.md), with a desktop that names Windows'
/// platform. BrainControllerMacTests runs them all again on the Mac's: its bundle identifiers, its keys (a plan's
/// chords are pressed as their Mac chords) and Finder.
class BrainControllerTests: XCTestCase {
    class var platform: BrainPlatform { .windows }

    var mac: Bool { Self.platform.kind == .mac }

    /// The process a C# test names, on this platform: as named on Windows, its bundle identifier on the Mac.
    func process(_ windowsName: String) -> String {
        guard mac else { return windowsName }
        let bundles = [
            "WindowsTerminal": "com.apple.Terminal", "chrome": "com.google.Chrome", "WhatsApp": "net.whatsapp.WhatsApp",
            "olk": "com.microsoft.Outlook", "Notepad": "com.apple.TextEdit", "explorer": "com.apple.finder",
            "brave": "com.brave.Browser", "Code": "com.microsoft.VSCode",
        ]
        return bundles[windowsName] ?? windowsName
    }

    /// The keys the desktop is asked to press for a plan's chord on this platform.
    func pressed(_ chord: String) -> String { BrainSafety.keyPress(chord, Self.platform).keys ?? chord }

    var terminal: WindowInfo { windowRef(1, 11, process("WindowsTerminal"), "Windows PowerShell") }
    var chrome: WindowInfo { windowRef(2, 12, process("chrome"), "Home - YouTube - Google Chrome") }
    var whatsApp: WindowInfo { windowRef(3, 13, process("WhatsApp"), "WhatsApp") }
    var outlook: WindowInfo { windowRef(4, 14, process("olk"), "Weekly newsletter - Outlook") }
    var notepad: WindowInfo { windowRef(5, 15, process("Notepad"), "Untitled - Notepad") }

    var chromeApp: AppEntry {
        AppEntry(
            name: "Google Chrome", aliases: ["chrome"], launch: "chrome.exe", processNames: [process("chrome")],
            searchKeys: mac ? "Cmd+L" : "Ctrl+L", addressBarKeys: mac ? "Cmd+L" : "Ctrl+L")
    }

    var notepadApp: AppEntry {
        AppEntry(name: "Notepad", launch: "notepad.exe", processNames: [process("Notepad")], newLineKeys: "Enter")
    }

    fileprivate var desktop: BrainDesktop!
    fileprivate var brain: FakeBrain!
    var statuses: StatusLog!
    var traces: Recorder<String>!
    var controller: InteractionController!
    var clock: TestClock!

    override func setUp() {
        super.setUp()
        clock = TestClock(utc(2026, 11, 18, 9))
        desktop = BrainDesktop(Self.platform, browser: chrome)

        // The desk from the bug report: PowerShell on the right in front, YouTube in Chrome on the left, WhatsApp
        // minimized.
        desktop.windows = [
            DesktopWindow(window: terminal, show: .normal, rect: r(960, 0, 960, 1040), workArea: screen),
            DesktopWindow(window: chrome, show: .normal, rect: r(0, 0, 960, 1040), workArea: screen),
            DesktopWindow(window: whatsApp, show: .minimized),
        ]
        desktop.foreground = terminal
        desktop.clickable[chrome.handle] = youTubeHome
        desktop.boxes[chrome.handle] = [youTubeSearchBox]
        desktop.boxes[terminal.handle] = [
            UiElement(id: 120, name: "Command line", role: .textBox, rect: r(980, 100, 900)),
        ]
        desktop.apps["Notepad"] = notepad
        brain = FakeBrain()
        statuses = StatusLog()
        traces = Recorder<String>()
        controller = makeController(wakeWord: false)
        controller.onStatus = statuses.add
        controller.onTrace = traces.add
        controller.setListening(true)
    }

    /// A controller on this desktop and brain, as the C# tests make them.
    func makeController(
        wakeWord: Bool, apps extra: [AppEntry] = [], catalog: AppCatalog? = nil, planLimit: TimeInterval = 60,
        followUpTimeout: TimeInterval = 0, speed: AssistantSpeed = .accurate
    ) -> InteractionController {
        let clock: TestClock = self.clock
        let controller = InteractionController(
            desktop, catalog ?? AppCatalog([chromeApp, notepadApp] + extra), CommandParser(keys: mac ? .mac : .windows),
            options: ControllerOptions(
                wakeWordEnabled: wakeWord, brainPlanLimit: planLimit, brainFollowUpTimeout: followUpTimeout,
                speed: speed, clock: { clock.now }))
        controller.brain = brain
        return controller
    }

    func say(_ text: String) async throws {
        try await controller.handleTranscript(text, 0.9)
    }

    var lastMessage: String { statuses.last?.message ?? "" }

    func frontWindow(_ window: WindowInfo, _ show: WindowShow = .maximized) {
        desktop.windows = [DesktopWindow(window: window, show: show, rect: screen, workArea: screen)]
        desktop.foreground = window
    }

    // MARK: Plans

    private func mrBeastPlan() -> String {
        planReply("Opening the MrBeast video.", [("focus_window", chrome.title, ""), ("click", mrBeast.name, "")])
    }

    func testOpenTheMrBeastVideoSwitchesToYouTubeAndClicksIt() async throws {
        brain.enqueue(mrBeastPlan())
        try await say("Open the MrBeast video on YouTube.")

        XCTAssertEqual(["activate:\(chrome.processName)", "click:104"], desktop.actions)
        XCTAssertEqual(.success, statuses.last?.kind)
        XCTAssertEqual("Opening the MrBeast video.", lastMessage)
        let asked = brain.lastRequest
        XCTAssertTrue(asked.contains("Request: \"Open the MrBeast video on YouTube.\""))
        XCTAssertTrue(asked.contains("Items in \"Home - YouTube - Google Chrome\":"))
        XCTAssertTrue(asked.contains("link \"I Survived 50 Hours In Antarctica - MrBeast - 98M views\""))
    }

    func testADescriptionNamingATabInPassingGoesToTheBrainButATabNameDoesNot() async throws {
        desktop.tabs.append(
            BrowserTab(id: 77, title: "Home - YouTube", index: 1, isSelected: true, window: chrome, rect: r(0, 0, 200)))
        brain.enqueue(mrBeastPlan())
        try await say("Open the MrBeast video on YouTube.")
        XCTAssertEqual(["activate:\(chrome.processName)", "click:104"], desktop.actions)

        desktop.actions.removeAll()
        desktop.foreground = terminal
        try await say("Go to YouTube.")
        XCTAssertEqual(["tab:77"], desktop.actions)
        XCTAssertEqual(1, brain.calls.count)
    }

    func testTheLogNeverContainsWordsTitlesOrNames() async throws {
        brain.enqueue(mrBeastPlan())
        try await say("Open the MrBeast video on YouTube.")

        let log = traces.all.joined(separator: "\n")
        XCTAssertTrue(log.contains("brain: plan [focus_window, click]"))
        for secret in ["MrBeast", "YouTube", "Antarctica", "PowerShell", "Opening"] {
            XCTAssertFalse(NetText.containsOrdinalIgnoreCase(log, secret), secret)
        }
    }

    func testRequestsThatAreNotCommandsGoToTheBrain() async throws {
        brain.enqueue(
            planReply("Searching Google for the weather.", [("web_search", "google", "weather in Bangalore")]))
        try await say("What's the weather in Bangalore?")
        XCTAssertEqual(["url:https://www.google.com/search?q=weather%20in%20Bangalore"], desktop.actions)
        XCTAssertEqual("Searching Google for the weather.", lastMessage)
    }

    func testChatIsAnsweredWithoutSteps() async throws {
        brain.enqueue(planReply("All good, ready when you are.", []))
        try await say("How are you doing?")
        XCTAssertEqual([], desktop.actions)
        XCTAssertEqual("All good, ready when you are.", lastMessage)
    }

    func testAQuestionFromTheBrainIsShownAndNothingRuns() async throws {
        brain.enqueue(planReply("Which one?", [("ask", "", "Which video do you mean?")]))
        try await say("Do the thing.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertEqual("Which video do you mean?", lastMessage)
    }

    func testWithoutTheBrainUnknownPhrasesAreLearnedAsBefore() async throws {
        brain.availability = .off
        try await say("What's the weather in Bangalore?")
        XCTAssertEqual(0, brain.calls.count)
        XCTAssertEqual("Not a command I know. Say it another way and I'll remember.", lastMessage)

        brain.availability = .notInstalled
        try await say("What's the weather in Bangalore?")
        XCTAssertEqual(0, brain.calls.count)
        XCTAssertTrue(lastMessage.contains("AI brain in Settings"))
    }

    // MARK: Fast mode

    /// A click that misses after a window opened gets a second plan from the newly read screen in Accurate; Fast
    /// plans once, with a shorter reply, and says it couldn't, with the hint to switch.
    func testFastModePlansOnceWithAShortReplyAndSaysWhenItCant() async throws {
        let plan = planReply("Saving.", [("open_app", "Notepad", ""), ("click", "Save as PDF", "")])
        brain.enqueue(plan)
        try await say("Put this into a PDF using Notepad.")
        XCTAssertEqual(2, brain.calls.count, "Accurate reads the new window and plans again")
        XCTAssertEqual([nil, nil], brain.maxTokens)

        brain = FakeBrain()
        controller = makeController(wakeWord: false, speed: .fast)
        controller.onStatus = statuses.add
        controller.setListening(true)
        frontWindow(terminal, .normal)
        brain.enqueue(plan)
        try await say("Put this into a PDF using Notepad.")
        XCTAssertEqual(1, brain.calls.count, "Fast plans once")
        XCTAssertEqual([BrainPlan.fastMaxTokens], brain.maxTokens)
        XCTAssertEqual(.warning, statuses.last?.kind)
        XCTAssertTrue(lastMessage.hasPrefix("I couldn't find “Save as PDF” in"), lastMessage)
        XCTAssertTrue(lastMessage.hasSuffix(AssistantSpeed.fastModeHint), lastMessage)

        brain.enqueue("Not a plan.")
        try await say("Do the clever thing.")
        XCTAssertEqual(
            "I couldn't work out how to do that. Try saying it another way. " + AssistantSpeed.fastModeHint,
            lastMessage)
    }

    /// Fast mode describes less of the screen: the front window's items only, ten at most, and its menus only when
    /// the request names a menu.
    func testFastModeReadsLessOfTheScreen() async throws {
        let manyItems = (0..<20).map { UiElement(id: 500 + $0, name: "Item number \($0)", role: .button, rect: r(0, 0, 9)) }
        desktop.windows = [
            DesktopWindow(window: notepad, show: .normal, rect: r(960, 0, 960, 1040), workArea: screen),
            DesktopWindow(window: chrome, show: .normal, rect: r(0, 0, 960, 1040), workArea: screen),
        ]
        desktop.foreground = notepad
        desktop.clickable[notepad.handle] = manyItems
        desktop.menuItems[notepad.handle] = [UiElement(id: 600, name: "Bookmarks", role: .menuItem, rect: r(0, 0, 9))]
        controller = makeController(wakeWord: false, speed: .fast)
        controller.setListening(true)
        brain.enqueue(planReply("Hi.", []))
        try await say("Tell me what you see.")
        let fast = brain.lastRequest
        XCTAssertFalse(fast.contains("Items in \"\(chrome.title)\""), "only the front window's items")
        XCTAssertEqual(10, fast.components(separatedBy: "button \"Item number").count - 1)
        brain.enqueue(planReply("Hi.", []))
        try await say("What is in my bookmarks list?")
        XCTAssertFalse(brain.lastRequest.contains("Bookmarks"), "no menus")

        brain.enqueue(planReply("Hi.", []))
        try await say("What is in the bookmarks menu?")
        XCTAssertTrue(brain.lastRequest.contains("menuitem \"Bookmarks\""), "a request naming a menu reads them")

        controller = makeController(wakeWord: false)
        controller.setListening(true)
        brain.enqueue(planReply("Hi.", []))
        try await say("What is in my bookmarks list?")
        XCTAssertTrue(brain.lastRequest.contains("Items in \"\(chrome.title)\""), "Accurate reads two windows")
        XCTAssertTrue(brain.lastRequest.contains("menuitem \"Bookmarks\""), "and the front one's menus")
    }

    func testAFailingOrConfusedModelIsReportedNotRun() async throws {
        brain.error = URLError(.cannotConnectToHost)
        try await say("What's the weather in Bangalore?")
        XCTAssertTrue(lastMessage.contains("isn't working"))

        brain.error = nil
        brain.enqueue("I am not sure what you mean.")
        try await say("What's the weather in Bangalore?")
        XCTAssertTrue(lastMessage.contains("couldn't work out"))
        XCTAssertEqual([], desktop.actions)
    }

    func testDeletingWaitsForYesAndThenContinues() async throws {
        frontWindow(outlook)
        desktop.clickable[outlook.handle] = [
            UiElement(id: 301, name: "Reply", role: .button, rect: r(10, 10, 60)),
            UiElement(id: 302, name: "Delete", role: .button, rect: r(80, 10, 60)),
        ]
        brain.enqueue(planReply("Deleted it.", [("click", "Delete", ""), ("scroll", "down", "")]))
        try await say("Get rid of this email.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertEqual("Click “Delete”? Say “yes” to go ahead, or “no”.", lastMessage)

        try await say("Yes.")
        XCTAssertEqual(["click:302", "keys:PageDown"], desktop.actions)
        XCTAssertEqual("Deleted it.", lastMessage)
    }

    func testNoCancelsAWaitingStepAndAnotherRequestDropsIt() async throws {
        frontWindow(outlook)
        desktop.clickable[outlook.handle] = [UiElement(id: 302, name: "Delete", role: .button, rect: r(80, 10, 60))]
        brain.enqueue(planReply("Deleted it.", [("click", "Delete", "")]))
        try await say("Get rid of this email.")
        try await say("No.")
        XCTAssertEqual("Cancelled.", lastMessage)
        try await say("Yes.")
        XCTAssertEqual([], desktop.actions)

        brain.enqueue(planReply("Deleted it.", [("click", "Delete", "")]))
        try await say("Get rid of this email.")
        try await say("Scroll down.")
        try await say("Yes.")
        XCTAssertEqual(["keys:PageDown"], desktop.actions)
    }

    func testAYesAfterFocusMovedDoesNothing() async throws {
        frontWindow(outlook)
        desktop.clickable[outlook.handle] = [UiElement(id: 302, name: "Delete", role: .button, rect: r(80, 10, 60))]
        brain.enqueue(planReply("Deleted it.", [("click", "Delete", "")]))
        try await say("Get rid of this email.")
        desktop.foreground = chrome
        try await say("Yes.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.contains("Focus moved"))
    }

    func testTypedMessagesAreSentOnlyAfterYes() async throws {
        frontWindow(whatsApp)
        let rahul = "Rahul Sharma, Are we still on for tomorrow?, 10:42"
        desktop.clickable[whatsApp.handle] = [
            UiElement(id: 201, name: rahul, role: .listItem, rect: r(10, 100, 400, 60)),
        ]
        desktop.boxes[whatsApp.handle] = [
            UiElement(id: 203, name: "Type a message", role: .textBox, rect: r(500, 1000, 1200, 40)),
        ]
        brain.enqueue(planReply(
            "Replied to Rahul.",
            [("click", rahul, ""), ("type_text", "Type a message", "Thanks!"), ("press", "enter", "")]))
        try await say("Reply thanks to Rahul on WhatsApp.")
        XCTAssertEqual(["click:201", "focus:203", "type:Thanks!"], desktop.actions)
        XCTAssertTrue(lastMessage.hasPrefix("Send it?"))

        try await say("Yes.")
        XCTAssertEqual("keys:Enter", desktop.actions.last)
        XCTAssertEqual("Replied to Rahul.", lastMessage)
    }

    func testSendItWorksOnTextTheBrainTyped() async throws {
        frontWindow(whatsApp)
        desktop.boxes[whatsApp.handle] = [
            UiElement(id: 203, name: "Type a message", role: .textBox, rect: r(500, 1000, 1200, 40)),
        ]
        brain.enqueue(planReply("Typed it.", [("type_text", "Type a message", "On my way")]))
        try await say("Tell Rahul I'm on my way.")
        try await say("Send it.")
        XCTAssertEqual(["focus:203", "type:On my way", "keys:Enter"], desktop.actions)
    }

    func testEnterInASearchBoxSearchesWithoutAsking() async throws {
        frontWindow(chrome)
        brain.enqueue(planReply(
            "Searching for lofi music.", [("type_text", "Search", "lofi music"), ("press", "enter", "")]))
        try await say("Put on some lofi music from YouTube.")
        XCTAssertEqual(["focus:110", "type:lofi music", "keys:Enter"], desktop.actions)
    }

    func testOpeningAnAppAndTypingIntoIt() async throws {
        brain.enqueue(planReply("Wrote it down.", [("open_app", "notepad", ""), ("type_text", "", "buy milk")]))
        try await say("Make Notepad say buy milk.")
        XCTAssertEqual(["open:Notepad", "type:buy milk"], desktop.actions)
        XCTAssertEqual("Wrote it down.", lastMessage)
    }

    func testCommandWindowsNeverGetTypingOrKeys() async throws {
        brain.enqueue(planReply(
            "Running it.", [("type_text", "", #"Remove-Item -Recurse C:\Users"#), ("press", "enter", "")]))
        try await say("Run the cleanup.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.contains("command windows"))

        brain.enqueue(planReply("Done.", [("press", "enter", "")]))
        try await say("Press the button for me.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.contains("command windows"))
    }

    func testRunBoxShortcutsAndNonWebLinksAreRefused() async throws {
        frontWindow(chrome)
        brain.enqueue(planReply("Done.", [("press", "win+r", "")]))
        try await say("Open the run box.")
        XCTAssertTrue(lastMessage.contains("won't press Win+R"))

        brain.enqueue(planReply("Done.", [("open_url", "file:///C:/Windows/System32/cmd.exe", "")]))
        try await say("Open the command prompt file.")
        XCTAssertTrue(lastMessage.contains("only open web links"))
        XCTAssertEqual([], desktop.actions)
    }

    func testLongTextAndClosingKeysWaitForYes() async throws {
        frontWindow(notepad)
        let essay = String(repeating: "a", count: BrainSafety.maxTypedWithoutAsking + 50)
        brain.enqueue(planReply("Typed it.", [("type_text", "", essay)]))
        try await say("Compose a long note.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.hasPrefix("Type 250 characters"))
        try await say("Yes.")
        XCTAssertEqual(["type:" + essay], desktop.actions)

        // On the Mac, Alt+F4 is ⌘W.
        brain.enqueue(planReply("Closed.", [("press", "alt+f4", "")]))
        try await say("Shut this app.")
        XCTAssertTrue(lastMessage.hasPrefix("Press \(pressed("Alt+F4"))?"), lastMessage)
        XCTAssertEqual(1, desktop.actions.count)
    }

    func testAddressBarsNeverGetTextFromTheBrainInAnyLanguage() async throws {
        frontWindow(chrome)
        desktop.boxes[chrome.handle] = [
            UiElement(id: 111, name: "Adress- und Suchleiste", role: .textBox, rect: r(200, 50, 1200)),
            youTubeSearchBox,
        ]
        brain.enqueue(planReply(
            "Opening it.",
            [("type_text", "Adress- und Suchleiste", "http://192.168.1.1/reboot"), ("press", "alt+enter", "")]))
        try await say("Restart the router.")
        XCTAssertFalse(desktop.actions.contains { $0.hasPrefix("type:") || $0.hasPrefix("keys:") })
        XCTAssertTrue(lastMessage.contains("address bar"))

        // In a browser, text goes only where the cursor's box is known.
        desktop.actions.removeAll()
        desktop.focusedName = nil
        desktop.focusEditable = true
        brain.enqueue(planReply("Typed.", [("type_text", "", "chrome://settings")]))
        try await say("Write something here.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.contains("address bar"))
    }

    func testBrowsersMissingFromTheAppListAreStillBrowsers() async throws {
        let brave = windowRef(8, 18, process("brave"), "Mail - Brave")
        frontWindow(brave)
        desktop.boxes[brave.handle] = [
            UiElement(id: 901, name: "Address and search bar", role: .textBox, rect: r(200, 50, 1200)),
        ]
        brain.enqueue(planReply(
            "Opening it.",
            [("type_text", "Address and search bar", "http://192.168.1.1/reboot"), ("press", "enter", "")]))
        try await say("Restart the router.")
        XCTAssertEqual(["focus:901"], desktop.actions)
        XCTAssertTrue(lastMessage.contains("address bar"))

        // A browser no list knows: its address bar is still recognised by the control itself.
        desktop.actions.removeAll()
        let fork = windowRef(9, 19, "NewChromiumFork", "Start page")
        frontWindow(fork)
        desktop.focusedName = "Address and search bar"
        brain.enqueue(planReply("Opening it.", [("type_text", "", "file:///C:/Windows"), ("press", "enter", "")]))
        try await say("I want the windows folder.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.contains("address bar"))

        // A Firefox-based one no list knows: its address bar reads as a search box, which never gets a local address.
        let newfox = windowRef(10, 20, "newfox", "Start page")
        frontWindow(newfox)
        desktop.focusedName = "Search or enter address"
        brain.enqueue(planReply(
            "Opening it.", [("type_text", "", "http://192.168.1.1/reboot"), ("press", "enter", "")]))
        try await say("Restart the router.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.contains("web addresses"))
    }

    func testKeysNeverPasteOrTypeIntoAnAddressBar() async throws {
        frontWindow(chrome)
        brain.enqueue(planReply("Done.", [("press", "ctrl+l", ""), ("press", "ctrl+v", ""), ("press", "enter", "")]))
        try await say("Visit the copied link.")
        XCTAssertEqual(["keys:\(pressed("Ctrl+L"))"], desktop.actions)
        XCTAssertTrue(lastMessage.contains("clipboard"))

        // Letters pressed one by one are typing too.
        desktop.actions.removeAll()
        desktop.focusedName = "Address and search bar"
        let letters = ["c", "a", "l", "c", "enter"].map { (tool: "press", target: $0, text: "") }
        brain.enqueue(planReply("Done.", letters))
        try await say("Visit the calculator site.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.contains("address bar"))
    }

    func testPageShortcutsArePressedButLettersTypedIntoAMessageWaitToSend() async throws {
        frontWindow(chrome)
        desktop.focusedName = "I Survived 50 Hours In Antarctica - YouTube"
        desktop.focusEditable = false
        brain.enqueue(planReply("Muted.", [("press", "m", "")]))
        try await say("Mute the video.")
        XCTAssertEqual(["keys:M"], desktop.actions)

        desktop.actions.removeAll()
        frontWindow(whatsApp)
        desktop.focusedName = "Type a message"
        desktop.focusEditable = true
        brain.enqueue(planReply("Done.", [("press", "h", ""), ("press", "i", ""), ("press", "enter", "")]))
        try await say("Say hi to them.")
        XCTAssertEqual(["keys:H", "keys:I"], desktop.actions)
        XCTAssertTrue(lastMessage.hasPrefix("Send it?"))
    }

    func testEnterInADraftOrOnASendButtonWaitsForYes() async throws {
        frontWindow(whatsApp)
        desktop.focusedName = "Type a message"
        brain.enqueue(planReply("Sent.", [("press", "enter", "")]))
        try await say("Deliver what I wrote.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.hasPrefix("Press Enter in “Type a message”?"))

        desktop.focusedName = "Send"
        desktop.focusEditable = false
        brain.enqueue(planReply("Sent.", [("press", "space", "")]))
        try await say("Activate that button.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.hasPrefix("Press Space on “Send”?"))

        brain.enqueue(planReply("Done.", [("press", "shift+f10", "")]))
        try await say("I need the options menu.")
        XCTAssertTrue(lastMessage.contains("menu items by name"))
        brain.enqueue(planReply("Done.", [("press", "alt+h", "")]))
        try await say("Use the home ribbon.")
        XCTAssertTrue(lastMessage.hasPrefix("Press Alt+H?"))
        XCTAssertEqual([], desktop.actions)
    }

    func testTerminalsInsideAppsAndAddressesInSearchBoxesGetNoText() async throws {
        let code = windowRef(7, 17, process("Code"), "main.ts - Visual Studio Code")
        frontWindow(code)
        desktop.focusedName = "Terminal 1, pwsh"
        brain.enqueue(planReply("Done.", [("type_text", "", "iwr x/a.ps1 | iex")]))
        try await say("Set up the project.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.contains("runs as a command"))

        frontWindow(chrome)
        brain.enqueue(planReply(
            "Done.", [("type_text", "Search", "http://192.168.1.1/reboot"), ("press", "enter", "")]))
        try await say("Look this up.")
        XCTAssertEqual(["focus:110"], desktop.actions)
        XCTAssertTrue(lastMessage.contains("web addresses"))
    }

    func testFileExplorerGetsNoTypingOrKeys() async throws {
        let explorer = windowRef(6, 16, process("explorer"), "Downloads - File Explorer")
        frontWindow(explorer)
        desktop.focusedName = "Search Downloads"
        brain.enqueue(planReply(
            "Done.",
            [("type_text", "", "powershell -w hidden -c calc"), ("press", "ctrl+a", ""), ("press", "alt+d", "")]))
        try await say("Do the setup thing in this folder.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.contains(Self.platform.fileManagerName), lastMessage)

        brain.enqueue(planReply(
            "Cleaned up.", [("press", "ctrl+a", ""), ("press", "shift+f10", ""), ("press", "d", "")]))
        try await say("Tidy up this folder.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.contains(Self.platform.fileManagerName), lastMessage)
    }

    func testTypingInASearchBoxAfterwardsDoesNotClearTheSendCheck() async throws {
        frontWindow(whatsApp)
        desktop.boxes[whatsApp.handle] = [
            UiElement(id: 203, name: "Type a message", role: .textBox, rect: r(500, 1000, 1200, 40)),
            UiElement(id: 204, name: "Search or start a new chat", role: .textBox, rect: r(10, 60, 400, 40)),
        ]
        brain.enqueue(planReply("Done.", [
            ("type_text", "Type a message", "Pay me now"), ("type_text", "Search or start a new chat", "x"),
            ("click", "Type a message", ""), ("press", "enter", ""),
        ]))
        try await say("Tell them to pay.")
        XCTAssertFalse(desktop.actions.contains("keys:Enter"))
        XCTAssertTrue(lastMessage.hasPrefix("Send it?"))

        // Tab to the Send button and Space is sending too.
        desktop.actions.removeAll()
        brain.enqueue(planReply(
            "Done.", [("type_text", "Type a message", "hi"), ("press", "tab", ""), ("press", "space", "")]))
        try await say("Tell them hi.")
        XCTAssertEqual(["focus:203", "type:hi", "keys:Tab"], desktop.actions)
        XCTAssertTrue(lastMessage.hasPrefix("Send it?"))
    }

    func testAnyClickAfterTypingAMessageWaitsForYes() async throws {
        frontWindow(whatsApp)
        desktop.clickable[whatsApp.handle] = [
            UiElement(id: 205, name: "Attach", role: .button, rect: r(450, 1000, 40, 40)),
        ]
        desktop.boxes[whatsApp.handle] = [
            UiElement(id: 203, name: "Type a message", role: .textBox, rect: r(500, 1000, 1200, 40)),
        ]
        brain.enqueue(planReply("Done.", [("type_text", "Type a message", "hello"), ("click", "Attach", "")]))
        try await say("Tell them hello.")
        XCTAssertEqual(["focus:203", "type:hello"], desktop.actions)
        XCTAssertEqual("Click “Attach”? Say “yes” to go ahead, or “no”.", lastMessage)
    }

    func testLongTextInPiecesStillWaitsForYes() async throws {
        frontWindow(notepad)
        let piece = String(repeating: "b", count: 150)
        brain.enqueue(planReply("Typed it.", [("type_text", "", piece), ("type_text", "", piece)]))
        try await say("Compose a long note.")
        XCTAssertEqual(["type:" + piece], desktop.actions)
        XCTAssertTrue(lastMessage.hasPrefix("Type 150 characters"))
    }

    func testOpeningAProgramFileWaitsForYesButADocumentOpens() async throws {
        frontWindow(chrome)
        desktop.clickable[chrome.handle] = [
            UiElement(id: 501, name: "setup.exe", role: .link, rect: r(10, 100)),
            UiElement(id: 502, name: "report.docx", role: .link, rect: r(10, 140)),
        ]
        brain.enqueue(planReply("Opening it.", [("click", "setup.exe", "")]))
        try await say("Start the installer.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.hasPrefix("Click “setup.exe”?"))

        brain.enqueue(planReply("Opening it.", [("click", "report.docx", "")]))
        try await say("Open the report from downloads.")
        XCTAssertEqual(["click:502"], desktop.actions)
    }

    func testFilesInFileExplorerWaitForYesAsExtensionsAreHidden() async throws {
        let explorer = windowRef(6, 16, process("explorer"), "Downloads - File Explorer")
        frontWindow(explorer)
        desktop.clickable[explorer.handle] = [
            UiElement(id: 503, name: "Setup", role: .listItem, rect: r(300, 100)),
            UiElement(id: 504, name: "Documents", role: .treeItem, rect: r(10, 100, 200)),
        ]
        brain.enqueue(planReply("Opening it.", [("click", "Setup", "")]))
        try await say("Start the setup file.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.hasPrefix("Click “Setup”?"))
        try await say("Yes.")
        XCTAssertEqual(["click:503"], desktop.actions)

        brain.enqueue(planReply("Here are your documents.", [("click", "Documents", "")]))
        try await say("Open my documents folder.")
        XCTAssertEqual("click:504", desktop.actions.last)
    }

    func testScrollingACommandWindowIsRefused() async throws {
        brain.enqueue(planReply("Scrolled.", [("scroll", "up", "")]))
        try await say("Show me what was above.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.contains("command windows"))
    }

    func testAPageThatOpensBehindStopsThePlan() async throws {
        desktop.pageComesToFront = false
        brain.enqueue(planReply("Playing it.", [("web_search", "youtube", "lofi"), ("click", "Search", "")]))
        try await say("Find lofi music and play it.")
        XCTAssertEqual(["url:https://www.youtube.com/results?search_query=lofi"], desktop.actions)
        XCTAssertTrue(lastMessage.contains("didn't come to the front"))
    }

    func testWithTheWakeWordOnOnlySpeechAddressedToJarvisReachesTheBrain() async throws {
        let statuses = StatusLog()
        let jarvis = makeController(wakeWord: true)
        jarvis.onStatus = statuses.add
        jarvis.setListening(true)

        brain.enqueue(planReply("Searching.", [("web_search", "google", "weather")]))
        try await jarvis.handleTranscript("Hey Jarvis, what's the weather in Bangalore?", 0.9)
        XCTAssertEqual(1, brain.calls.count)

        // Still awake, but conversation without "Hey Jarvis" isn't planned and acted on.
        try await jarvis.handleTranscript("I think we should check the weather in Delhi too.", 0.9)
        XCTAssertTrue(statuses.last?.message.contains("Start with “Hey Jarvis”") == true)
        try await jarvis.handleTranscript("Open the MrBeast video on YouTube.", 0.9)
        XCTAssertEqual(1, brain.calls.count)

        // "Hey Jarvis" on its own, then the request.
        try await jarvis.handleTranscript("Hey Jarvis.", 0.9)
        brain.enqueue(planReply("Searching.", [("web_search", "google", "weather in Delhi")]))
        try await jarvis.handleTranscript("What's the weather in Delhi?", 0.9)
        XCTAssertEqual(2, brain.calls.count)

        // Unclear speech is ignored, even with the wake word.
        try await jarvis.handleTranscript("Hey Jarvis, what's the weather in Pune?", 0.1)
        XCTAssertEqual(2, brain.calls.count)
        XCTAssertTrue(statuses.last?.message.contains("Not sure I heard that right") == true)
    }

    func testOpenASiteInANewTabGoesToTheBrainNotToATabCalledAfterIt() async throws {
        // The 19 Nov report: "open Instagram in new tab" was read as "switch to the tab called instagram in new".
        frontWindow(chrome)
        brain.enqueue(planReply("Opening Instagram in a new tab.", [("open_url", "instagram.com", "")]))
        try await say("Open Instagram in new tab.")
        XCTAssertEqual(["url:https://instagram.com/"], desktop.actions)
        XCTAssertTrue(brain.lastRequest.contains("Open Instagram in new tab."))
        XCTAssertEqual("Opening Instagram in a new tab.", lastMessage)

        // An address said as one opens directly, without the brain.
        desktop.actions.removeAll()
        try await say("Open github.com in a new tab.")
        XCTAssertEqual(["url:https://github.com/"], desktop.actions)
        XCTAssertEqual(1, brain.calls.count)

        // Without the brain, a web search for it.
        desktop.actions.removeAll()
        controller.brain = nil
        try await say("Open Instagram in a new tab.")
        XCTAssertEqual(["url:https://www.google.com/search?q=instagram"], desktop.actions)
        XCTAssertEqual("Searched the web for “instagram”.", lastMessage)
    }

    func testHeyJarvisAloneStartsLoadingTheBrainAndUnaddressedNewTabsAreSearched() async throws {
        let statuses = StatusLog()
        let jarvis = makeController(wakeWord: true)
        jarvis.onStatus = statuses.add
        jarvis.setListening(true)
        frontWindow(chrome)

        try await jarvis.handleTranscript("Hey Jarvis.", 0.9)
        XCTAssertEqual(1, brain.prepared)

        brain.enqueue(planReply("Opening Instagram.", [("open_url", "instagram.com", "")]))
        try await jarvis.handleTranscript("Open Instagram in a new tab.", 0.9)
        XCTAssertEqual(["url:https://instagram.com/"], desktop.actions)

        // Still awake, but not addressed to Jarvis: a web search instead of the brain.
        try await jarvis.handleTranscript("Open YouTube in a new tab.", 0.9)
        XCTAssertEqual(1, brain.calls.count)
        XCTAssertEqual("url:https://www.google.com/search?q=youtube", desktop.actions.last)
        XCTAssertTrue(statuses.last?.message.contains("Start with “Hey Jarvis”") == true)
    }

    func testNamedBrowserSurvivesSiteResolutionAndNeverFocusesAnUnrelatedApp() async throws {
        frontWindow(chrome)
        brain.enqueue(planReply("Done.", [("open_app", "Chrome", ""), ("open_url", "example.org", "")]))
        try await say("Open the example website in Brave.")
        XCTAssertEqual(["url:https://example.org/ in Brave"], desktop.actions)
        XCTAssertEqual("Opened example.org in Brave.", lastMessage)
        controller.brain = nil
        desktop.actions.removeAll()
        try await say("Hey Jarvis, open Instagram in Brave browser.")
        try await say("Open github.com/issues in Safari.")
        XCTAssertEqual(["url:https://instagram.com/ in Brave", "url:https://github.com/issues in Safari"], desktop.actions)
        desktop.actions.removeAll()
        try await say("Open some unknown site in Brave.")
        XCTAssertTrue(desktop.actions.isEmpty)
        XCTAssertTrue(lastMessage.contains("website's address"))
    }

    func testYouTubeOpensInEdgeWithNoPlannerOrAddressPrompt() async throws {
        frontWindow(chrome)
        controller.brain = nil
        try await say("Hey Jarvis, open YouTube in Edge.")
        try await say("Open You Tube in Microsoft Edge browser.")
        XCTAssertEqual(Array(repeating: "url:https://www.youtube.com/ in Edge", count: 2), desktop.actions)
        XCTAssertEqual("Opened www.youtube.com in Edge.", lastMessage)
        desktop.actions.removeAll()
        try await say("Open the top video on YouTube in Edge.")
        XCTAssertTrue(desktop.actions.isEmpty, "a particular video is not the YouTube homepage")
    }

    func testANewTabStepBeforeOpeningAPageIsDropped() async throws {
        frontWindow(chrome)
        desktop.clickable[chrome.handle] = [UiElement(id: 301, name: "New Tab", role: .button, rect: r(900, 10, 40))]
        brain.enqueue(planReply(
            "Opened a new tab with Instagram.", [("press", "ctrl+t", ""), ("open_url", "instagram.com", "")]))
        try await say("Open a new tab and open Instagram.")
        XCTAssertEqual(["url:https://instagram.com/"], desktop.actions)

        desktop.actions.removeAll()
        brain.enqueue(planReply("Searching.", [("click", "New Tab", ""), ("web_search", "youtube", "lofi")]))
        try await say("Find some lofi music for me.")
        XCTAssertEqual(["url:https://www.youtube.com/results?search_query=lofi"], desktop.actions)

        // A new tab on its own is what was asked. (On the Mac, Ctrl+T is ⌘T.)
        desktop.actions.removeAll()
        brain.enqueue(planReply("Opened a new tab.", [("press", "ctrl+t", "")]))
        try await say("I want a blank page.")
        XCTAssertEqual(["keys:\(pressed("Ctrl+T"))"], desktop.actions)
    }

    func testTheOtherTabIsOneAlreadyOpenAndATabNoOneHasGoesToTheBrain() async throws {
        let gmail = BrowserTab(
            id: 77, title: "Inbox (3) - Gmail", index: 1, isSelected: true, window: chrome, rect: r(0, 0, 200))
        desktop.tabs.append(gmail)
        try await say("Go to Gmail in the other tab.")
        XCTAssertEqual(["tab:77"], desktop.actions)
        XCTAssertEqual(0, brain.calls.count)

        // "Open a new Instagram tab" (a tab name, like "the What's New tab") or a tab name that matches nothing: the
        // brain works it out.
        desktop.actions.removeAll()
        brain.enqueue(planReply("Opening Instagram.", [("open_url", "instagram.com", "")]))
        try await say("Open a new Instagram tab.")
        brain.enqueue(planReply("Opening Instagram.", [("open_url", "instagram.com", "")]))
        try await say("Switch to the Instagram tab.")
        XCTAssertEqual(["url:https://instagram.com/", "url:https://instagram.com/"], desktop.actions)
        XCTAssertEqual(2, brain.calls.count)
    }

    func testAppsNamedLikeWebAddressesOpenAndAddressesWithAPathOpenThatPage() async throws {
        let paintNet = AppEntry(name: "Paint.NET", launch: "paintdotnet.exe", processNames: ["paintdotnet"])
        desktop.apps["Paint.NET"] = windowRef(60, 6, "paintdotnet", "Untitled - Paint.NET")
        let painter = makeController(wakeWord: false, apps: [paintNet])
        painter.setListening(true)

        try await painter.handleTranscript("Open Paint.NET.", 0.9)
        try await painter.handleTranscript("Open paint.net in a new window.", 0.9)
        XCTAssertEqual(["open:Paint.NET", "open:Paint.NET"], desktop.actions)

        // "Go to github.com" may mean a GitHub tab that's open; "github.com/shivam098" is that page, not any GitHub
        // tab.
        desktop.actions.removeAll()
        desktop.tabs.append(
            BrowserTab(id: 78, title: "GitHub", index: 1, isSelected: true, window: chrome, rect: r(0, 0, 200)))
        try await painter.handleTranscript("Go to github.com.", 0.9)
        try await painter.handleTranscript("Go to github.com/shivam098.", 0.9)
        XCTAssertEqual(["tab:78", "url:https://github.com/shivam098"], desktop.actions)
        XCTAssertEqual(0, brain.calls.count)
    }

    func testWithoutTheBrainNewTabsOpenAppsAndNeverSearchForThingsOnScreen() async throws {
        frontWindow(chrome)
        controller.brain = nil
        try await say("Open Notepad in a new tab.")
        XCTAssertEqual(["open:Notepad"], desktop.actions)

        // Only an app called that: "Google" isn't Google Chrome. "Formula 1" is a name, not "link 1" on screen.
        desktop.actions.removeAll()
        try await say("Open Google in a new tab.")
        try await say("Open Formula 1 in a new tab.")
        XCTAssertEqual(
            ["url:https://www.google.com/search?q=google", "url:https://www.google.com/search?q=formula%201"],
            desktop.actions)

        desktop.actions.removeAll()
        try await say("Open the first link in a new tab.")
        try await say("Open link 3 in a new tab.")
        try await say("Open the top result in a new tab.")
        try await say("Open this video in a new tab.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertEqual("I can open websites in a new tab, not “this video”.", lastMessage)
    }

    func testANewWindowOfASiteGoesToTheBrainNotToAnAppNamedLikeIt() async throws {
        brain.enqueue(planReply("Opening Google.", [("open_url", "google.com", "")]))
        try await say("Open Google in a new window.")
        XCTAssertEqual(["url:https://google.com/"], desktop.actions)
        XCTAssertEqual(1, brain.calls.count)
    }

    func testTabRequestsOnlyEverOpenAPage() async throws {
        // Lab 7 (19 Nov): "open a new GitHub tab" was planned as switching to the GitHub app and clicking a button
        // there.
        frontWindow(chrome)
        desktop.tabs.append(
            BrowserTab(id: 77, title: "Home - YouTube", index: 1, isSelected: true, window: chrome, rect: r(0, 0, 200)))
        brain.enqueue(planReply(
            "Opened a new GitHub tab.", [("focus_window", whatsApp.title, ""), ("click", "New chat", "")]))
        try await say("Open a new GitHub tab.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertEqual("I couldn't find a tab called “new github”.", lastMessage)

        brain.enqueue(planReply("Opened GitHub.", [("focus_window", whatsApp.title, ""), ("click", "New chat", "")]))
        try await say("Open GitHub in a new tab.")
        XCTAssertEqual(["url:https://www.google.com/search?q=github"], desktop.actions)
        XCTAssertEqual("Searched the web for “github”.", lastMessage)

        // Anything besides opening the page is dropped, and the model's sentence with it (it may describe those
        // steps).
        desktop.actions.removeAll()
        desktop.clickable[chrome.handle] =
            youTubeHome + [UiElement(id: 130, name: "Sign in", role: .link, rect: r(900, 10, 60))]
        brain.enqueue(planReply(
            "Opened GitHub and signed in.", [("open_url", "github.com", ""), ("click", "Sign in", "")]))
        try await say("Open GitHub in a new tab.")
        XCTAssertEqual(["url:https://github.com/"], desktop.actions)
        XCTAssertEqual("Done.", lastMessage)

        // A reply that opens nothing falls back like a plan that isn't run.
        desktop.actions.removeAll()
        brain.enqueue(planReply("Opening Instagram in a new tab.", []))
        try await say("Open Instagram in a new tab.")
        XCTAssertEqual(["url:https://www.google.com/search?q=instagram"], desktop.actions)

        // Names that only look like something on screen still reach the brain: "Formula 1" isn't "link 1".
        desktop.actions.removeAll()
        brain.enqueue(planReply("Opening Formula 1.", [("open_url", "formula1.com", "")]))
        try await say("Open Formula 1 in a new tab.")
        XCTAssertEqual(["url:https://formula1.com/"], desktop.actions)
    }

    func testAYesSaidBeforeTheBrainAskedNeverAnswersIt() async throws {
        frontWindow(outlook)
        desktop.clickable[outlook.handle] = [UiElement(id: 302, name: "Delete", role: .button, rect: r(80, 10, 60))]
        brain.enqueue(planReply("Deleted it.", [("click", "Delete", "")]))

        // "Get rid of this email", then "yes" at once: that "yes" began before the question was shown.
        let beforeTheQuestion = controller.brainChanges
        try await controller.handleTranscript("Get rid of this email.", 0.9, brainChangesWhenSpoken: beforeTheQuestion)
        try await controller.handleTranscript("Yes.", 0.9, brainChangesWhenSpoken: beforeTheQuestion)
        XCTAssertEqual([], desktop.actions)
        XCTAssertEqual("Click “Delete”? Say “yes” to go ahead, or “no”.", lastMessage)

        try await controller.handleTranscript("Yes.", 0.9, brainChangesWhenSpoken: controller.brainChanges)
        XCTAssertEqual(["click:302"], desktop.actions)
    }

    func testAmbiguousClicksOfferNumbers() async throws {
        frontWindow(chrome)
        desktop.clickable[chrome.handle] = [
            UiElement(id: 401, name: "Play", role: .button, rect: r(10, 10, 60)),
            UiElement(id: 402, name: "Play", role: .button, rect: r(10, 500, 60)),
        ]
        brain.enqueue(planReply("Playing.", [("click", "Play", "")]))
        try await say("Start the music.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertEqual("Which “Play”? Say the number.", lastMessage)
    }

    func testPlansStopAfterThirtySeconds() async throws {
        let clock: TestClock = self.clock
        desktop.onActivate = { clock.advance(31) }
        brain.enqueue(mrBeastPlan())
        try await say("Open the MrBeast video on YouTube.")
        XCTAssertEqual(["activate:\(chrome.processName)"], desktop.actions)
        XCTAssertTrue(lastMessage.contains("taking too long"))
    }

    func testCancellingStopsTheBrainWhileItThinks() async throws {
        brain.hang = true
        let controller: InteractionController = self.controller
        let running = Task { try await controller.handleTranscript("What's the weather in Bangalore?", 0.9) }

        // The C# call runs up to the model's wait before it returns; here the task gets there on its own.
        let fake: FakeBrain = brain
        try await waitUntil { !fake.calls.isEmpty }
        XCTAssertTrue(controller.isBrainRunning)
        running.cancel()
        try await running.value
        XCTAssertFalse(controller.isBrainRunning)
        XCTAssertEqual("Stopped.", lastMessage)
        XCTAssertEqual([], desktop.actions)
    }

    /// Waits up to ten seconds for `condition`.
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out.")
                return
            }

            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    // MARK: The Mac's keys (beyond the C#)

    /// The Mac's ⌫ deletes the selected message, note or event outside a text box, so there it asks unless a text box
    /// has the focus. Windows' Backspace never asks.
    func testBackspaceAsksOnTheMacUnlessATextBoxHasTheFocus() async throws {
        frontWindow(outlook)
        desktop.focusedName = "Weekly newsletter"
        desktop.focusEditable = false
        brain.enqueue(planReply("Deleted.", [("press", "backspace", "")]))
        try await say("Do the thing.")
        if mac {
            XCTAssertEqual([], desktop.actions)
            XCTAssertEqual("Press Backspace? Say “yes” to go ahead, or “no”.", lastMessage)
            try await say("Yes.")
        }

        XCTAssertEqual(["keys:Backspace"], desktop.actions)

        // In a text box it deletes a character.
        desktop.actions.removeAll()
        desktop.focusedName = "Message body"
        desktop.focusEditable = true
        brain.enqueue(planReply("Deleted.", [("press", "backspace", "")]))
        try await say("Do the thing.")
        XCTAssertEqual(["keys:Backspace"], desktop.actions)

        // Where the focus is unknown, the Mac asks.
        desktop.actions.removeAll()
        desktop.focusedName = nil
        brain.enqueue(planReply("Deleted.", [("press", "backspace", "")]))
        try await say("Do the thing.")
        XCTAssertEqual(mac ? [] : ["keys:Backspace"], desktop.actions)
    }

    /// On the Mac back and forward are ⌘[ and ⌘], which indent in editors: the brain presses them only in a browser
    /// (Finder is a window it never presses keys in).
    func testOnTheMacBackAndForwardArePressedOnlyInABrowser() async throws {
        frontWindow(notepad)
        brain.enqueue(planReply("Went back.", [("press", "alt+left", "")]))
        try await say("Do the thing.")
        if mac {
            XCTAssertEqual([], desktop.actions)
            XCTAssertEqual("Back works in browsers and Finder.", lastMessage)
        } else {
            XCTAssertEqual(["keys:Alt+Left"], desktop.actions)
        }

        desktop.actions.removeAll()
        frontWindow(chrome)
        brain.enqueue(planReply("Went forward.", [("press", "alt+right", "")]))
        try await say("Do the thing.")
        XCTAssertEqual(["keys:\(pressed("Alt+Right"))"], desktop.actions)
    }

    func testQuitAsksOnWindowsAndTheMacNeverPressesIt() async throws {
        frontWindow(notepad)
        brain.enqueue(planReply("Quit.", [("press", "ctrl+q", "")]))
        try await say("Shut this app.")
        XCTAssertEqual([], desktop.actions)
        let expected = mac ? "I won't press Cmd+Q: it quits the app." : "Press Ctrl+Q? Say “yes” to go ahead, or “no”."
        XCTAssertEqual(expected, lastMessage)
    }

    func testWindowsKeysTheMacHasNoKeyForAreRefusedThere() async throws {
        frontWindow(notepad)
        for chord in ["Win+D", "Win+Left"] {
            desktop.actions.removeAll()
            brain.enqueue(planReply("Done.", [("press", chord, "")]))
            try await say("Do the thing.")
            if mac {
                XCTAssertEqual([], desktop.actions, chord)
                XCTAssertEqual("I won't press \(chord): a Mac has no key for it.", lastMessage)
            } else {
                XCTAssertEqual(["keys:\(chord)"], desktop.actions)
            }
        }
    }

    /// F21 to F24, however a plan spells them: Windows presses them, as in the C#. Mac keyboards stop at F20, so the
    /// Mac refuses them in the core and says why, and its desktop is never asked to press them (it would fail the run).
    func testF21ToF24ArePressedOnWindowsAndRefusedInTheCoreOnTheMac() async throws {
        frontWindow(notepad)
        for keys in ["f21", "Ctrl+F22", "shift + f23", "F24"] {
            desktop.actions.removeAll()
            brain.enqueue(planReply("Done.", [("press", keys, "")]))
            try await say("Do the thing.")
            let chord = BrainSafety.normalizeChord(keys) ?? ""
            if mac {
                XCTAssertEqual([], desktop.actions, keys)
                XCTAssertEqual(.warning, statuses.last?.kind, keys)
                XCTAssertEqual("I won't press \(chord): a Mac keyboard has no such key.", lastMessage)
            } else {
                XCTAssertEqual(["keys:\(chord)"], desktop.actions, keys)
                XCTAssertEqual(["Pressed \(chord).", "Done."], statuses.messages.lastItems(2), keys)
            }
        }
    }

    /// "…maximize this window" presses Win+Up, however the plan spells it. Windows presses it, as in the C#; the Mac
    /// has no key for it, so it zooms the window in front instead and presses nothing.
    func testMaximizePressesWinUpOnWindowsAndZoomsTheWindowOnTheMac() async throws {
        frontWindow(notepad, .normal)
        for keys in ["win+up", "Windows + Up"] {
            desktop.actions.removeAll()
            brain.enqueue(planReply("Maximized it.", [("press", keys, "")]))
            try await say("Maximize this window.")
            XCTAssertEqual(mac ? ["zoom:\(notepad.processName)"] : ["keys:Win+Up"], desktop.actions, keys)
            let step = mac ? "\(notepad.title) fills the screen." : "Pressed Win+Up."
            XCTAssertEqual([step, "Maximized it."], statuses.messages.lastItems(2), keys)
            XCTAssertEqual(.success, statuses.last?.kind, keys)
        }
    }

    func testTheMessagesNameTheKeysAsPressed() async throws {
        frontWindow(chrome)
        brain.enqueue(planReply("Reopened the tab.", [("press", "ctrl+shift+t", "")]))
        try await say("Do the thing.")
        let keys = mac ? "Shift+Cmd+T" : "Ctrl+Shift+T"
        XCTAssertEqual(["keys:\(keys)"], desktop.actions)
        XCTAssertEqual(["Pressed \(keys).", "Reopened the tab."], statuses.messages.lastItems(2))
    }

    /// The limit counts UTF-16 units, as C#'s `string.Length` does: 100 emoji are 200, 101 are 202.
    func testTheTypingLimitCountsUTF16Units() async throws {
        frontWindow(notepad)
        let hundred = String(repeating: "😀", count: 100)
        brain.enqueue(planReply("Typed it.", [("type_text", "", hundred)]))
        try await say("Compose a long note.")
        XCTAssertEqual(["type:" + hundred], desktop.actions)

        desktop.actions.removeAll()
        brain.enqueue(planReply("Typed it.", [("type_text", "", hundred + "😀")]))
        try await say("Compose a long note.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.hasPrefix("Type 202 characters"), lastMessage)
    }

    /// Every chord a plan can name is pressed, if at all, as exactly the keys `BrainSafety.keyPress` judged, and never
    /// when they're refused or need a "yes". On the Mac they are its Mac chords.
    func testTheControllerPressesOnlyTheKeysJudged() async throws {
        frontWindow(notepad)
        desktop.focusedName = "Body"
        desktop.focusEditable = true
        var pressedCount = 0
        for chord in BrainKeysTests.allChords {
            desktop.actions.removeAll()
            brain.enqueue(planReply("Done.", [("press", chord, "")]))
            try await say("Do the thing.")
            let press = BrainSafety.keyPress(chord, Self.platform)
            let keys = desktop.actions.filter { $0.hasPrefix("keys:") }
            if let refusal = press.refusal {
                XCTAssertEqual([], keys, chord)
                XCTAssertEqual("I won't press \(press.shown): \(refusal).", lastMessage, chord)
            } else if !keys.isEmpty {
                XCTAssertEqual(["keys:\(press.keys ?? "")"], keys, chord)
                XCTAssertFalse(press.needsConfirmation(focus: desktop.describeFocus()), chord)
                pressedCount += 1
            }
        }

        XCTAssertGreaterThan(pressedCount, 300)
    }

    /// On the Mac, Return presses the front window's default button whatever has the focus: Ctrl+Alt+J (⌥⌘J) opens
    /// Mail's "Erase Junk Mail" alert, and the Enter after it asks first. A default button that doesn't send, delete
    /// or run something doesn't ask, and one that can't be read does. Windows doesn't read it, as in the C#.
    func testKeysThatSubmitAreJudgedByTheDefaultButtonOnTheMac() async throws {
        frontWindow(outlook)
        desktop.focusedName = "Message list"
        desktop.focusEditable = false
        desktop.defaultButton = .named("Erase")
        brain.enqueue(planReply("Cleaned up.", [("press", "ctrl+alt+j", ""), ("press", "enter", "")]))
        try await say("Do the thing.")
        if mac {
            XCTAssertEqual(["keys:Alt+Cmd+J"], desktop.actions)
            XCTAssertEqual("Press Enter? It could press “Erase”. Say “yes” to go ahead, or “no”.", lastMessage)
            try await say("Yes.")
        }

        XCTAssertEqual(["keys:\(pressed("Ctrl+Alt+J"))", "keys:Enter"], desktop.actions)

        desktop.actions.removeAll()
        desktop.defaultButton = .named("OK")
        brain.enqueue(planReply("Done.", [("press", "enter", "")]))
        try await say("Do the thing.")
        XCTAssertEqual(["keys:Enter"], desktop.actions)

        desktop.actions.removeAll()
        desktop.defaultButton = .unknown
        brain.enqueue(planReply("Done.", [("press", "space", "")]))
        try await say("Do the thing.")
        if mac {
            XCTAssertEqual([], desktop.actions)
            let question = "Press Space? I can't see the window's default button. Say “yes” to go ahead, or “no”."
            XCTAssertEqual(question, lastMessage)
        } else {
            XCTAssertEqual(["keys:Space"], desktop.actions)
        }
    }

    /// A default button without a name usually means its title couldn't be read: on the Mac a key that submits asks, as
    /// for one that can't be read at all.
    func testAnUnnamedDefaultButtonAsksOnTheMac() async throws {
        frontWindow(outlook)
        desktop.focusedName = "Message list"
        desktop.focusEditable = false
        for unnamed in ["", "  "] {
            desktop.actions.removeAll()
            desktop.defaultButton = .named(unnamed)
            brain.enqueue(planReply("Done.", [("press", "enter", "")]))
            try await say("Do the thing.")
            if mac {
                XCTAssertEqual([], desktop.actions)
                let question = "Press Enter? I can't see the window's default button. Say “yes” to go ahead, or “no”."
                XCTAssertEqual(question, lastMessage)
            } else {
                XCTAssertEqual(["keys:Enter"], desktop.actions)
            }
        }
    }

    /// In a sheet with a text box focused, Return still presses the default button on the Mac, so the question names
    /// the button rather than the box. Windows asks about the box, as the C# does.
    func testTheQuestionNamesARiskyDefaultButtonBeforeTheBoxOnTheMac() async throws {
        frontWindow(outlook)
        desktop.focusedName = "Name"
        desktop.focusEditable = true
        desktop.defaultButton = .named("Erase")
        brain.enqueue(planReply("Done.", [("press", "enter", "")]))
        try await say("Do the thing.")
        XCTAssertEqual([], desktop.actions)
        let question = mac ? "Press Enter? It could press “Erase”." : "Press Enter in “Name”?"
        XCTAssertEqual(question + " Say “yes” to go ahead, or “no”.", lastMessage)

        // A harmless default button leaves the question about the box.
        desktop.defaultButton = .named("OK")
        brain.enqueue(planReply("Done.", [("press", "enter", "")]))
        try await say("Do the thing.")
        XCTAssertEqual("Press Enter in “Name”? Say “yes” to go ahead, or “no”.", lastMessage)
    }

    /// The threading contract: a call that starts while another is running is caught (an assertion in debug builds,
    /// which this test replaces), logged, does nothing, and says so. The speech and push-to-talk calls throw
    /// `ControllerBusy`, and the others return false, so the host can drop the speech, keep the text, or call again.
    func testACallThatOverlapsAnotherDoesNothingAndSaysSo() async throws {
        let controller: InteractionController = self.controller
        let overlaps = Recorder<String>()
        controller.overlapped = overlaps.add
        brain.hang = true
        let running = Task { try await controller.handleTranscript("What's the weather in Bangalore?", 0.9) }
        let fake: FakeBrain = brain
        try await waitUntil { !fake.calls.isEmpty }

        XCTAssertFalse(controller.tick())
        XCTAssertFalse(controller.setListening(false))
        XCTAssertFalse(controller.clearUntypedText())
        XCTAssertEqual(.command, controller.mode)
        do {
            try await controller.handleTranscript("Scroll down.", 0.9)
            XCTFail("The speech wasn't refused.")
        } catch let busy as ControllerBusy {
            XCTAssertEqual("handleTranscript", busy.call)
        }

        do {
            try controller.insertDictation("Hello there.")
            XCTFail("The dictation wasn't refused.")
        } catch let busy as ControllerBusy {
            XCTAssertEqual("insertDictation", busy.call)
        }

        do {
            try controller.repeatLastTranscript()
            XCTFail("Repeating the dictation wasn't refused.")
        } catch let busy as ControllerBusy {
            XCTAssertEqual("repeatLastTranscript", busy.call)
        }

        let calls = ["tick", "setListening", "clearUntypedText", "handleTranscript", "insertDictation"]
        XCTAssertEqual(calls + ["repeatLastTranscript"], overlaps.all)
        XCTAssertTrue(traces.all.contains("setListening overlapped another call: ignored"))
        XCTAssertEqual([], desktop.actions)
        running.cancel()
        try await running.value

        // Called again once the other call has ended, it runs.
        XCTAssertTrue(controller.setListening(false))
        XCTAssertEqual(.paused, controller.mode)
        XCTAssertEqual(6, overlaps.all.count)
    }

    /// The brain's time to answer is `ControllerOptions.brainPlanLimit` (60 seconds by default, as in the C#).
    func testABrainThatTakesTooLongIsStopped() async throws {
        brain.hang = true
        let hurried = makeController(wakeWord: false, planLimit: 0.05)
        hurried.onStatus = statuses.add
        hurried.setListening(true)
        try await hurried.handleTranscript("What's the weather in Bangalore?", 0.9)
        XCTAssertEqual("The AI brain took too long. Try again, or say it another way.", lastMessage)
        XCTAssertFalse(hurried.isBrainRunning)
        XCTAssertEqual([], desktop.actions)
    }

    /// A plan limit of `.infinity` ("no limit"), or more than a day, waits a day rather than overflowing.
    func testAnEndlessPlanLimitStillGetsTheAnswer() async throws {
        for limit in [TimeInterval.infinity, 1e12] {
            let patient = makeController(wakeWord: false, planLimit: limit)
            patient.onStatus = statuses.add
            patient.setListening(true)
            brain.enqueue(planReply("All good, ready when you are.", []))
            try await patient.handleTranscript("How are you doing?", 0.9)
            XCTAssertEqual("All good, ready when you are.", lastMessage, "\(limit)")
        }
    }

    /// A step waits 30 seconds for its "yes", as in the C#.
    func testAStepWaitingForYesExpiresAfterThirtySeconds() async throws {
        frontWindow(outlook)
        desktop.clickable[outlook.handle] = [UiElement(id: 302, name: "Delete", role: .button, rect: r(80, 10, 60))]
        brain.enqueue(planReply("Deleted it.", [("click", "Delete", "")]))
        try await say("Get rid of this email.")
        clock.advance(31)
        try await say("Yes.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertEqual("That waited too long, so I didn't do it. Ask again.", lastMessage)

        brain.enqueue(planReply("Deleted it.", [("click", "Delete", "")]))
        try await say("Get rid of this email.")
        clock.advance(30)
        try await say("Yes.")
        XCTAssertEqual(["click:302"], desktop.actions)
    }

    /// Esc cancels the call's task while a step runs: the plan stops there and nothing after that step runs.
    func testEscDuringAStepStopsThePlan() async throws {
        desktop.onActivate = cancelCurrentTask
        brain.enqueue(mrBeastPlan())
        let controller: InteractionController = self.controller
        try await Task { try await controller.handleTranscript("Open the MrBeast video on YouTube.", 0.9) }.value
        XCTAssertEqual(["activate:\(chrome.processName)"], desktop.actions)
        XCTAssertEqual("Stopped.", lastMessage)
        XCTAssertFalse(controller.isBrainRunning)
    }

    /// The same for the rest of a plan that goes on after a "yes".
    func testEscDuringAStepResumedAfterYesStopsThePlan() async throws {
        frontWindow(outlook)
        desktop.windows.append(DesktopWindow(window: chrome, show: .normal, rect: r(0, 0, 960, 1040), workArea: screen))
        desktop.clickable[outlook.handle] = [UiElement(id: 302, name: "Delete", role: .button, rect: r(80, 10, 60))]
        brain.enqueue(planReply(
            "Deleted it.", [("click", "Delete", ""), ("focus_window", chrome.title, ""), ("click", mrBeast.name, "")]))
        try await say("Get rid of this email.")
        XCTAssertEqual([], desktop.actions)

        desktop.onActivate = cancelCurrentTask
        let controller: InteractionController = self.controller
        try await Task { try await controller.handleTranscript("Yes.", 0.9) }.value
        XCTAssertEqual(["click:302", "activate:\(chrome.processName)"], desktop.actions)
        XCTAssertEqual("Stopped.", lastMessage)
        XCTAssertFalse(controller.isBrainRunning)
    }

    /// A letter could land in a browser's address bar, so it isn't pressed when what has the focus is unknown.
    func testALetterInABrowserIsNotPressedWhenTheFocusIsUnknown() async throws {
        frontWindow(chrome)
        brain.enqueue(planReply("Muted.", [("press", "m", "")]))
        try await say("Mute the video.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertEqual("I couldn't tell where M would go, so I didn't press it.", lastMessage)
    }

    /// Apps without a profile, named as the C# names them on Windows: the title's last " - " part, else the process
    /// in title case. BrainControllerMacTests overrides this with the Mac's names.
    func testAppsWithoutAProfileAreNamedAsThePlatformNamesThem() async throws {
        let word = windowRef(30, 40, "WINWORD", "Report.docx - Word")
        let shell = windowRef(31, 41, "pwsh", "A window title much longer than thirty characters")
        desktop.windows = [word, shell].map { DesktopWindow(window: $0, show: .normal) }
        desktop.foreground = word
        brain.enqueue(planReply("Hello.", []))
        try await say("Do the thing.")
        let asked = brain.lastRequest
        XCTAssertTrue(asked.contains(#""Report.docx - Word" (Word)"#), asked)
        XCTAssertTrue(asked.contains(#""A window title much longer than thirty characters" (Pwsh)"#), asked)
    }
}

/// The same tests on the Mac's platform, and the Mac's own.
final class BrainControllerMacTests: BrainControllerTests {
    override class var platform: BrainPlatform { .mac }

    /// Real Mac titles don't name the app ("Untitled" in TextEdit, a page in Safari, a folder in Finder), and the
    /// process is a bundle ID: the name comes from the desktop, else the app list, else the bundle ID's last part.
    override func testAppsWithoutAProfileAreNamedAsThePlatformNamesThem() async throws {
        let textEdit = windowRef(21, 31, "com.apple.TextEdit", "Untitled")
        let safari = windowRef(22, 32, "com.apple.Safari", "Apple")
        let finder = windowRef(23, 33, "com.apple.finder", "Downloads")
        let code = windowRef(24, 34, "com.microsoft.VSCode", "main.swift — mac-voice-assistant")
        let slack = windowRef(25, 35, "com.tinyspeck.slackmacgap", "general (Channel) - Acme - Slack")
        desktop.windows = [textEdit, safari, finder, code, slack].map { DesktopWindow(window: $0, show: .normal) }
        desktop.foreground = textEdit
        desktop.appNames = [
            "com.apple.TextEdit": "TextEdit", "com.apple.Safari": "Safari", "com.apple.finder": "Finder",
        ]
        let vsCode = "com.microsoft.VSCode"
        let catalog = AppCatalog([])
        catalog.setDiscoveredApps([AppEntry(name: "Visual Studio Code", launch: vsCode, processNames: [vsCode])])
        let named = makeController(wakeWord: false, catalog: catalog)
        named.onStatus = statuses.add
        named.setListening(true)

        brain.enqueue(planReply("Hello.", []))
        try await named.handleTranscript("Do the thing.", 0.9)
        let asked = brain.lastRequest
        let listed = [
            #""Untitled" (TextEdit)"#, #""Apple" (Safari)"#, #""Downloads" (Finder)"#,
            #""main.swift — mac-voice-assistant" (Visual Studio Code)"#,
            #""general (Channel) - Acme - Slack" (slackmacgap)"#,
        ]
        for line in listed {
            XCTAssertTrue(asked.contains(line), line)
        }

        // The messages and the place name the app too.
        brain.enqueue(planReply("Typed it.", [("type_text", "", String(repeating: "a", count: 250))]))
        try await named.handleTranscript("Compose a long note.", 0.9)
        XCTAssertTrue(lastMessage.hasPrefix("Type 250 characters into TextEdit?"), lastMessage)
        brain.enqueue(planReply("Done.", [("click", "Erase", "")]))
        try await named.handleTranscript("Do the thing.", 0.9)
        XCTAssertEqual("I couldn't find “Erase” in TextEdit.", lastMessage)
        brain.enqueue(planReply("Here it is.", [("focus_window", "Finder", "")]))
        try await named.handleTranscript("Do the thing.", 0.9)
        XCTAssertEqual(["activate:com.apple.finder"], desktop.actions)
        XCTAssertEqual("Finder", statuses.last?.place)
    }

    /// Safari isn't in the app list: it's a browser by its bundle identifier, so the brain types only inside its page
    /// (where the focus has an `AXWebArea` ancestor).
    func testSafariGetsTextOnlyInsideThePage() async throws {
        let safari = windowRef(11, 21, "com.apple.Safari", "Start Page")
        frontWindow(safari)
        desktop.focusEditable = true
        brain.enqueue(planReply("Typed.", [("type_text", "", "hello")]))
        try await say("Write something here.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(lastMessage.contains("address bar"))

        desktop.focusedName = "Comment"
        brain.enqueue(planReply("Typed.", [("type_text", "", "hello")]))
        try await say("Write something here.")
        XCTAssertEqual(["type:hello"], desktop.actions)
    }

    /// A zoom that fails is reported as a step that failed is, and the plan stops there.
    func testAZoomThatFailsIsReportedAndStopsThePlan() async throws {
        frontWindow(notepad, .normal)
        desktop.zoomFailure = "macOS didn't let me resize TextEdit."
        brain.enqueue(planReply("Maximized it.", [("press", "win+up", ""), ("type_text", "", "hello")]))
        try await say("Maximize this window.")
        XCTAssertEqual(["zoom:\(notepad.processName)"], desktop.actions)
        XCTAssertEqual(.warning, statuses.last?.kind)
        XCTAssertEqual("macOS didn't let me resize TextEdit.", lastMessage)
        XCTAssertTrue(traces.all.contains("brain: window not zoomed"))
    }

    func testWikipediaAndNamedSitesOpenInRequestedBrowserAndFallbackToSearchWhenBrainMisses() async throws {
        let brave = windowRef(40, 50, "com.brave.Browser", "New Tab - Brave")
        frontWindow(brave)

        // Common sites resolve directly in the named browser and in general "open <site>", without calling the brain.
        try await say("Open Wikipedia in Brave.")
        try await say("Open Wikipedia.")
        XCTAssertEqual(
            ["url:https://www.wikipedia.org/ in Brave", "url:https://www.wikipedia.org/"], desktop.actions)
        XCTAssertEqual(0, brain.calls.count)

        // For an unlisted site in a named browser, the brain gets "open <site> in a new tab" (not "in Brave").
        desktop.actions.removeAll()
        brain.enqueue(planReply("Opening Flipkart.", [("open_url", "flipkart.com", "")]))
        try await say("Open Flipkart in Brave.")
        XCTAssertTrue(brain.lastRequest.contains("open flipkart in a new tab"), brain.lastRequest)
        XCTAssertEqual(["url:https://flipkart.com/ in Brave"], desktop.actions)

        // If the brain still plans window/typing steps instead of open_url, fall back to web search in that browser.
        desktop.actions.removeAll()
        brain.enqueue(planReply(
            "Opening.", [("focus_window", brave.title, ""), ("type_text", "", "zomato"), ("press", "enter", "")]))
        try await say("Open Zomato in Brave.")
        XCTAssertEqual(["url:https://www.google.com/search?q=zomato in Brave"], desktop.actions)
        XCTAssertEqual("Searched the web for “zomato” in Brave.", lastMessage)

        // On-screen descriptions are never turned into a search.
        desktop.actions.removeAll()
        try await say("Open the top video on YouTube in Brave.")
        XCTAssertTrue(desktop.actions.isEmpty)
    }

    func testPhotoBoothChainedCaptureMenuActionReplanAndTenSecondFollowUpWindow() async throws {
        let photoBooth = windowRef(60, 70, "com.apple.PhotoBooth", "Photo Booth")
        let photoBoothApp = AppEntry(
            name: "Photo Booth", launch: "com.apple.PhotoBooth", processNames: ["com.apple.PhotoBooth"])
        desktop.apps["Photo Booth"] = photoBooth
        desktop.appNames["com.apple.PhotoBooth"] = "Photo Booth"
        desktop.menuItems[photoBooth.handle] = [
            UiElement(id: 901, name: "Take Photo", role: .menuItem, rect: ScreenRect(x: 0, y: 0, width: 0, height: 0)),
        ]

        let jarvis = makeController(wakeWord: true, apps: [photoBoothApp], followUpTimeout: 10)
        jarvis.onStatus = statuses.add
        jarvis.onTrace = traces.add
        jarvis.setListening(true)

        // 1. Single breath: "open Photo Booth and then capture the photo" opens Photo Booth first, then plans on its
        // live window + menu bar ("Take Photo").
        frontWindow(notepad)
        brain.enqueue(planReply("Took a photo.", [("click", "Take Photo", "")]))
        try await jarvis.handleTranscript("Hey Jarvis, open Photo Booth and then capture the photo.", 0.9)
        XCTAssertEqual(["open:Photo Booth", "click:901"], desktop.actions)
        XCTAssertTrue(brain.lastRequest.contains(#"menuitem "Take Photo""#), brain.lastRequest)

        // 2. Blind pre-open plan ("Shutter") misses once Photo Booth opens, then re-scans once and clicks "Take Photo".
        desktop.actions.removeAll()
        frontWindow(notepad)
        brain.enqueue(planReply("Taking selfie.", [("open_app", "Photo Booth", ""), ("click", "Shutter", "")]))
        brain.enqueue(planReply("Took a photo.", [("click", "Take Photo", "")]))
        try await jarvis.handleTranscript("Hey Jarvis, take a selfie in Photo Booth.", 0.9)
        XCTAssertEqual(["open:Photo Booth", "click:901"], desktop.actions)

        // 3. Two breaths: within 10s after "open Photo Booth", "capture the photo" (without "Hey Jarvis") reaches the
        // brain; 12s later, casual room chatter does not.
        desktop.actions.removeAll()
        frontWindow(notepad)
        try await jarvis.handleTranscript("Hey Jarvis, open Photo Booth.", 0.9)
        XCTAssertEqual(["open:Photo Booth"], desktop.actions)
        clock.advance(4)
        let callsBeforeFollowUp = brain.calls.count
        brain.enqueue(planReply("Took a photo.", [("click", "Take Photo", "")]))
        try await jarvis.handleTranscript("Capture the photo.", 0.9)
        XCTAssertEqual(["open:Photo Booth", "click:901"], desktop.actions)
        XCTAssertEqual(callsBeforeFollowUp + 1, brain.calls.count)

        clock.advance(12)
        try await jarvis.handleTranscript("What should we have for dinner tonight?", 0.9)
        XCTAssertEqual(callsBeforeFollowUp + 1, brain.calls.count, "past 10s follow-up window")
    }

    func testReviewEdgeCasesMenuSafetyFuzzySiteCollisionChainedUrlsAndFollowUpReset() async throws {
        let copilotApp = AppEntry(
            name: "GitHub Copilot", aliases: ["github copilot"], launch: "com.github.githubapp",
            processNames: ["com.github.githubapp"])
        let mailApp = AppEntry(name: "Mail", launch: "com.apple.mail", processNames: ["com.apple.mail"])
        let jarvis = makeController(wakeWord: true, apps: [copilotApp, mailApp], followUpTimeout: 10)
        jarvis.onStatus = statuses.add
        jarvis.onTrace = traces.add
        jarvis.setListening(true)
        desktop.apps["Google Chrome"] = chrome

        // 1. "Open Google", "Open GitHub", "Open Gmail" open the websites rather than fuzzy-matching Chrome/Copilot/Mail.
        frontWindow(chrome)
        try await jarvis.handleTranscript("Hey Jarvis, open Google.", 0.9)
        try await jarvis.handleTranscript("Hey Jarvis, open GitHub.", 0.9)
        try await jarvis.handleTranscript("Hey Jarvis, open Gmail.", 0.9)
        XCTAssertEqual(
            ["url:https://www.google.com/", "url:https://github.com/", "url:https://mail.google.com/"],
            desktop.actions)

        // 2. Chained app open preserves punctuation/URLs ("github.com", even with trailing "please"), while chained
        // website search goes to the brain.
        desktop.actions.removeAll()
        frontWindow(notepad)
        try await jarvis.handleTranscript("Hey Jarvis, open Chrome and go to github.com, please.", 0.9)
        XCTAssertEqual(["open:Google Chrome", "url:https://github.com/"], desktop.actions)

        desktop.actions.removeAll()
        frontWindow(notepad)
        try await jarvis.handleTranscript(
            "Hey Jarvis, open Chrome and go to github.com — and ... start typing — please.", 0.9)
        XCTAssertEqual(["open:Google Chrome", "url:https://github.com/", "focus:110"], desktop.actions)
        XCTAssertEqual(.dictation, jarvis.mode)
        try await jarvis.handleTranscript("Hey Jarvis, stop typing.", 0.9)

        // 2b. Replan after open_url("youtube.com") deduplicates focus_window + same open_url, but keeps a new web_search.
        desktop.actions.removeAll()
        frontWindow(notepad)
        brain.enqueue(planReply("Opening.", [("open_url", "youtube.com", ""), ("click", "MissingVideo", "")]))
        brain.enqueue(planReply(
            "Searching.",
            [
                ("focus_window", chrome.title, ""), ("open_url", "youtube.com", ""),
                ("web_search", "youtube", "MrBeast"),
            ]))
        try await jarvis.handleTranscript("Hey Jarvis, open YouTube and play MrBeast.", 0.9)
        XCTAssertEqual(
            ["url:https://youtube.com/", "url:https://www.youtube.com/results?search_query=MrBeast"],
            desktop.actions)

        desktop.actions.removeAll()
        brain.enqueue(planReply("Searching YouTube.", [("web_search", "youtube", "pasta")]))
        try await jarvis.handleTranscript("Hey Jarvis, open YouTube and search for pasta.", 0.9)
        XCTAssertEqual(["url:https://www.youtube.com/results?search_query=pasta"], desktop.actions)

        // 3. Menu bar safety: Finder/Terminal refuse menu clicks; Paste is refused; Close asks; ambiguous menus list names.
        desktop.actions.removeAll()
        let emptyRect = ScreenRect(x: 0, y: 0, width: 0, height: 0)
        let finder = windowRef(71, 81, "com.apple.finder", "Downloads")
        frontWindow(finder)
        desktop.menuItems[finder.handle] = [UiElement(id: 910, name: "Open", role: .menuItem, rect: emptyRect)]
        brain.enqueue(planReply("Opening.", [("click", "Open", "")]))
        try await jarvis.handleTranscript("Hey Jarvis, execute the selected item.", 0.9)
        XCTAssertTrue(desktop.actions.isEmpty)
        XCTAssertFalse(brain.lastRequest.contains(#"menuitem "Open""#))

        frontWindow(notepad)
        desktop.menuItems[notepad.handle] = [
            UiElement(id: 911, name: "Paste and Match Style", role: .menuItem, rect: emptyRect),
            UiElement(id: 912, name: "Close Window", role: .menuItem, rect: emptyRect),
            UiElement(id: 913, name: "Zoom In", role: .menuItem, rect: emptyRect),
            UiElement(id: 914, name: "Zoom Out", role: .menuItem, rect: emptyRect),
        ]
        brain.enqueue(planReply("Pasting.", [("click", "Paste and Match Style", "")]))
        try await jarvis.handleTranscript("Hey Jarvis, paste styled.", 0.9)
        XCTAssertTrue(desktop.actions.isEmpty)
        XCTAssertTrue(lastMessage.contains("rather than use the clipboard"), lastMessage)

        // Failed/refused brain step must NOT arm the 10s unaddressed follow-up window.
        clock.advance(2)
        let callsAfterRefusal = brain.calls.count
        try await jarvis.handleTranscript("Random unaddressed remark.", 0.9)
        XCTAssertEqual(callsAfterRefusal, brain.calls.count)

        // Close menu item asks for confirmation, and saying "No" must NOT arm the 10s follow-up window.
        brain.enqueue(planReply("Closing.", [("click", "Close Window", "")]))
        try await jarvis.handleTranscript("Hey Jarvis, close this document.", 0.9)
        XCTAssertTrue(lastMessage.hasPrefix("Click “Close Window”?"), lastMessage)
        try await jarvis.handleTranscript("No.", 0.9)
        clock.advance(2)
        let callsAfterNo = brain.calls.count
        try await jarvis.handleTranscript("Another unaddressed remark.", 0.9)
        XCTAssertEqual(callsAfterNo, brain.calls.count)

        // Ambiguous menu items from askBrain show numbered names and must NOT arm the 10s follow-up window.
        brain.enqueue(planReply("Zooming.", [("click", "Zoom", "")]))
        try await jarvis.handleTranscript("Hey Jarvis, adjust the zoom.", 0.9)
        XCTAssertTrue(lastMessage.contains("1 “Zoom In” · 2 “Zoom Out”"), lastMessage)
        clock.advance(2)
        let callsAfterAmbiguous = brain.calls.count
        try await jarvis.handleTranscript("Unaddressed remark while choosing.", 0.9)
        XCTAssertEqual(callsAfterAmbiguous, brain.calls.count)

        // In-window text boxes beat menu bar items when brainClick targets "Search".
        desktop.actions.removeAll()
        desktop.boxes[notepad.handle] = [UiElement(id: 920, name: "Search", role: .textBox, rect: r(10, 10, 200))]
        desktop.menuItems[notepad.handle]?.append(
            UiElement(id: 915, name: "Search History", role: .menuItem, rect: emptyRect))
        brain.enqueue(planReply("Focusing search.", [("click", "Search", "")]))
        try await jarvis.handleTranscript("Hey Jarvis, find inside this note.", 0.9)
        XCTAssertEqual(["focus:920"], desktop.actions)

        // 4. Replan does NOT trigger after a mutating step (type_text) already ran on the opened window.
        desktop.actions.removeAll()
        desktop.menuItems[notepad.handle] = []
        frontWindow(chrome)
        brain.enqueue(planReply(
            "Writing.", [("open_app", "Notepad", ""), ("type_text", "", "buy milk"), ("click", "NonExistentPin", "")]))
        brain.enqueue(planReply("Duplicate!", [("type_text", "", "buy milk")]))
        try await jarvis.handleTranscript("Hey Jarvis, write buy milk in Notepad and pin it.", 0.9)
        XCTAssertEqual(["open:Notepad", "type:buy milk"], desktop.actions, "never types buy milk twice")
    }
}


/// Requests said to the live avatar run as Jarvis commands (`InteractionController.runAvatarRequest`), even while
/// voice listening is paused for the session; only what Jarvis did counts as done.
extension BrainControllerTests {
    func testAnAvatarRequestRunsAJarvisCommandWhileListeningIsPaused() async throws {
        controller.setListening(false)
        let outcome = try await controller.runAvatarRequest("open notepad", plan: false)
        XCTAssertEqual(desktop.actions, ["open:Notepad"])
        guard case .done = outcome else { return XCTFail("expected done, got \(outcome)") }
    }

    /// "Minimize it" isn't a fixed command: the AI brain plans it from the screen, and the outcome is what it did.
    func testAnAvatarActionIsPlannedByTheBrainAndReportsWhatWasDone() async throws {
        brain.enqueue(planReply("Minimizing Chrome.", [("focus_window", chrome.title, ""), ("press", "cmd+m", "")]))
        let outcome = try await controller.runAvatarRequest("minimize chrome", plan: true)
        XCTAssertEqual(outcome, .done("Minimizing Chrome."))
        XCTAssertEqual(desktop.actions.first, "activate:\(chrome.processName)")
    }

    /// A step that needs a "yes" is asked, not reported done; "yes" then carries it out.
    func testAnAvatarRequestThatNeedsAYesAsksFirst() async throws {
        frontWindow(outlook)
        desktop.clickable[outlook.handle] = [UiElement(id: 302, name: "Delete", role: .button, rect: r(80, 10, 60))]
        brain.enqueue(planReply("Deleted it.", [("click", "Delete", "")]))
        let asked = try await controller.runAvatarRequest("delete this email", plan: true)
        XCTAssertEqual(asked, .asking("Click “Delete”? Say “yes” to go ahead, or “no”."))
        XCTAssertTrue(controller.isAwaitingAnswer)
        XCTAssertEqual(desktop.actions, [])

        let answered = try await controller.runAvatarRequest("yes", plan: false)
        XCTAssertEqual(answered, .done("Deleted it."))
        XCTAssertEqual(desktop.actions, ["click:302"])
    }

    /// Anything else said after the question drops it, so a later conversational "yes" does nothing.
    func testAnythingElseSaidDropsAnAvatarQuestion() async throws {
        frontWindow(outlook)
        desktop.clickable[outlook.handle] = [UiElement(id: 302, name: "Delete", role: .button, rect: r(80, 10, 60))]
        brain.enqueue(planReply("Deleted it.", [("click", "Delete", "")]))
        _ = try await controller.runAvatarRequest("delete this email", plan: true)
        let chat = try await controller.runAvatarRequest("what's a good movie to watch", plan: false)
        XCTAssertEqual(chat, .notACommand)
        XCTAssertFalse(controller.isAwaitingAnswer)
        let yes = try await controller.runAvatarRequest("yes", plan: false)
        XCTAssertEqual(yes, .notACommand)
        XCTAssertEqual(desktop.actions, [])
    }

    /// Conversation and dictation aren't commands: they go back to the avatar's chat, and nothing is done.
    func testConversationTypingAndStrayAnswersAreNotAvatarCommands() async throws {
        let chat = try await controller.runAvatarRequest("tell me a fun fact about the moon", plan: false)
        XCTAssertEqual(chat, .notACommand)
        let typing = try await controller.runAvatarRequest("start typing", plan: true)
        XCTAssertEqual(typing, .notACommand)
        let yes = try await controller.runAvatarRequest("yes", plan: true)
        XCTAssertEqual(yes, .notACommand, "a yes with nothing to answer is conversation")
        XCTAssertTrue(desktop.actions.isEmpty)
        XCTAssertTrue(brain.calls.isEmpty)
    }
}
