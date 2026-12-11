import AppKit
import VoiceAssistantBoard
import VoiceAssistantCore
import VoiceAssistantMac

/// The menu bar item as the app's UI uses it: `MenuBar` in the app, a fake in tests.
@MainActor
protocol MenuBarItem: AnyObject {
    /// Its menu, which tests click.
    var menu: StatusMenu { get }

    /// The mode in the icon's dot, its tooltip and the menu's status line.
    func update(_ mode: InteractionMode)

    /// A short message by the icon, with a warning sign or an information sign.
    func showBalloon(_ message: String, warning: Bool)

    /// Takes the item out of the menu bar.
    func remove()

    /// The live avatar session in the icon's dot, its tooltip and the menu, or nil once it ends.
    func showAvatarSession(_ status: AvatarSessionStatus?)
}

extension MenuBarItem {
    func showAvatarSession(_ status: AvatarSessionStatus?) {}
}

extension MenuBar: MenuBarItem {}

/// The window as the app's UI uses it: `MainWindow` in the app, a fake in tests.
@MainActor
protocol AppWindow: AnyObject {
    var isVisible: Bool { get }

    /// macOS hasn't given a permission the assistant needs: Home lists it.
    var permissionsNeeded: Bool { get }

    func bring()
    func open(_ page: AppPage)
    func showBoard(_ list: BoardList?)

    /// Opens the window at the board's weekly review.
    func showWeeklyReview()
    func showStatus(_ update: AssistantStatus)
    func setDictationLanguage(hinglish: Bool, accurate: Bool)
    func brainChanged()

    /// What macOS allows changed: Home's "Permissions needed" follows.
    func refreshPermissions()

    /// The app is quitting: a note being edited on the board is saved.
    func finishEditing()

    /// `word` was added to "Words I use often" (a correction's Add): Settings' box shows it too.
    func addedToWordList(_ word: String)

    /// What Home's and Settings' "Show the guide again" do.
    func setShowGuide(_ show: @escaping @MainActor () -> Void)

    /// Stops any active live avatar session or sidecar on exit.
    func closeAvatar()

    /// Awaits asynchronous teardown of active live avatar sessions and sidecars before app exit.
    func shutdownAvatar() async

    /// Calls `handler` with the live avatar session's status as it changes (nil once it ends).
    func observeAvatarSession(_ handler: @escaping @MainActor (AvatarSessionStatus?) -> Void)

    /// Ends the live avatar session, if one runs.
    func endAvatarSession()
}

extension AppWindow {
    func showWeeklyReview() {}

    func addedToWordList(_ word: String) {}

    func setShowGuide(_ show: @escaping @MainActor () -> Void) {}

    func closeAvatar() {}

    func shutdownAvatar() async {}

    func observeAvatarSession(_ handler: @escaping @MainActor (AvatarSessionStatus?) -> Void) {}

    func endAvatarSession() {}
}

extension MainWindow: AppWindow {
    func refreshPermissions() {
        model.home.refreshPermissions()
    }

    func addedToWordList(_ word: String) {
        model.settings.addedToWordList(word)
    }

    func setShowGuide(_ show: @escaping @MainActor () -> Void) {
        model.home.showGuide = show
        model.settings.showGuide = show
    }
}

/// The desktop's number badges and click outline over other apps (Windows' `MarkerOverlay`): VoiceAssistantMac's
/// `MarkerOverlay` in the app, a recorder in tests. They draw the host's `choicesChanged` and `highlight`.
@MainActor
protocol NumberBadges: AnyObject {
    /// Numbers on the candidates; nil, or none, hides them.
    func showBadges(_ badges: [ChoiceBadge]?)

    /// Outlines what was just clicked, selected or focused, for under a second.
    func flash(_ rect: ScreenRect)
    func ripple(_ rect: ScreenRect)
}

extension MarkerOverlay: NumberBadges {}

/// The window's members of the same names as the assistant host's (`AssistantControls`).
extension AssistantHost: AssistantControls {}

/// The app's UI wired to the assistant (windows-voice-assistant App.xaml.cs's `OnStartup`, its windows' part, with the
/// subscriptions of `TrayIcon` and `MainWindow`): the menu bar item and its balloons, the status pill, the window and
/// the reminder cards, kept up to date by the assistant host's events and the app's, and driving the host. The host's
/// events come on the main thread (its `post`); the UI reads only the host's own state (its mode and dictation
/// language) and what the events said, never the controller's. Main thread only.
@MainActor
final class AppUI {
    /// What the UI is made of besides the pill: the app's own (`standard`), fakes in tests.
    struct Parts {
        /// The menu bar item, with the hotkeys its menu shows and what its items do.
        var menuBar: @MainActor (MenuHotkeys, MenuActions) -> MenuBarItem

        /// The window, given how it says something by the menu bar icon: the message, and whether it's a warning.
        var window: @MainActor (_ notice: @escaping @MainActor (String, Bool) -> Void) -> AppWindow

        /// A reminder's card.
        var card: ReminderCards.MakeCard

        /// The sound reminder cards come with.
        var sound: @MainActor () -> Void

        /// "Start when I log in".
        var startAtLogin: StartAtLogin

        /// Quits the app: the menu's Quit Voice Assistant.
        var quit: @MainActor () -> Void

        /// The desktop's number badges; nil: none.
        var badges: (@MainActor () -> NumberBadges)?

        /// The card asking to add a word fixed by hand to "Words I use often"; nil: never asked.
        var suggestionCard: (@MainActor (WordSuggestion, @escaping @MainActor (Bool) -> Void) -> ReminderCardWindow)?
            = nil

        /// The first-run guide; nil: none.
        var guide: (@MainActor (GuideEvents) -> GuideShowing)? = nil

        /// Quick Entry's panel, made the first time it opens; nil: none.
        var quickEntry: (@MainActor (QuickEntryModel) -> QuickEntryShowing)? = nil

        /// Says something aloud (the daily brief) and calls back once it's said; nil: nothing is said.
        var speak: (@MainActor (String, @escaping @MainActor () -> Void) -> Void)? = nil

        /// The pointer on what Jarvis acts on and the checklist of a task's steps; nil: neither shows.
        var actionCues: (@MainActor () -> ActionCues)? = nil
    }

    /// What the first-run guide tells the app.
    struct GuideEvents {
        /// Finish or Skip: the window opens at Home.
        var finished: @MainActor () -> Void

        /// Its window closed.
        var closed: @MainActor () -> Void

        /// "Open Settings".
        var openSettings: @MainActor () -> Void

        /// Says something by the menu bar icon, with a warning sign when it's a warning.
        var notice: @MainActor (String, Bool) -> Void
    }

    /// What the app (`AppController`) tells its UI.
    struct AppEvents {
        /// Notices for balloons, the ones still in force replayed when the UI subscribes.
        var notice: NoticeEvent

        /// ThumbFree started or quit while both use the same key.
        var thumbFreeChanged: HostEvent<Bool>

        /// What macOS allows changed.
        var permissionsChanged: HostEvent<Void>

        /// Voice Assistant was opened again while it runs.
        var showRequested: HostEvent<Void>

        /// ThumbFree runs too with the same key, as the UI starts.
        var thumbFreeRunsToo: Bool
    }

    let pill: StatusPill.Panel
    private(set) var menuBar: MenuBarItem!
    private(set) var window: AppWindow!
    private(set) var reminders: ReminderCards!

    /// There's dictated text that couldn't be typed, as the host last said (`untypedTextChanged`): the menu offers to
    /// copy it. The UI never holds the text.
    private(set) var hasUntypedText = false

    /// The card asking to add a word fixed by hand (`suggest`), while it shows.
    private(set) var suggestionCard: ReminderCardWindow?

    /// The first-run guide, while it's open.
    private(set) var guide: GuideShowing?

    /// Quick Entry's draft and what it does; its panel, once it has opened.
    let quickEntryModel: QuickEntryModel
    private(set) var quickEntry: QuickEntryShowing?

    /// The weekly review's reminder, when Settings has it on.
    private(set) var weeklyReminder: WeeklyReviewReminder?

    /// How long after the brief is said the microphone's sound is still taken for its echo.
    static let speechTail: TimeInterval = 0.8
    /// Counts what was said aloud, so only the latest speech's end lets listening back.
    private var speeches = 0

    /// How long the card stays unless it's answered.
    static let suggestionTime: TimeInterval = 15

    private let host: AssistantHost
    private let board: BoardStore
    private let paths: AppPaths
    private let parts: Parts
    /// settings.json said the guide was done, at launch.
    private let guideDone: Bool
    private var badges: NumberBadges?
    private var actionCues: ActionCues?
    private var subscriptions: [HostSubscription] = []
    private var closed = false

    /// Makes the UI and wires it: the pill (minimized as its state flag says), the menu bar item, the window (closed:
    /// `showAtLaunch` opens it) and the reminder cards, which start checking the board.
    init(
        host: AssistantHost, app: AppEvents, settings: AppSettings, paths: AppPaths, board: BoardStore, parts: Parts
    ) {
        self.host = host
        self.board = board
        self.paths = paths
        self.parts = parts
        guideDone = settings.guideDone
        quickEntryModel = QuickEntryModel(clock: { board.now }, timeZone: board.timeZone)
        let hasWakeControl = settings.wakeAndClickEffects && settings.wakeWordEnabled
        let wake: (@MainActor () -> Void)?
        if hasWakeControl { wake = { host.wakeFromNotch() } } else { wake = nil }
        let keys = Self.keyNames(settings)
        pill = StatusPill.Panel(
            commandModeIsIdle: !settings.wakeWordEnabled, keyName: keys.dictation, languageKeys: keys.hotkeys.language,
            minimized: StateFlags.isSet(paths.overlayMinimizedFlag), glassEnabled: settings.wakeAndClickEffects,
            wake: wake, pause: { host.pauseFromNotch() })
        menuBar = parts.menuBar(keys.hotkeys, menuActions())
        window = parts.window({ [weak self] (message: String, warning: Bool) in
            self?.menuBar.showBalloon(message, warning: warning)
        })
        window.setShowGuide { [weak self] in self?.showGuide() }
        quickEntryModel.onSave = { [weak self] today in self?.saveQuickEntry(today: today) }
        quickEntryModel.onCancel = { [weak self] in self?.quickEntry?.close() }
        reminders = ReminderCards(
            board: board,
            openBoard: { [weak self] in self?.window.showBoard(.reminders) },
            report: { [weak self] message in self?.menuBar.showBalloon(message, warning: true) },
            sound: parts.sound,
            makeCard: parts.card)
        badges = parts.badges?()
        actionCues = parts.actionCues?()
        pill.onMinimizedChanged = { [weak self] minimized in
            MainActor.assumeIsolated { self?.pillMinimizedChanged(minimized) }
        }

        // The live avatar session shows in the notch and the menu bar, and either can end it.
        pill.endAvatar = { [weak self] in self?.window.endAvatarSession() }
        window.observeAvatarSession { [weak self] status in
            self?.pill.showAvatarSession(status)
            self?.menuBar.showAvatarSession(status)
        }

        pill.setDictationLanguage(hinglish: host.hinglishDictation, accurate: host.hinglishAccurate)
        showThumbFreeWarning(app.thumbFreeRunsToo)
        subscribeToHost(clickRipples: settings.wakeAndClickEffects)
        subscribeToApp(app)
        reminders.start()
        if settings.weeklyReviewReminder {
            let time = WeeklyReviewTime.parse(settings.weeklyReviewTime) ?? .standard
            let reminder = WeeklyReviewReminder(
                time: time, clock: { board.now }, timeZone: board.timeZone, makeCard: parts.card,
                state: AppState(path: paths.appStateFile), open: { [weak self] in self?.window.showWeeklyReview() })
            weeklyReminder = reminder
            reminder.start()
            Log.info("weekly review reminder on")
        }
    }

    /// Says the daily brief aloud ("what's on today"), dropping what the microphone hears until just after. However
    /// the speech ends, listening comes back: at the latest after about a tenth of a second a character, plus 5 s.
    func speak(_ text: String) {
        guard let speak = parts.speak else { return }
        speeches += 1
        let speech = speeches
        host.setSpeaking(true)
        pill.showPhase(.speaking)
        let quiet = { [weak self] (after: TimeInterval) in
            DispatchQueue.main.asyncAfter(deadline: .now() + after) {
                MainActor.assumeIsolated {
                    guard let self, self.speeches == speech else { return }
                    self.host.setSpeaking(false)
                }
            }
        }

        quiet(5 + Double(text.count) / 10)
        speak(text) { quiet(Self.speechTail) }
    }

    /// The keys the UI names, as macOS writes them: the dictation key, and the hotkeys as the Mac registers them.
    nonisolated static func keyNames(_ settings: AppSettings) -> KeyNames {
        let hotkeys = MenuHotkeys(
            pause: AppSettings.hotkeyLabel(settings.macHotkey),
            pasteLast: AppSettings.hotkeyLabel(settings.macPasteLastHotkey),
            language: AppSettings.hotkeyLabel(settings.macDictationLanguageHotkey),
            quickCapture: AppSettings.hotkeyLabel(settings.macQuickCaptureHotkey))
        return KeyNames(
            dictation: settings.dictationKeyLabel, hotkeys: hotkeys,
            holdToTalk: settings.holdToTalkKey == .off ? "" : settings.holdToTalkKey.label)
    }

    /// At launch the first-run guide opens until it's been finished, skipped or closed once, as ThumbFree's does. Then
    /// the window opens at Home, unless the app started in the background (at login, or restarted with the window
    /// closed); then too while macOS hasn't given a permission the assistant needs, so Home can ask for it.
    func showAtLaunch(background: Bool) {
        if !guideDone && parts.guide != nil {
            Log.info("ui: the first-run guide opened")
            showGuide()
            return
        }

        guard !background || window.permissionsNeeded else {
            Log.info("ui: the window stays closed (started in the background)")
            return
        }

        Log.info(background ? "ui: window opened at Home for a missing permission" : "ui: window opened at Home")
        window.open(.home)
    }

    /// Opens the first-run guide, or brings it forward.
    func showGuide() {
        if let guide {
            guide.bring()
            return
        }

        guard let make = parts.guide else { return }
        let events = GuideEvents(
            finished: { [weak self] in
                self?.guide?.close()
                self?.window.open(.home)
            },
            closed: { [weak self] in self?.guide = nil },
            openSettings: { [weak self] in self?.window.open(.settings) },
            notice: { [weak self] message, warning in self?.menuBar.showBalloon(message, warning: warning) })
        let guide = make(events)
        self.guide = guide
        guide.bring()
    }

    /// Opens Quick Entry (the quick-capture hotkey, the menu's Quick capture…), or brings it forward.
    func showQuickEntry() {
        if quickEntry == nil, let make = parts.quickEntry {
            quickEntry = make(quickEntryModel)
        }

        quickEntry?.show()
    }

    /// ⏎ or ⌘⏎ in Quick Entry: the note is saved and the status line says where (with Undo in the menu for
    /// `BoardStore.undoWindow` seconds); Quick Entry closes, ready for the next one. When it can't be saved, it stays
    /// open and says why.
    func saveQuickEntry(today: Bool) {
        do {
            guard let saved = try QuickEntry.save(
                quickEntryModel.draft, today: today, on: board, now: board.now, timeZone: quickEntryModel.timeZone)
            else { return }
            Log.info("quick entry saved\(today ? " to today" : saved.item.due == nil ? " to the inbox" : " with time")")
            host.report(.success, saved.message)
            quickEntryModel.reset()
            quickEntry?.close()
        } catch {
            Log.warn("quick entry couldn't be saved: \(Log.kind(of: error))")
            quickEntryModel.problem = "Couldn't save: \(error.localizedDescription)"
        }
    }

    /// The menu's Undo last capture: removes the note captured in the last `BoardStore.undoWindow` seconds.
    func undoLastCapture() {
        do {
            if let removed = try board.undoLastCapture(within: BoardStore.undoWindow) {
                host.report(.success, "Removed “\(QuickEntry.short(removed.text))” from your board.")
            } else {
                host.report(.info, "Nothing to undo: a capture can be undone for 10 seconds.")
            }
        } catch {
            Log.warn("couldn't undo a capture: \(Log.kind(of: error))")
            menuBar.showBalloon("Something went wrong: \(error.localizedDescription)", warning: true)
        }
    }

    /// Takes the UI off the screen and stops listening to the host: the app is quitting. A note being edited on the
    /// board is saved first. Once is enough.
    func close() {
        guard !closed else { return }
        closed = true
        // What's being typed on the board is kept before anything goes (the board saves at once).
        window.finishEditing()
        window.closeAvatar()
        reminders.stop()
        weeklyReminder?.stop()
        guide?.close()
        quickEntry?.close()
        for subscription in subscriptions {
            subscription.cancel()
        }

        subscriptions = []
        pill.close()
        menuBar.remove()
    }

    /// Awaits asynchronous shutdown of any live avatar session and supervised sidecar before process exit.
    func shutdownAvatar() async {
        await window.shutdownAvatar()
    }

    /// What the menu's ticks say now: the host's dictation language, the pill, the login item and the untyped text.
    var menuState: MenuState {
        MenuState(
            hinglish: host.hinglishDictation, accurate: host.hinglishAccurate, pillAlwaysShown: !pill.minimized,
            startsAtLogin: parts.startAtLogin.isEnabled(), hasUntypedText: hasUntypedText, glassEnabled: pill.glassEnabled,
            lastCapture: board.recentCapture(within: BoardStore.undoWindow)?.item.text)
    }

    // MARK: Wiring

    /// What the menu's items do (Windows' `TrayIcon`): the host's actions, the window's pages, the pill, the login item
    /// and quitting.
    private func menuActions() -> MenuActions {
        let host = self.host
        return MenuActions(
            open: { [weak self] page in self?.window.open(page) },
            toggleListening: { host.toggleListening() },
            pasteLast: { host.pasteLastTranscript() },
            setDictationLanguage: { hinglish, accurate in
                host.setDictationLanguage(hinglish: hinglish, accurate: accurate)
            },
            copyUntyped: { host.copyUntypedText() },
            setPillAlwaysShown: { [weak self] shown in self?.pill.minimized = !shown },
            setStartsAtLogin: parts.startAtLogin.set,
            showGuide: { [weak self] in self?.showGuide() },
            endAvatarSession: { [weak self] in self?.window.endAvatarSession() },
            quickCapture: { [weak self] in self?.showQuickEntry() },
            undoCapture: { [weak self] in self?.undoLastCapture() },
            quit: parts.quit,
            state: { [weak self] in self?.menuState ?? MenuState() })
    }

    /// The host's events (Windows' App, TrayIcon and MainWindow subscriptions), on the main thread.
    private func subscribeToHost(clickRipples: Bool) {
        let host = self.host
        keep(host.status.subscribe { [weak self] update in
            MainActor.assumeIsolated { self?.showStatus(update) }
        })
        keep(host.activity.subscribe { [weak self] activity in
            MainActor.assumeIsolated {
                self?.pill.showMode(activity.mode, activity: activity.label)
                self?.guide?.showActivity(activity)
            }
        })
        keep(host.woke.subscribe { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pill.woke()
                self?.guide?.woke()
            }
        })
        keep(host.dictationPreview.subscribe { [weak self] text in
            MainActor.assumeIsolated { self?.pill.showPreview(text) }
        })
        keep(host.heardSoFar.subscribe { [weak self] text in
            MainActor.assumeIsolated { self?.pill.showHeardSoFar(text) }
        })
        keep(host.inputLevel.subscribe { [weak self] level in
            MainActor.assumeIsolated { self?.pill.showInputLevel(level) }
        })
        keep(host.dictationLanguageChanged.subscribe { [weak self] language in
            MainActor.assumeIsolated { self?.languageChanged(language) }
        })
        keep(host.brainChanged.subscribe { [weak self] _ in
            MainActor.assumeIsolated { self?.window.brainChanged() }
        })
        keep(host.showBoardRequested.subscribe { [weak self] list in
            MainActor.assumeIsolated { self?.window.showBoard(list) }
        })
        keep(host.weeklyReviewRequested.subscribe { [weak self] _ in
            MainActor.assumeIsolated { self?.window.showWeeklyReview() }
        })
        keep(host.speakRequested.subscribe { [weak self] text in
            MainActor.assumeIsolated { self?.speak(text) }
        })
        keep(host.wordSuggested.subscribe { [weak self] suggestion in
            MainActor.assumeIsolated { self?.suggest(suggestion) }
        })
        keep(host.wordAdded.subscribe { [weak self] word in
            MainActor.assumeIsolated { self?.window.addedToWordList(word) }
        })
        keep(host.untypedTextChanged.subscribe { [weak self] has in
            MainActor.assumeIsolated { self?.hasUntypedText = has }
        })
        keep(host.choicesChanged.subscribe { [weak self] badges in
            MainActor.assumeIsolated { self?.badges?.showBadges(badges) }
        })
        keep(host.highlight.subscribe { [weak self] rect in
            MainActor.assumeIsolated {
                // The pointer's glowing box is on it already.
                guard let self, self.actionCues?.isPointing(at: rect) != true else { return }
                self.badges?.flash(rect)
            }
        })
        if clickRipples {
            keep(host.clicked.subscribe { [weak self] rect in
                MainActor.assumeIsolated {
                    guard let self, self.actionCues?.isPointing(at: rect) != true else { return }
                    self.badges?.ripple(rect)
                }
            })
        }

        keep(host.pointer.subscribe { [weak self] cue in
            MainActor.assumeIsolated { self?.point(cue) }
        })
        keep(host.steps.subscribe { [weak self] checklist in
            MainActor.assumeIsolated { self?.actionCues?.showSteps(checklist) }
        })
    }

    /// The pointer flies to what Jarvis acts on or points at, and the pill says which.
    private func point(_ cue: PointerCue) {
        pill.showPhase(cue.intent == .act ? .acting : .pointing)
        actionCues?.point(cue, from: pill.pointerOrigin)
    }

    /// The app's events: notices as balloons, ThumbFree's warning in the menu while it holds, permissions for Home, and
    /// a second launch bringing the window.
    private func subscribeToApp(_ app: AppEvents) {
        keep(app.notice.subscribe { [weak self] message in
            MainActor.assumeIsolated { self?.menuBar.showBalloon(message, warning: true) }
        })
        keep(app.thumbFreeChanged.subscribe { [weak self] clash in
            MainActor.assumeIsolated { self?.showThumbFreeWarning(clash) }
        })
        keep(app.permissionsChanged.subscribe { [weak self] _ in
            MainActor.assumeIsolated {
                self?.window.refreshPermissions()
                self?.guide?.refreshPermissions()
            }
        })
        keep(app.showRequested.subscribe { [weak self] _ in
            MainActor.assumeIsolated { self?.window.bring() }
        })
    }

    private func keep(_ subscription: HostSubscription) {
        subscriptions.append(subscription)
    }

    /// A status line: the pill shows it, the menu bar item and Home follow the mode (Windows' `Status` handlers).
    private func showStatus(_ update: AssistantStatus) {
        pill.showStatus(update)
        menuBar.update(update.mode)
        window.showStatus(update)
        guide?.showStatus(update)
    }

    /// The hotkey or the menu changed the dictation language: the pill's badge and Home's choice follow.
    /// Asks whether to add a word fixed by hand to "Words I use often": a card in the bottom-right corner, one at a
    /// time, until it's answered or `suggestionTime` has passed. Add adds it (`AssistantHost.addLearnedWord`).
    func suggest(_ suggestion: WordSuggestion) {
        guard let make = parts.suggestionCard,
              let area = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        suggestionCard?.close()
        let card = make(suggestion) { [weak self] add in
            guard let self else { return }
            self.suggestionCard?.close()
            self.suggestionCard = nil
            if add {
                self.host.addLearnedWord(suggestion.word)
            }
        }

        card.place(ReminderCards.stack([card.size], in: area)[0])
        card.show()
        suggestionCard = card
        Task { @MainActor [weak self, weak card] in
            try? await Task.sleep(nanoseconds: UInt64(Self.suggestionTime * 1_000_000_000))
            guard let self, let card, self.suggestionCard === card else { return }
            card.close()
            self.suggestionCard = nil
        }
    }

    private func languageChanged(_ language: DictationLanguage) {
        pill.setDictationLanguage(hinglish: language.hinglish, accurate: language.accurate)
        window.setDictationLanguage(hinglish: language.hinglish, accurate: language.accurate)
        guide?.setDictationLanguage(hinglish: language.hinglish, accurate: language.accurate)
    }

    /// The pill was minimized or brought back: its state flag, and the first word on what minimizing does.
    private func pillMinimizedChanged(_ minimized: Bool) {
        StateFlags.set(paths.overlayMinimizedFlag, minimized)
        if minimized {
            menuBar.showBalloon(pill.glassEnabled ? StatusPill.compactGlassNote : StatusPill.minimizedNote, warning: false)
        }
    }

    /// ThumbFree's warning under the menu's status line while both apps use the same key, as ThumbFree's menu warns
    /// about Voice Assistant; it goes once ThumbFree quits.
    private func showThumbFreeWarning(_ clash: Bool) {
        let note: String? = clash ? AppController.thumbFreeNote : nil
        menuBar.menu.showNote(note)
    }
}

extension AppUI.Parts {
    /// The app's: the menu bar item, the window on the assistant host and its AI brain, reminder cards with the Mac's
    /// alert sound, the login item, quitting, and the number badges over other apps.
    /// "Keep history" changed on History's page or in the guide: settings.json keeps it.
    @MainActor
    static func saveKeepHistory(_ on: Bool, paths: AppPaths, notice: @MainActor (String, Bool) -> Void) {
        saveSetting("Keep history", paths: paths, notice: notice) { $0.keepHistory = on }
    }

    /// Changes one setting in settings.json as it is now, keeping the rest; says so by the menu bar icon when it can't.
    @MainActor
    static func saveSetting(
        _ name: String, paths: AppPaths, notice: @MainActor (String, Bool) -> Void,
        _ change: (inout AppSettings) -> Void
    ) {
        do {
            var file = try AppSettings.loadForEdit(from: paths.settingsFile)
            change(&file)
            try file.save(to: paths.settingsFile)
        } catch {
            Log.warn("couldn't save \(name): \(Log.kind(of: error))")
            notice("Couldn't save \(name): \(error.localizedDescription)", true)
        }
    }

    static func standard(
        settings: AppSettings, paths: AppPaths, board: BoardStore, host: AssistantHost,
        desktop: DesktopParts? = nil, boardAI: BoardAssistant? = nil,
        restart: @escaping @MainActor (_ windowVisible: Bool) -> Void
    ) -> AppUI.Parts {
        let startAtLogin = StartAtLogin(isEnabled: { LoginItem.isEnabled }, set: { LoginItem.set($0) })
        let keys = AppUI.keyNames(settings)
        let brain: BrainControls? = host.brain
        return AppUI.Parts(
            menuBar: { hotkeys, actions in MenuBar(hotkeys: hotkeys, actions: actions) },
            window: { notice in
                let history = host.history.map { store in
                    HistoryModel(store: store, saveKeep: { on in
                        AppUI.Parts.saveKeepHistory(on, paths: paths, notice: notice)
                    })
                }

                return MainWindow(
                    settings: settings, paths: paths, board: board, assistant: host, brain: brain, keys: keys,
                    startAtLogin: startAtLogin, restart: restart, notice: notice, history: history,
                    desktop: desktop, chatBrain: host.brain, boardAI: boardAI)
            },
            card: { item, answer in ReminderCardPanel(item, answer: answer) },
            sound: { NSSound.beep() },
            startAtLogin: startAtLogin,
            quit: { NSApp.terminate(nil) },
            badges: { MarkerOverlay() },
            suggestionCard: { suggestion, answer in WordSuggestionPanel(suggestion, answer: answer) },
            guide: { events in
                let model = GuideModel(
                    assistant: host, keys: keys, settings: settings, history: host.history,
                    saveDone: {
                        AppUI.Parts.saveSetting("that the guide is done", paths: paths, notice: events.notice) {
                            $0.guideDone = true
                        }
                    },
                    saveKeepHistory: { on in AppUI.Parts.saveKeepHistory(on, paths: paths, notice: events.notice) },
                    finished: events.finished)
                model.openSettings = events.openSettings
                return GuideWindow(model: model, closed: events.closed)
            },
            quickEntry: { model in QuickEntryPanel(model: model) },
            speak: { text, said in BriefSpeaker.shared.speak(text, said: said) },
            actionCues: { ActionCueOverlay() })
    }
}
