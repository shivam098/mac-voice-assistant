import Foundation
import ThumbFreeCore

/// Jarvis's windows are ThumbFreeCore's `WindowInfo` (C#'s `WindowRef` has the same fields), so the desktop layer the
/// two apps share hands out one kind of window.
extension WindowInfo {
    /// The same window, whatever its title is now. The system can reuse a window handle, so the process ID is compared
    /// too (C#'s `WindowRef.SameWindow`).
    public func sameWindow(_ other: WindowInfo?) -> Bool {
        guard let other else { return false }
        return other.handle == handle && other.processId == processId
    }
}

/// What the desktop did, with a message for the pill.
public struct DesktopResult: Equatable, Sendable {
    public var success: Bool
    public var message: String

    /// The window it acted on, when known.
    public var window: WindowInfo?

    /// Bounds at the time of a successful click; a row may have scrolled since it was listed.
    public var clickedRect: ScreenRect?

    public init(success: Bool, message: String, window: WindowInfo? = nil, clickedRect: ScreenRect? = nil) {
        self.success = success
        self.message = message
        self.window = window
        self.clickedRect = clickedRect
    }

    public static func ok(_ message: String, window: WindowInfo? = nil, clickedRect: ScreenRect? = nil) -> DesktopResult {
        DesktopResult(success: true, message: message, window: window, clickedRect: clickedRect)
    }

    public static func fail(_ message: String) -> DesktopResult { DesktopResult(success: false, message: message) }
}

/// Whether a text box is ready for typing: `hasTrailingText` when it already holds text that ends where typing starts,
/// `focusIsEditable` when what has the focus takes text (nil when unknown).
public struct TextTargetResult: Equatable, Sendable {
    public var success: Bool
    public var message: String
    public var hasTrailingText: Bool?
    public var focusIsEditable: Bool?

    public init(success: Bool, message: String, hasTrailingText: Bool? = nil, focusIsEditable: Bool? = nil) {
        self.success = success
        self.message = message
        self.hasTrailingText = hasTrailingText
        self.focusIsEditable = focusIsEditable
    }
}

/// The focused control: its accessible name ("Search", possibly empty), whether it takes text, and whether it is part
/// of a web page (`inPage`: it has a UI Automation Document ancestor on Windows, an `AXWebArea` ancestor on the
/// Mac). In a browser anything outside the page is the browser's own address, search or find bar. `addressBar`: the
/// control itself says it is a browser's address bar, in browsers the app doesn't know too.
public struct FocusInfo: Equatable, Sendable {
    public var name: String
    public var editable: Bool
    public var inPage: Bool
    public var addressBar: Bool

    public init(name: String, editable: Bool, inPage: Bool, addressBar: Bool = false) {
        self.name = name
        self.editable = editable
        self.inPage = inPage
        self.addressBar = addressBar
    }
}

/// The focused field's text before the cursor. `caretKnown` is false when only the whole text could be read (the
/// cursor is then taken to be at the end); `hasSelection` when text is selected (edits are refused, since typing would
/// replace the selection); `editable` false for read-only text (pages, terminal output).
public struct CaretText: Equatable, Sendable {
    public var before: String
    public var caretKnown: Bool
    public var hasSelection: Bool
    public var editable: Bool

    public init(before: String, caretKnown: Bool, hasSelection: Bool = false, editable: Bool = true) {
        self.before = before
        self.caretKnown = caretKnown
        self.hasSelection = hasSelection
        self.editable = editable
    }
}

/// What has the keyboard focus, for typing (C#'s `FieldCheck`). ThumbFreeCore's `FieldCheck` has no `notText`.
public enum AssistantFieldCheck: Sendable {
    /// Positively confirmed not to be a password field.
    case safe

    case password

    /// The front window can't take synthesized input from this app (on Windows: it runs as administrator).
    case elevated

    /// The accessibility query failed or timed out; treated as unsafe.
    case unknown

    /// Nothing that takes text has the focus: the desktop, the Dock or the menu bar, or a list, button or link.
    /// Tap-to-dictate files the dictation on the idea board instead of typing it.
    case notText
}

/// The focused element as a dictation is about to be typed into it (`JarvisDesktop.typingProbe`), so whether the text
/// went in can be told after (`JarvisDesktop.typingLanded`).
public struct TypingProbe {
    /// The element, to tell it still has the focus.
    public var element: AnyObject?

    /// It positively takes typed text (an editable box, or a terminal's text): typing there isn't checked.
    public var confirmed: Bool

    /// Its text, length and selection in a form only the desktop reads; nil when they can't be read, and then whether
    /// the text went in can't be told.
    public var fingerprint: String?

    public init(element: AnyObject?, confirmed: Bool, fingerprint: String?) {
        self.element = element
        self.confirmed = confirmed
        self.fingerprint = fingerprint
    }
}

/// A typing with line breaks (`JarvisDesktop.typeText(_:newLineKeys:)`) failed after some of it went in: its first
/// `typedLines` lines did (with the line breaks between them), the rest didn't. A typing that fails before anything
/// goes out throws its error as it is. Its message is the failure's.
public struct TypingInterrupted: Error, LocalizedError {
    public var typedLines: Int
    public var failure: Error

    public init(typedLines: Int, failure: Error) {
        self.typedLines = typedLines
        self.failure = failure
    }

    public var errorDescription: String? {
        (failure as? LocalizedError)?.errorDescription ?? failure.localizedDescription
    }

    /// The error that stopped a typing, whether some of it went in or not.
    public static func cause(_ error: Error) -> Error {
        (error as? TypingInterrupted)?.failure ?? error
    }
}

/// How a window is shown.
public enum WindowShow: Sendable {
    case normal
    case minimized
    case maximized
}

/// The front window's default button (`JarvisDesktop.describeDefaultButton`).
public enum DefaultButtonInfo: Equatable, Sendable {
    /// The window has none.
    case noButton

    /// Its accessible name ("Erase", "Send"). An empty one means its title couldn't be read, and counts as unknown.
    case named(String)

    /// It couldn't be read.
    case unknown
}

/// A top-level app window: where it is and how it's shown, for the AI brain's view of the screen.
public struct DesktopWindow: Equatable, Sendable {
    public var window: WindowInfo
    public var show: WindowShow
    public var rect: ScreenRect?

    /// The usable part of the window's screen (without the menu bar and the Dock).
    public var workArea: ScreenRect?

    public init(window: WindowInfo, show: WindowShow, rect: ScreenRect? = nil, workArea: ScreenRect? = nil) {
        self.window = window
        self.show = show
        self.rect = rect
        self.workArea = workArea
    }
}

/// The assistant's operating-system side effects (C#'s `IDesktop`): Accessibility, NSWorkspace and CGEvent on the Mac
/// (VoiceAssistantMac), faked in tests. Methods that wait can throw `CancellationError` when their task is cancelled,
/// as C#'s take a `CancellationToken`; typing and keys throw what the platform reports, and typing stops there.
public protocol JarvisDesktop: AnyObject {
    /// The window that has the keyboard focus. On the Mac its `processName` is the bundle identifier of the app that
    /// has the keyboard focus (the system-wide Accessibility element's `AXFocusedApplication`), not
    /// `NSWorkspace.frontmostApplication`: Spotlight, Raycast, Alfred and LaunchBar show panels without activating
    /// their app, so the frontmost app would be the one behind the panel. The brain's checks (`brainPlatform`) read it.
    func foregroundWindow() -> WindowInfo?

    /// Opens or activates the app. With `newWindow`, an already-running app with `AppEntry.newWindowKeys` gets a fresh
    /// window. A successful result without a window means the launch was requested but the window couldn't be found.
    func openOrActivate(_ app: AppEntry, newWindow: Bool) async throws -> DesktopResult

    /// Verifies the focused control can take text and, for a profile with an `AppEntry.textArea`, focuses it.
    func prepareTextTarget(_ window: WindowInfo, profile: AppEntry?) async throws -> TextTargetResult

    /// Finds an edit box named like "search" in the window and focuses it.
    func focusSearchBox(_ window: WindowInfo) async throws -> TextTargetResult

    func checkFocusedField() -> AssistantFieldCheck

    /// True if the focused text field already ends in a non-space character (so dictation needs a leading space); nil
    /// if unknown.
    func focusedTextEndsWithNonWhitespace() -> Bool?

    func typeText(_ text: String) throws

    /// Types `text`, pressing `newLineKeys` for each line break. Every typing with line breaks comes here, and the "new
    /// line" command too, so a desktop can refuse a whole typing, its line breaks included (the Mac's does while secure
    /// input is on); keys asked for by name stay with `pressKeys`. Default: `typeText` for each line's text and
    /// `pressKeys` for each line break, in order, as the C# does. A failure after some of it went in throws
    /// `TypingInterrupted` with the lines that did (each `typeText` of a line goes in whole or not at all).
    func typeText(_ text: String, newLineKeys: String) throws

    /// Presses a chord such as "Shift+Enter" or one from a `ShortcutKeys`.
    func pressKeys(_ chord: String) throws

    func backspace(_ count: Int) throws

    /// The focused text field's text before the cursor (at most the last few thousand characters), so spoken edits can
    /// find words and sentences. Nil if the field's text can't be read. Default: nil.
    func readTextBeforeCaret() -> CaretText?

    /// The focused box as dictation's smart formatting sees it (`DictationTarget`); nil when it can't be read. Default:
    /// nil. Without it, dictation is shaped as for a box that takes line breaks, with unknown text before the cursor:
    /// only smart formatting, when it's on, changes what's typed.
    func dictationTarget() -> DictationTarget?

    /// The text selected in the focused box, which "make this more formal" rewrites; nil when nothing is selected, in
    /// a password box, or when it can't be read. Default: nil.
    func selectedText() -> String?

    /// The focused element, to tell later whether it still has the focus (`isStillFocused`): live typing types into
    /// one box only. Nil when it can't be read. Default: nil, and then only the window is compared.
    func focusedBox() -> AnyObject?

    /// Whether `box` (from `focusedBox`) has the focus now; nil when that can't be told in time. Default: nil.
    func isStillFocused(_ box: AnyObject) -> Bool?

    /// The focused element, read just before a dictation is typed; nil when nothing has the focus, for a password box,
    /// or when it can't be read in time. Default: nil (nothing is checked after typing).
    func typingProbe() -> TypingProbe?

    /// After typing at `before`'s element: true when its text changed, false when it can still be read and stayed the
    /// same (after a short wait for the app to take the text in), nil when that can't be told (no fingerprint, the
    /// focus moved, or no answer). Default: nil.
    func typingLanded(_ before: TypingProbe) -> Bool?

    /// What a typing threw means a password is being typed (secure input): the text is then kept nowhere. Default:
    /// false.
    func refusedForPassword(_ error: Error) -> Bool

    /// Presses the chord `count` times (arrow keys for edits). Default: `pressKeys`, `count` times.
    func pressKeysRepeated(_ chord: String, _ count: Int) throws

    // Navigation (tabs, clicking by name, choosing a text box). The defaults say it isn't supported.

    /// The window's bounds in screen pixels, for "on the left / right" hints.
    func windowRect(_ window: WindowInfo) -> ScreenRect?

    /// Named, enabled, visible elements the user could click (buttons, links, tabs, list, tree and menu items).
    func listClickable(_ window: WindowInfo) async throws -> [UiElement]

    /// Enabled leaf menu items in the app's menu bar (`File › Take Photo`, etc.), for clicking by name and for the AI
    /// brain when no button in the window matches; never numbered by "Show numbers". Default: `[]`.
    func listMenuItems(_ window: WindowInfo) async throws -> [UiElement]

    /// Visible, enabled text boxes in the window that aren't password fields.
    func listTextBoxes(_ window: WindowInfo) async throws -> [UiElement]

    /// Tabs of every open browser window, the front-most window first, in tab-strip order.
    func listTabs() async throws -> [BrowserTab]

    /// Brings the tab's window to the front, selects the tab, and verifies it is the active tab.
    func selectTab(_ tab: BrowserTab) async throws -> DesktopResult

    /// Activates the element (press, select, toggle, expand), falling back to a real click on its centre.
    func click(_ element: UiElement) async throws -> DesktopResult

    /// Focuses the text box and verifies the focus landed in it.
    func focusTextBox(_ box: UiElement) async throws -> TextTargetResult

    // The AI brain (windows-voice-assistant docs/design/ai-brain.md): the open windows, bringing one to the front or
    // zooming it, opening web pages.

    /// Top-level app windows (not the assistant's own), the front-most first.
    func listWindows() async throws -> [DesktopWindow]

    /// Restores the window if minimized, brings it to the front and verifies it is there.
    func activateWindow(_ window: WindowInfo) async throws -> DesktopResult

    /// Makes the window fill the usable part of its screen, as maximizing does. No Mac key does it
    /// (`ShortcutKeys.Maximize.zoomThroughAccessibility`), so where a plan presses Windows' maximize keys the brain
    /// zooms the window in front with this instead (`BrainKeyPress.zooms`). Default: it isn't supported.
    func zoom(_ window: WindowInfo) async throws -> DesktopResult

    /// Opens an http(s) page in a new tab of the browser in front, else the default browser; the result's window is the
    /// browser when it came to the front. It opens `link.url`, never `absoluteUri`, which keeps .NET's Unicode host.
    func openURL(_ link: WebLink) async throws -> DesktopResult

    /// An explicit browser must be honored or reported unavailable, never replaced by the default.
    func openURL(_ link: WebLink, in browser: WebBrowser?) async throws -> DesktopResult

    /// What has the keyboard focus in the front window, for the brain's typing and Enter checks; nil if unknown.
    func describeFocus() -> FocusInfo?

    /// The frame of the element with the keyboard focus, in Accessibility's coordinates, read quickly (about 0.1 s at
    /// most): the pointer follows commands that move the focus with keys ("go to the address bar", "new tab"). Nil
    /// when nothing has the focus, it has no frame, or there's no answer in time. It may be called from another thread
    /// while the controller goes on. Default: nil.
    func focusedFrame() -> ScreenRect?

    /// The front window's default button, which Return presses on the Mac whatever has the focus (`AXDefaultButton`:
    /// an alert's "Erase", a sheet's "Send"). On the Mac the brain asks before a key that submits when it sends,
    /// deletes or runs something, and when it can't be read; Windows doesn't read it. Default: `.unknown`, so a Mac
    /// desktop that doesn't read it asks.
    func describeDefaultButton() -> DefaultButtonInfo

    /// The name of the window's app as its user sees it (on the Mac `NSRunningApplication.localizedName`), for labels,
    /// messages and the brain's view of the screen; nil if unknown. Windows names apps from window titles and process
    /// names, as the C# does, and doesn't ask. Default: nil.
    func appName(_ window: WindowInfo) -> String?

    /// The platform's meanings for the brain's limits: where it never types, the browsers and the file manager, the
    /// button words, program files and keys. No default, so a desktop can't get another platform's by leaving it out.
    var brainPlatform: BrainPlatform { get }

    /// A window where text or keys can run a command: the brain never types or presses keys there. Default:
    /// `BrainSafety.isCommandWindow` with `brainPlatform`; a platform adds the windows it recognises.
    func isCommandWindow(_ window: WindowInfo) -> Bool
}

extension JarvisDesktop {
    public func typeText(_ text: String, newLineKeys: String) throws {
        var wentOut = false
        for (i, line) in DotNet.split(text, ["\n"]).enumerated() {
            do {
                if i > 0 {
                    try pressKeys(newLineKeys)
                    wentOut = true
                }

                if !line.isEmpty {
                    try typeText(line)
                    wentOut = true
                }
            } catch {
                guard wentOut else { throw error }
                throw TypingInterrupted(typedLines: i, failure: error)
            }
        }
    }

    public func readTextBeforeCaret() -> CaretText? { nil }

    public func dictationTarget() -> DictationTarget? { nil }

    public func selectedText() -> String? { nil }

    public func focusedBox() -> AnyObject? { nil }

    public func isStillFocused(_ box: AnyObject) -> Bool? { nil }

    public func typingProbe() -> TypingProbe? { nil }

    public func typingLanded(_ before: TypingProbe) -> Bool? { nil }

    public func refusedForPassword(_ error: Error) -> Bool { false }

    public func pressKeysRepeated(_ chord: String, _ count: Int) throws {
        for _ in 0..<max(0, count) {
            try pressKeys(chord)
        }
    }

    public func windowRect(_ window: WindowInfo) -> ScreenRect? { nil }

    public func listClickable(_ window: WindowInfo) async throws -> [UiElement] { [] }

    public func listMenuItems(_ window: WindowInfo) async throws -> [UiElement] { [] }

    public func listTextBoxes(_ window: WindowInfo) async throws -> [UiElement] { [] }

    public func listTabs() async throws -> [BrowserTab] { [] }

    public func selectTab(_ tab: BrowserTab) async throws -> DesktopResult {
        .fail("Switching tabs isn't supported here.")
    }

    public func click(_ element: UiElement) async throws -> DesktopResult { .fail("Clicking isn't supported here.") }

    public func focusTextBox(_ box: UiElement) async throws -> TextTargetResult {
        TextTargetResult(success: false, message: "Choosing a text box isn't supported here.")
    }

    public func listWindows() async throws -> [DesktopWindow] { [] }

    public func activateWindow(_ window: WindowInfo) async throws -> DesktopResult {
        .fail("Switching windows isn't supported here.")
    }

    public func zoom(_ window: WindowInfo) async throws -> DesktopResult {
        .fail("Zooming windows isn't supported here.")
    }

    public func openURL(_ link: WebLink) async throws -> DesktopResult {
        .fail("Opening web pages isn't supported here.")
    }

    public func openURL(_ link: WebLink, in browser: WebBrowser?) async throws -> DesktopResult {
        if let browser { return .fail("Opening pages in \(browser.rawValue) isn't supported here.") }
        return try await openURL(link)
    }

    public func describeFocus() -> FocusInfo? { nil }

    public func focusedFrame() -> ScreenRect? { nil }

    public func describeDefaultButton() -> DefaultButtonInfo { .unknown }

    public func appName(_ window: WindowInfo) -> String? { nil }

    public func isCommandWindow(_ window: WindowInfo) -> Bool { BrainSafety.isCommandWindow(window, brainPlatform) }
}
