import AppKit
import ThumbFreeMac
import VoiceAssistantCore

/// The hotkeys the menu shows by its items, as macOS writes shortcuts ("⌃⇧Space"); empty for one that isn't set.
public struct MenuHotkeys: Equatable, Sendable {
    /// Pauses and resumes listening (the `hotkey` setting).
    public var pause: String
    /// Pastes the last dictation again (`pasteLastHotkey`).
    public var pasteLast: String
    /// Switches the dictation language (`dictationLanguageHotkey`).
    public var language: String
    /// Opens Quick Entry (`quickCaptureHotkey`).
    public var quickCapture: String

    /// The Mac's defaults: ⌃⇧Space, ⌃⇧Z, ⌃⇧H and ⌃⇧N.
    public init(
        pause: String = "⌃⇧Space", pasteLast: String = "⌃⇧Z", language: String = "⌃⇧H", quickCapture: String = "⌃⇧N"
    ) {
        self.pause = pause
        self.pasteLast = pasteLast
        self.language = language
        self.quickCapture = quickCapture
    }
}

/// What the menu shows ticked or offers, read each time it opens (Windows' `menu.Opening`).
public struct MenuState: Equatable, Sendable {
    /// Dictation is in Hindi + English, with the fast model or, when `accurate`, the larger one.
    public var hinglish: Bool
    public var accurate: Bool
    /// Full details for the active glass; always shown for the plain panel.
    public var pillAlwaysShown: Bool
    /// "Start when I log in" is on.
    public var startsAtLogin: Bool
    /// There's dictated text that couldn't be typed (the pill said "The text is in the menu bar."), as the assistant
    /// host's `untypedTextChanged` last said: "Copy text that wasn't typed" shows only then. The menu never holds the
    /// text itself.
    public var hasUntypedText: Bool
    /// The menu offers compact/expanded details, never a permanent idle bubble.
    public var glassEnabled: Bool
    /// The words of the note captured in the last `BoardStore.undoWindow` seconds (by voice, dictation or Quick
    /// Entry): "Undo last capture" shows only then.
    public var lastCapture: String?

    public init(
        hinglish: Bool = false, accurate: Bool = false, pillAlwaysShown: Bool = true, startsAtLogin: Bool = false,
        hasUntypedText: Bool = false, glassEnabled: Bool = false, lastCapture: String? = nil
    ) {
        self.hinglish = hinglish
        self.accurate = accurate
        self.pillAlwaysShown = pillAlwaysShown
        self.startsAtLogin = startsAtLogin
        self.hasUntypedText = hasUntypedText
        self.glassEnabled = glassEnabled
        self.lastCapture = lastCapture
    }
}

/// What the menu asks of the app: Windows' `TrayIcon` calls on the assistant host, the pill, `StartupRegistration` and
/// the app.
public struct MenuActions {
    /// Opens the window at a page; the idea board opens as the board does (Windows' `OpenPage`).
    public var open: @MainActor (AppPage) -> Void
    /// Pauses listening, or starts it (the host's `ToggleListening`).
    public var toggleListening: @MainActor () -> Void
    public var pasteLast: @MainActor () -> Void
    /// English, or Hindi + English with the fast or the accurate model (the host's `SetDictationLanguage`).
    public var setDictationLanguage: @MainActor (_ hinglish: Bool, _ accurate: Bool) -> Void
    /// Copies the text that wasn't typed and forgets it: the host's `copyUntypedText` (Windows' `CopyUntypedText`).
    public var copyUntyped: @MainActor () -> Void
    /// The pill always on screen, or only while it has something to show (the pill's `minimized`).
    public var setPillAlwaysShown: @MainActor (Bool) -> Void
    /// "Start when I log in" on or off.
    public var setStartsAtLogin: @MainActor (Bool) -> Void
    /// Opens the first-run guide.
    public var showGuide: @MainActor () -> Void
    /// Ends the live avatar session.
    public var endAvatarSession: @MainActor () -> Void
    /// Opens Quick Entry.
    public var quickCapture: @MainActor () -> Void
    /// Removes the note captured last (`MenuState.lastCapture`).
    public var undoCapture: @MainActor () -> Void
    public var quit: @MainActor () -> Void
    /// The ticks, now.
    public var state: @MainActor () -> MenuState

    public init(
        open: @escaping @MainActor (AppPage) -> Void,
        toggleListening: @escaping @MainActor () -> Void,
        pasteLast: @escaping @MainActor () -> Void,
        setDictationLanguage: @escaping @MainActor (_ hinglish: Bool, _ accurate: Bool) -> Void,
        copyUntyped: @escaping @MainActor () -> Void,
        setPillAlwaysShown: @escaping @MainActor (Bool) -> Void,
        setStartsAtLogin: @escaping @MainActor (Bool) -> Void,
        showGuide: @escaping @MainActor () -> Void = {},
        endAvatarSession: @escaping @MainActor () -> Void = {},
        quickCapture: @escaping @MainActor () -> Void = {},
        undoCapture: @escaping @MainActor () -> Void = {},
        quit: @escaping @MainActor () -> Void,
        state: @escaping @MainActor () -> MenuState
    ) {
        self.open = open
        self.toggleListening = toggleListening
        self.pasteLast = pasteLast
        self.setDictationLanguage = setDictationLanguage
        self.copyUntyped = copyUntyped
        self.setPillAlwaysShown = setPillAlwaysShown
        self.setStartsAtLogin = setStartsAtLogin
        self.showGuide = showGuide
        self.endAvatarSession = endAvatarSession
        self.quickCapture = quickCapture
        self.undoCapture = undoCapture
        self.quit = quit
        self.state = state
    }
}

/// Voice Assistant's menu bar item (Windows' tray icon, `TrayIcon`): the Jarvis beacon with a dot for the mode, the
/// mode in its tooltip, and the menu (`StatusMenu`), which opens on a click as menu bar items' menus do. Its balloon
/// says short things by it.
@MainActor
public final class MenuBar {
    public let menu: StatusMenu

    private let item: NSStatusItem
    private let balloon = Balloon()
    private var images: [InteractionMode: NSImage] = [:]
    private var mode: InteractionMode?
    private var avatar: AvatarSessionStatus?
    private lazy var liveImage = AppLogo.menuBarImage(dot: StatusPill.Colours.live)

    public init(hotkeys: MenuHotkeys, actions: MenuActions) {
        menu = StatusMenu(hotkeys: hotkeys, actions: actions)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.menu = menu.menu
        item.button?.image = AppLogo.menuBarImage(dot: Self.dot(nil))
        item.button?.toolTip = "Voice Assistant"
        item.button?.setAccessibilityLabel("Voice Assistant")
    }

    /// The mode in the icon's dot, the tooltip and the menu's status line (Windows' `TrayIcon.Update`).
    public func update(_ mode: InteractionMode) {
        self.mode = mode
        menu.showMode(mode)
        refreshIcon()
    }

    /// The live avatar session (nil once it ends): a purple dot, the tooltip and the menu say so while it runs.
    public func showAvatarSession(_ status: AvatarSessionStatus?) {
        avatar = status
        menu.showAvatarSession(status)
        refreshIcon()
    }

    private func refreshIcon() {
        if let avatar {
            item.button?.image = liveImage
            item.button?.toolTip = "Voice Assistant — Live avatar session · \(avatar.label)"
            return
        }

        guard let mode else { return }
        if images[mode] == nil {
            images[mode] = AppLogo.menuBarImage(dot: Self.dot(mode))
        }

        item.button?.image = images[mode]
        item.button?.toolTip = "Voice Assistant — \(StatusMenu.label(mode))"
    }

    /// A short message by the icon for 4 seconds (Windows' `ShowBalloon`), with a warning sign unless `warning` is
    /// false; after the ones before it, which show one at a time.
    public func showBalloon(_ message: String, warning: Bool = true) {
        balloon.show(message, warning: warning, anchor: item.button?.window?.frame)
    }

    /// Takes the item out of the menu bar: the app is quitting.
    public func remove() {
        balloon.close()
        NSStatusBar.system.removeStatusItem(item)
    }

    /// The icon's dot for `mode`, as on Windows' tray icons: grey while paused (and starting), none while waiting for
    /// "Hey Jarvis", blue while listening for a command, red while typing.
    public static func dot(_ mode: InteractionMode?) -> Colour? {
        guard let mode else { return Colour(0x9AA0A6) }
        switch mode {
        case .paused: return Colour(0x9AA0A6)
        case .standby: return nil
        case .command: return Colour(0x4C8DF6)
        case .dictation: return Colour(0xEA4335)
        }
    }
}

/// The menu (Windows' tray menu, `TrayIcon`): open the window or the idea board, Quick capture… and, for 10 seconds
/// after a capture, Undo last capture; the status (with a warning under it
/// while ThumbFree runs too) and pausing or starting listening; pasting the last dictation; the dictation language;
/// copying the text that wasn't typed, while there's some; what you can say, Settings, the pill and starting at login;
/// and Quit. The hotkeys show as macOS shows shortcuts; ⌘, and ⌘Q are the Mac's for Settings and Quit. Built apart
/// from the menu bar item, so tests read it and click it.
@MainActor
public final class StatusMenu: NSObject, NSMenuDelegate {
    public let menu = NSMenu()

    let openApp = NSMenuItem()
    let liveAvatar = NSMenuItem()
    let ideaBoard = NSMenuItem()
    let quickCapture = NSMenuItem()
    let undoCapture = NSMenuItem()
    let statusLine = NSMenuItem()
    let liveLine = NSMenuItem()
    let endSession = NSMenuItem()
    let noteLine = NSMenuItem()
    let toggle = NSMenuItem()
    let pasteLast = NSMenuItem()
    let language = NSMenuItem()
    let english = NSMenuItem()
    let hinglish = NSMenuItem()
    let hinglishAccurate = NSMenuItem()
    let copyUntyped = NSMenuItem()
    let whatYouCanSay = NSMenuItem()
    let guide = NSMenuItem()
    let settings = NSMenuItem()
    let showPill = NSMenuItem()
    let startAtLogin = NSMenuItem()
    let quit = NSMenuItem()

    private let actions: MenuActions
    /// The pause hotkey after the pause item's title, when the menu can't show it as a shortcut.
    private var toggleSuffix = ""

    public init(hotkeys: MenuHotkeys, actions: MenuActions) {
        self.actions = actions
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        set(openApp, "Open Voice Assistant") { [weak self] in self?.actions.open(.home) }
        openApp.attributedTitle = NSAttributedString(
            string: openApp.title,
            attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize)])
        set(liveAvatar, "Live avatar") { [weak self] in self?.actions.open(.avatar) }
        set(ideaBoard, "Idea board") { [weak self] in self?.actions.open(.ideas) }
        set(quickCapture, "Quick capture…") { [weak self] in self?.actions.quickCapture() }
        quickCapture.title += Self.show(hotkeys.quickCapture, on: quickCapture)
        set(undoCapture, "Undo last capture") { [weak self] in self?.actions.undoCapture() }
        undoCapture.isHidden = true
        set(statusLine, "Starting…")
        set(liveLine, "")
        liveLine.isHidden = true
        set(endSession, "End live session") { [weak self] in self?.actions.endAvatarSession() }
        endSession.isHidden = true
        set(noteLine, "")
        noteLine.isHidden = true
        set(toggle, "Start listening") { [weak self] in self?.actions.toggleListening() }
        toggleSuffix = Self.show(hotkeys.pause, on: toggle)
        toggle.title += toggleSuffix
        set(pasteLast, "Paste last dictation") { [weak self] in self?.actions.pasteLast() }
        pasteLast.title += Self.show(hotkeys.pasteLast, on: pasteLast)
        // The hotkey switches between English and whichever Hindi + English mode was chosen last.
        set(language, hotkeys.language.isEmpty ? "Dictation language" : "Dictation language (\(hotkeys.language))")
        set(english, "English") { [weak self] in self?.actions.setDictationLanguage(false, false) }
        set(hinglish, "Hindi + English — fast (typed in Roman letters)") { [weak self] in
            self?.actions.setDictationLanguage(true, false)
        }

        set(hinglishAccurate, "Hindi + English — accurate (slower; 830 MB download)") { [weak self] in
            self?.actions.setDictationLanguage(true, true)
        }

        let languages = NSMenu()
        languages.autoenablesItems = false
        for choice in [english, hinglish, hinglishAccurate] {
            languages.addItem(choice)
        }

        language.submenu = languages
        language.isEnabled = true
        set(copyUntyped, "Copy text that wasn't typed") { [weak self] in self?.actions.copyUntyped() }
        set(whatYouCanSay, "What you can say") { [weak self] in self?.actions.open(.help) }
        set(guide, "Show the guide again") { [weak self] in self?.actions.showGuide() }
        set(settings, "Settings…") { [weak self] in self?.actions.open(.settings) }
        settings.keyEquivalent = ","
        settings.keyEquivalentModifierMask = [.command]
        set(showPill, "Always show status pill") { [weak self] in
            guard let self else { return }
            self.actions.setPillAlwaysShown(!self.actions.state().pillAlwaysShown)
        }

        set(startAtLogin, "Start when I log in") { [weak self] in
            guard let self else { return }
            self.actions.setStartsAtLogin(!self.actions.state().startsAtLogin)
        }

        set(quit, "Quit Voice Assistant") { [weak self] in self?.actions.quit() }
        quit.keyEquivalent = "q"
        quit.keyEquivalentModifierMask = [.command]
        for item in [
            openApp, liveAvatar, ideaBoard, quickCapture, undoCapture, NSMenuItem.separator(), liveLine, endSession, statusLine, noteLine, toggle,
            pasteLast, language,
            copyUntyped, NSMenuItem.separator(), whatYouCanSay, guide, settings, showPill, startAtLogin,
            NSMenuItem.separator(), quit,
        ] {
            menu.addItem(item)
        }

        prepare()
    }

    /// The mode in the status line, and whether the pause item pauses or starts listening (Windows' `TrayIcon.Update`).
    public func showMode(_ mode: InteractionMode) {
        statusLine.title = Self.label(mode)
        let action = mode == .paused ? "Start listening" : "Pause listening"
        toggle.title = action + toggleSuffix
    }

    /// The live avatar session above the status line, with "End live session", while it runs; nil hides both.
    public func showAvatarSession(_ status: AvatarSessionStatus?) {
        liveLine.title = status.map { "Live avatar session · \($0.label)" } ?? ""
        liveLine.isHidden = status == nil
        endSession.isHidden = status == nil
        liveAvatar.state = status == nil ? .off : .on
    }

    /// A warning under the status line while it holds, as ThumbFree's menu shows that Jarvis runs too: that ThumbFree
    /// runs too, with the same key. Nil hides it.
    public func showNote(_ note: String?) {
        noteLine.title = note ?? ""
        noteLine.isHidden = note == nil
    }

    /// Brings the menu up to date before it opens (Windows' `menu.Opening`): the ticks, and the text that wasn't typed.
    public func prepare() {
        let state = actions.state()
        showPill.title = state.glassEnabled ? StatusPill.expandedGlassTitle : "Always show status pill"
        showPill.state = state.pillAlwaysShown ? .on : .off
        startAtLogin.state = state.startsAtLogin ? .on : .off
        english.state = state.hinglish ? .off : .on
        hinglish.state = state.hinglish && !state.accurate ? .on : .off
        hinglishAccurate.state = state.hinglish && state.accurate ? .on : .off
        copyUntyped.isHidden = !state.hasUntypedText
        undoCapture.isHidden = state.lastCapture == nil
        undoCapture.title = state.lastCapture.map { "Undo last capture (“\(Self.short($0))”)" } ?? "Undo last capture"
    }

    /// A capture's words, cut to fit a menu item.
    private static func short(_ text: String) -> String {
        text.count <= 32 ? text : String(text.prefix(31)) + "…"
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        prepare()
    }

    /// What the status line says for `mode`.
    static func label(_ mode: InteractionMode) -> String {
        switch mode {
        case .dictation: return "Typing"
        case .command: return "Listening for commands"
        case .standby: return "Waiting for “Hey Jarvis”"
        case .paused: return "Paused (microphone off)"
        }
    }

    /// A shortcut as macOS writes it ("⌃⇧Space", "⌃⇧Z", "⌥⌘F5") as a menu item's key equivalent; nil for one without a
    /// modifier, or with a key that a menu can't show.
    static func keyEquivalent(_ shortcut: String) -> (key: String, modifiers: NSEvent.ModifierFlags)? {
        var modifiers: NSEvent.ModifierFlags = []
        var key = Substring(shortcut)
        while let glyph = key.first, let modifier = modifierGlyphs[glyph] {
            modifiers.insert(modifier)
            key = key.dropFirst()
        }

        guard !modifiers.isEmpty, !key.isEmpty else { return nil }
        if let named = namedKeys[String(key)] {
            return (named, modifiers)
        }

        if key.count == 1 {
            return (key.lowercased(), modifiers)
        }

        if key.first == "F", let number = Int(key.dropFirst()), (1...20).contains(number) {
            return (functionKey(NSF1FunctionKey + number - 1), modifiers)
        }

        return nil
    }

    /// Tests: what clicking `item` does.
    func click(_ item: NSMenuItem) {
        (item.representedObject as? MenuItemAction)?.run()
    }

    private static let modifierGlyphs: [Character: NSEvent.ModifierFlags] = [
        "⌃": .control, "⌥": .option, "⇧": .shift, "⌘": .command,
    ]

    private static let namedKeys: [String: String] = [
        "Space": " ", "Return": "\r", "Tab": "\t", "Esc": "\u{1B}", "Delete": "\u{8}",
        "←": functionKey(NSLeftArrowFunctionKey), "→": functionKey(NSRightArrowFunctionKey),
        "↑": functionKey(NSUpArrowFunctionKey), "↓": functionKey(NSDownArrowFunctionKey),
    ]

    /// The character AppKit stands for a function or arrow key with.
    private static func functionKey(_ code: Int) -> String {
        Unicode.Scalar(UInt32(code)).map { String(Character($0)) } ?? ""
    }

    /// Shows `shortcut` by `item` as macOS shows shortcuts. One a menu can't show is returned to go after the title.
    private static func show(_ shortcut: String, on item: NSMenuItem) -> String {
        guard !shortcut.isEmpty else { return "" }
        guard let equivalent = keyEquivalent(shortcut) else { return " (\(shortcut))" }
        item.keyEquivalent = equivalent.key
        item.keyEquivalentModifierMask = equivalent.modifiers
        return ""
    }

    /// A title, and what clicking does; without an action the item is a line of text.
    private func set(_ item: NSMenuItem, _ title: String, _ action: (@MainActor () -> Void)? = nil) {
        item.title = title
        guard let action else {
            item.isEnabled = false
            return
        }

        item.target = self
        item.action = #selector(clicked(_:))
        item.representedObject = MenuItemAction(action)
        item.isEnabled = true
    }

    @objc private func clicked(_ sender: NSMenuItem) {
        click(sender)
    }
}

/// What a menu item does when it's clicked.
private final class MenuItemAction {
    let run: @MainActor () -> Void

    init(_ run: @escaping @MainActor () -> Void) {
        self.run = run
    }
}
