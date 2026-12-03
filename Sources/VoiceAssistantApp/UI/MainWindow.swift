import AppKit
import SwiftUI
import ThumbFreeMac
import VoiceAssistantBoard
import VoiceAssistantCore

/// The window's state (windows-voice-assistant `MainWindow`'s): the page that's open, the list the board opened at,
/// and the pages' models.
@MainActor
public final class WindowModel: ObservableObject {
    @Published public private(set) var page = AppPage.home
    /// The list "show my reminders" opened the board at, which the board lights up; nil for the whole board.
    @Published public private(set) var boardList: BoardList?

    public let home: HomeModel
    public let settings: SettingsModel
    public let help: HelpModel
    /// The idea board's page.
    public let board: BoardModel
    /// History's page; nil: the window has none.
    public let history: HistoryModel?
    /// Live human avatar mode (3D Human w/ Gestures + Photorealistic Face + Option C Hybrid Voice).
    public let avatar: AvatarModel

    public init(
        home: HomeModel, settings: SettingsModel, help: HelpModel, board: BoardModel, history: HistoryModel? = nil,
        avatar: AvatarModel? = nil
    ) {
        self.home = home
        self.settings = settings
        self.help = help
        self.board = board
        self.history = history
        self.avatar = avatar ?? AvatarModel(
            paths: AppPaths(data: NSTemporaryDirectory(), logs: NSTemporaryDirectory()),
            assistant: IdleAssistantControls(),
            secrets: MemoryAvatarSecretStore(),
            autoAnimate: false)
    }

    /// Opens `page`, as its button in the sidebar does (Windows' `ShowPage`): the board opens whole.
    public func show(_ page: AppPage) {
        boardList = nil
        self.page = page
        avatar.setMainPageVisible(page == .avatar)
    }

    /// Opens the board at the smart list that answers `list` ("show my reminders": Today or Upcoming; "show my board":
    /// the Inbox while it has notes), lighting it up for a moment (Windows' `ShowBoard`).
    public func showBoard(_ list: BoardList?) {
        boardList = list
        page = .ideas
        avatar.setMainPageVisible(false)
        board.open(list)
    }

    /// Reads again what may have changed while the window was away, as it shows or comes forward: what macOS allows,
    /// which reminders are due (on Home and the board), "Start when I log in" and the AI brain.
    public func refresh() {
        home.refreshPermissions()
        home.refreshReminders()
        board.refresh()
        settings.refresh()
        history?.refresh()
    }
}

/// The app's window (windows-voice-assistant `MainWindow`): Home, the idea board, Settings and "What you can say",
/// with the sidebar to move between them. It follows the Mac's appearance, Light or Dark. Closing it hides it and
/// the assistant keeps running in the menu bar, as it says the first time; Quit Voice Assistant (⌘Q) quits. While it's
/// in front, the app's menu gives it the Mac's keys: ⌘, for Settings, ⌘W, ⌘M, ⌘H and ⌘Q, and the Edit menu's for its
/// text boxes (macOS doesn't show the menus of an app that lives in the menu bar, but their keys work).
@MainActor
public final class MainWindow: NSObject, NSWindowDelegate {
    /// What the app says the first time the window is closed (Windows' tray balloon).
    public static let stillRunning =
        "Voice Assistant is still running in the menu bar. Click its icon › Quit Voice Assistant to quit."

    /// Its size when it opens, and the least it can be made (Windows' Width, Height, MinWidth and MinHeight).
    public static let size = CGSize(width: 1180, height: 760)
    public static let minimumSize = CGSize(width: 900, height: 560)

    public let model: WindowModel

    /// The app is in the Dock and ⌘-Tab while the window is open, and only in the menu bar otherwise. The app turns
    /// it on; tests leave it off.
    public static var managesDockPresence = false

    private let window: NSWindow
    private let content: NSHostingView<MainWindowView>
    private let companionPanel: AvatarCompanionPanel
    private let notice: @MainActor (_ message: String, _ warning: Bool) -> Void
    private var toldAboutMenuBar = false

    /// - Parameters:
    ///   - settings: The settings as read at launch.
    ///   - paths: Where settings.json and the logs are.
    ///   - board: The idea board: its page, and Home's "Coming up".
    ///   - assistant: The assistant host.
    ///   - brain: The AI brain; nil while it's switched off.
    ///   - keys: The keys the texts name.
    ///   - startAtLogin: "Start when I log in".
    ///   - restart: Starts a fresh copy of the app, with its window open when `windowVisible` ("Save and restart").
    ///   - notice: Says something by the menu bar icon (Windows' tray balloon), with a warning sign when `warning`:
    ///     that the app still runs, the first time the window is closed; what went wrong, when the board can't save a
    ///     change (Windows' "Something went wrong").
    ///   - permissions: What macOS allows, for Home's "Permissions needed".
    ///   - opener: Finder, TextEdit and System Settings.
    public init(
        settings: AppSettings, paths: AppPaths, board: BoardStore, assistant: AssistantControls,
        brain: BrainControls?, keys: KeyNames, startAtLogin: StartAtLogin,
        restart: @escaping @MainActor (_ windowVisible: Bool) -> Void,
        notice: @escaping @MainActor (_ message: String, _ warning: Bool) -> Void,
        permissions: Permissions = Permissions(), opener: FileOpener = WorkspaceOpener(), history: HistoryModel? = nil,
        desktop: DesktopParts? = nil, chatBrain: BrainModel? = nil, boardAI: BoardAssistant? = nil
    ) {
        let window = Self.makeWindow()
        let ideas = BoardModel(
            board: board, keys: keys, report: { (problem: String) in notice(problem, true) }, ai: boardAI)
        let avatar = AvatarModel(
            paths: paths,
            assistant: assistant,
            desktop: desktop?.desktop,
            apps: settings.apps,
            board: board,
            replies: AvatarReplyService.standard(
                brain: settings.brainEnabled ? chatBrain : nil, once: AvatarToolBridge.defaultCopilotCLIRunner))
        if settings.discoverStartMenuApps, let discover = desktop?.discoverApps {
            let configuredApps = settings.apps
            Task.detached(priority: .utility) { [weak avatar] in
                let discovered = discover()
                await MainActor.run { [weak avatar] in
                    avatar?.updateDiscoveredApps(configuredApps + discovered)
                }
            }
        }
        let model = WindowModel(
            home: HomeModel(
                assistant: assistant, board: board, keys: keys, permissions: permissions,
                dictationKeyOn: settings.pushToTalk),
            settings: SettingsModel(
                settings: settings, paths: paths, assistant: assistant, brain: brain, keys: keys,
                startAtLogin: startAtLogin, restart: { [weak window] in restart(window?.isVisible ?? false) },
                opener: opener),
            help: HelpModel(keys: keys), board: ideas, history: history, avatar: avatar)
        let content = NSHostingView(rootView: MainWindowView(model: model))
        content.sizingOptions = [.minSize]
        let companion = AvatarCompanionPanel(model: avatar)
        self.model = model
        self.window = window
        self.content = content
        self.companionPanel = companion
        self.notice = notice
        super.init()
        companion.onExpandWindow = { [weak self] in self?.open(.avatar) }
        model.home.openBoard = { [weak self] list in self?.showBoard(list) }
        avatar.onOpenBoard = { [weak self] list in self?.showBoard(list) }
        avatar.onToggleFloatingCompanion = { [weak companion] visible in
            companion?.setVisible(visible)
        }
        if avatar.settings.floatingCompanionVisible {
            companion.setVisible(true)
        }
        window.contentView = content
        window.delegate = self
        window.center()
        NSApplication.shared.mainMenu = mainMenu()
    }

    /// The window as a modern Mac app's: the sidebar reaching up under the title bar, which has no title text (the
    /// sidebar names the app; Mission Control and VoiceOver still read "Voice Assistant"), and the Mac's appearance,
    /// Light or Dark.
    static func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered,
            defer: true)
        window.title = "Voice Assistant"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentMinSize = minimumSize
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.backgroundColor = .windowBackgroundColor
        return window
    }

    /// The window is on the screen (so a restart opens it again).
    public var isVisible: Bool { window.isVisible }

    /// macOS hasn't given a permission the assistant needs: Home's card lists it, so the app opens the window at Home.
    public var permissionsNeeded: Bool { !model.home.permissions.isEmpty }

    /// Shows the window and brings it forward, out of the Dock if it was minimized (Windows' `Bring`); its contents
    /// fade in when it wasn't showing. A voice command or a second launch isn't a click in the app, so macOS may keep
    /// another app active (and the window may not become key): the window still comes to the front, with its pages
    /// read again.
    public func bring() {
        let wasVisible = window.isVisible
        model.refresh()
        if NSApp.isHidden {
            NSApp.unhide(nil)
        }

        if window.isMiniaturized {
            window.deminiaturize(nil)
        }

        setDockPresence(true)
        if #available(macOS 14, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }

        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        model.avatar.setMainPageVisible(model.page == .avatar)
        if !wasVisible {
            fadeIn()
        }
    }

    /// A page from the menu bar (App's `OpenPage`): the board as "show my board" opens it, another page brought
    /// forward.
    public func open(_ page: AppPage) {
        if page == .ideas {
            showBoard(nil)
            return
        }

        bring()
        model.show(page)
    }

    /// Opens the window at the board, highlighting `list` (Windows' `ShowBoard`; the host's `showBoardRequested`).
    public func showBoard(_ list: BoardList?) {
        bring()
        model.showBoard(list)
    }

    /// Opens the window at the board with the weekly review's sheet ("Hey Jarvis, weekly review", its reminder card).
    public func showWeeklyReview() {
        bring()
        if model.page != .ideas {
            model.show(.ideas)
        }

        model.board.startWeeklyReview()
    }

    /// A status from the assistant: Home's mode and recent activity.
    public func showStatus(_ update: AssistantStatus) {
        model.home.showStatus(update)
    }

    /// The dictation language changed (the hotkey, the menu): Home's choice follows.
    public func setDictationLanguage(hinglish: Bool, accurate: Bool) {
        model.home.setDictationLanguage(hinglish: hinglish, accurate: accurate)
    }

    /// The AI brain's status changed: Settings' card follows.
    public func brainChanged() {
        model.settings.brainChanged()
    }

    /// Closing hides the window (Windows' `OnClosing`).
    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        hide()
        return false
    }

    /// Back in front, perhaps from System Settings: what macOS allows, the login item and the times may have changed.
    public func windowDidBecomeKey(_ notification: Notification) {
        model.refresh()
    }

    /// Another app (or the app hidden, or the window minimized) took the keyboard: a note being edited is saved, as
    /// Windows' editor saves when its window loses the keyboard. Not when the keyboard went to one of this window's own
    /// child windows: the board's editor popover. While the app stays active the window taking the keyboard may not be
    /// key yet, so that's looked at once it is.
    public func windowDidResignKey(_ notification: Notification) {
        guard !Self.belongs(NSApp.keyWindow, to: window) else { return }
        guard NSApp.isActive else {
            finishEditing()
            return
        }

        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !Self.belongs(NSApp.keyWindow, to: self.window) else { return }
                self.finishEditing()
            }
        }
    }

    /// `key` is `window` or one of its child windows (a popover's) or sheets, however deep.
    static func belongs(_ key: NSWindow?, to window: NSWindow) -> Bool {
        var next = key
        while let shown = next {
            if shown === window {
                return true
            }

            next = shown.parent ?? shown.sheetParent
        }

        return false
    }

    /// Saves and closes a note being edited on the board: as the window closes, stops being the key window, or the
    /// app quits.
    public func finishEditing() {
        model.board.finishEdit(save: true)
    }

    /// Stops live avatar audio/sidecars and closes the floating companion panel on app exit.
    public func closeAvatar() {
        companionPanel.close()
        let avatar = model.avatar
        Task { @MainActor in
            await avatar.shutdown()
        }
    }

    public func shutdownAvatar() async {
        companionPanel.close()
        await model.avatar.shutdown()
    }

    public func observeAvatarSession(_ handler: @escaping @MainActor (AvatarSessionStatus?) -> Void) {
        model.avatar.onSessionStatus = handler
    }

    public func endAvatarSession() {
        let avatar = model.avatar
        Task { @MainActor in
            await avatar.stopSession()
        }
    }

    private func setDockPresence(_ shown: Bool) {
        guard Self.managesDockPresence else { return }
        let policy: NSApplication.ActivationPolicy = shown ? .regular : .accessory
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
        }
    }

    /// Hides the window and gives the keyboard back to the app before (the floating panels stay: they can't hide);
    /// the first time, says the app is still running. A note being edited is saved first.
    func hide() {
        finishEditing()
        model.avatar.setMainPageVisible(false)
        window.orderOut(nil)
        setDockPresence(false)
        if NSApp.isActive {
            NSApp.hide(nil)
        }

        if !toldAboutMenuBar {
            toldAboutMenuBar = true
            notice(Self.stillRunning, false)
        }
    }

    /// Windows' fade of the window's contents each time it opens: 200 ms, unless Reduce motion is on.
    private func fadeIn() {
        guard Motion.isEnabled else {
            content.alphaValue = 1
            return
        }

        content.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = Motion.timingFunction
            self.content.animator().alphaValue = 1
        }
    }

    /// The app's menu, for its keys: Settings… (⌘,), Hide (⌘H) and Quit (⌘Q); the Edit menu's for text boxes; Close
    /// (⌘W) and Minimize (⌘M).
    private func mainMenu() -> NSMenu {
        let main = NSMenu()
        let app = NSMenu(title: "Voice Assistant")
        app.addItem(withTitle: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Voice Assistant", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(
            withTitle: "Quit Voice Assistant", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let windows = NSMenu(title: "Window")
        windows.addItem(withTitle: "Weekly Review…", action: #selector(openWeeklyReview(_:)), keyEquivalent: "")
            .target = self
        windows.addItem(.separator())
        windows.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        for menu in [app, edit, windows] {
            main.addItem(withTitle: menu.title, action: nil, keyEquivalent: "").submenu = menu
        }

        return main
    }

    @objc private func openSettings(_ sender: Any?) {
        open(.settings)
    }

    @objc private func openWeeklyReview(_ sender: Any?) {
        showWeeklyReview()
    }
}

/// The window's contents (MainWindow.cs): the system's sidebar (a floating glass panel on macOS 26 and later) with the
/// pages, and the open page.
struct MainWindowView: View {
    @ObservedObject var model: WindowModel

    var body: some View {
        NavigationSplitView {
            Sidebar(model: model)
                .navigationSplitViewColumnWidth(min: 200, ideal: 228, max: 300)
        } detail: {
            // Exactly the column's size: the board has no scroll of its own (its lists scroll), so without this the
            // split view would size the column to the board's whole height.
            GeometryReader { (proxy: GeometryProxy) in
                page.frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            }
        }
        .frame(minWidth: MainWindow.minimumSize.width, minHeight: MainWindow.minimumSize.height)
    }

    /// The open page, which fades in and rises 10 points each time another opens (Windows' `ShowPage`).
    @ViewBuilder private var page: some View {
        switch model.page {
        case .home:
            HomePage(model: model.home).modifier(FadeInOnAppear(milliseconds: 180, rise: 10))
        case .avatar:
            AvatarPage(model: model.avatar).modifier(FadeInOnAppear(milliseconds: 180, rise: 10))
        case .ideas:
            BoardPage(model: model.board).modifier(FadeInOnAppear(milliseconds: 180, rise: 10))
        case .settings:
            SettingsPage(model: model.settings).modifier(FadeInOnAppear(milliseconds: 180, rise: 10))
        case .help:
            HelpPage(model: model.help).modifier(FadeInOnAppear(milliseconds: 180, rise: 10))
        case .history:
            if let history = model.history {
                HistoryPage(model: history).modifier(FadeInOnAppear(milliseconds: 180, rise: 10))
            }
        }
    }
}

/// The sidebar (MainWindow.cs): the logo and the name, the system's sidebar list with a symbol for each page (the
/// open one selected in the Mac's accent colour), and where everything stays.
struct Sidebar: View {
    /// A page's row: its SF Symbol and label.
    struct Item {
        let page: AppPage
        let symbol: String
        let label: String
    }

    static let items = [
        Item(page: .home, symbol: "house", label: "Home"),
        Item(page: .avatar, symbol: "person.wave.2", label: "Live avatar"),
        Item(page: .ideas, symbol: "lightbulb", label: "Idea board"),
        Item(page: .history, symbol: "clock.arrow.circlepath", label: "History"),
        Item(page: .settings, symbol: "gearshape", label: "Settings"),
        Item(page: .help, symbol: "text.bubble", label: "What you can say"),
    ]

    /// The rows the window has: History only with its page.
    static func items(history: Bool) -> [Item] { items.filter { history || $0.page != .history } }

    static let privacy = "Runs on this Mac. Speech, notes and settings never leave it."

    @ObservedObject var model: WindowModel

    var body: some View {
        let selection = Binding<AppPage?>(
            get: { model.page },
            set: { (page: AppPage?) in
                if let page, page != model.page {
                    model.show(page)
                }
            })
        // Exactly the column's height, as the detail is, so the note under the list stays on the screen.
        GeometryReader { (proxy: GeometryProxy) in
            VStack(alignment: .leading, spacing: 0) {
                List(selection: selection) {
                    ForEach(Self.items(history: model.history != nil), id: \.page) { (item: Item) in
                        Label(item.label, systemImage: item.symbol).tag(item.page)
                    }
                }
                .listStyle(.sidebar)
                .safeAreaInset(edge: .top, spacing: 0) {
                    HStack(spacing: 9) {
                        AppLogo.Mark(size: 26).accessibilityHidden(true)
                        Text(verbatim: "Voice Assistant").font(.headline)
                        Spacer(minLength: 0)
                    }
                    .padding(EdgeInsets(top: 4, leading: 18, bottom: 10, trailing: 12))
                }

                Label {
                    Text(verbatim: Self.privacy)
                } icon: {
                    Image(systemName: "lock.shield")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(EdgeInsets(top: 8, leading: 18, bottom: 16, trailing: 14))
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}
