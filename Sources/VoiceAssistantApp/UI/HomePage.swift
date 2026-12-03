import AppKit
import SwiftUI
import ThumbFreeCore
import ThumbFreeMac
import VoiceAssistantBoard
import VoiceAssistantCore

/// Home (windows-voice-assistant `HomePage`): whether it's listening, with the button that pauses or starts it; the
/// dictation language; the next reminders; a quick start; and what happened this session (never saved). The Mac's
/// addition: a card at the top that names the permissions macOS hasn't given yet, each with a button that asks for it
/// or opens System Settings where it's switched on.
@MainActor
public final class HomeModel: ObservableObject {
    /// How the status card shows a mode.
    public struct ModeLine: Equatable, Sendable {
        public let title: String
        public let hint: String
        public let colour: Colour
        /// The button: "Pause listening" or "Start listening".
        public let toggle: String
    }

    /// A line of text in its colour.
    public struct Line: Equatable, Identifiable, Sendable {
        public let id: Int
        public let text: String
        public let colour: Colour
    }

    /// The most lines of recent activity kept.
    public nonisolated static let maxActivity = 30

    /// The dictation language's choices, in order: English, then Hindi + English with the fast or the accurate model.
    public nonisolated static let languages = [
        "English", "Hindi + English: fast (typed in Roman letters)",
        "Hindi + English: accurate (slower, 830 MB download)",
    ]

    /// What "Recent activity" says before anything happens.
    public nonisolated static let noActivity = "Nothing yet this session."

    /// What "Coming up" says without reminders.
    public nonisolated static let noReminders =
        "No reminders. Try “Hey Jarvis, remind me to call mom tomorrow at 5 pm”."

    @Published public private(set) var mode: InteractionMode
    /// 0 English, 1 Hindi + English (fast), 2 Hindi + English (accurate).
    @Published public private(set) var languageIndex: Int
    /// The next four open reminders.
    @Published public private(set) var upcoming: [Line] = []
    /// This session's messages, newest first.
    @Published public private(set) var activity: [Line] = []
    /// What macOS hasn't allowed yet.
    @Published public private(set) var permissions: [PermissionRow] = []

    /// Opens the window at the board ("Open board": the whole board).
    public var openBoard: @MainActor (BoardList?) -> Void = { _ in }

    /// "Show the guide again".
    public var showGuide: @MainActor () -> Void = {}

    public let keys: KeyNames
    private let assistant: AssistantControls
    private let board: BoardStore?
    private let requests: PermissionRequests
    private let dictationKeyOn: Bool
    private let clock: () -> Date
    private let timeZone: TimeZone
    private var lines = 0

    /// - Parameters:
    ///   - board: Where the reminders are; nil shows none.
    ///   - permissions: What macOS allows.
    ///   - dictationKeyOn: Tapping the dictation key dictates (`pushToTalk`), so the key may need Input Monitoring.
    ///   - clock: Now, for the activity's times and which reminders are due.
    ///   - timeZone: The wall clock the times are on.
    public init(
        assistant: AssistantControls, board: BoardStore?, keys: KeyNames, permissions: Permissions = Permissions(),
        dictationKeyOn: Bool, clock: @escaping () -> Date = { Date() }, timeZone: TimeZone = .autoupdatingCurrent
    ) {
        self.assistant = assistant
        self.board = board
        self.keys = keys
        requests = PermissionRequests(permissions)
        self.dictationKeyOn = dictationKeyOn
        self.clock = clock
        self.timeZone = timeZone
        mode = assistant.mode
        languageIndex = Self.languageIndex(hinglish: assistant.hinglishDictation, accurate: assistant.hinglishAccurate)
        board?.onChange { [weak self] in
            // The board tells on the thread that changed it.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.refreshReminders()
                }
            }
        }

        refreshReminders()
        refreshPermissions()
    }

    /// The status card's mode.
    public var modeLine: ModeLine { Self.modeLine(mode, key: keys.dictation) }

    /// Under the language's choice: the hotkey that switches it, when there is one.
    public var languageHint: String {
        let commands = "Voice commands are always English."
        let hotkey = keys.hotkeys.language
        return hotkey.isEmpty ? commands : "\(hotkey) switches between English and Hindi + English. \(commands)"
    }

    /// The quick start's tips, naming the dictation key.
    public var tips: [String] { Self.tips(key: keys.dictation) }

    /// A status from the assistant (Windows' `OnStatus`): its mode, and its message as a line of recent activity, in
    /// red for an error and brown for a warning.
    public func showStatus(_ update: AssistantStatus) {
        mode = update.mode
        guard !DotNet.isNullOrWhiteSpace(update.message) else { return }
        let colour: Colour
        switch update.kind {
        case .error: colour = Theme.danger
        case .warning: colour = Theme.warning
        case .info, .success: colour = Theme.text
        }

        lines += 1
        let text = "\(Self.time(clock(), timeZone))   \(update.message)"
        activity.insert(Line(id: lines, text: text, colour: colour), at: 0)
        if activity.count > Self.maxActivity {
            activity.removeLast(activity.count - Self.maxActivity)
        }
    }

    /// The dictation language changed elsewhere (the hotkey, the menu): the choice follows, without telling the host
    /// again.
    public func setDictationLanguage(hinglish: Bool, accurate: Bool) {
        languageIndex = Self.languageIndex(hinglish: hinglish, accurate: accurate)
    }

    /// A language chosen here.
    public func chooseLanguage(_ index: Int) {
        guard index != languageIndex, Self.languages.indices.contains(index) else { return }
        languageIndex = index
        assistant.setDictationLanguage(hinglish: index > 0, accurate: index == 2)
    }

    /// "Pause listening" or "Start listening".
    public func toggleListening() {
        assistant.toggleListening()
    }

    /// "Open board".
    public func showBoard() {
        openBoard(nil)
    }

    /// The next four open reminders by time, those without one last: "⏰ today 5:00 PM   Call mom", red once due
    /// (Windows' `RefreshReminders`). Archived ones are left out, as the board's Today and Upcoming leave them out.
    public func refreshReminders() {
        let now = clock()
        let open: [BoardItem] = (board?.entries ?? [])
            .filter { $0.item.list == .reminders && !$0.isClosed }.map(\.item)
        let byTime: [BoardItem] = DotNet.orderBy(open) { (item: BoardItem) -> Date in item.due ?? Date.distantFuture }
        var next: [Line] = []
        for (index, item) in byTime.prefix(4).enumerated() {
            guard let due = item.due else {
                next.append(Line(id: index, text: "⏰ no time   \(item.text)", colour: Theme.text))
                continue
            }

            let when = InteractionController.describeDue(due, now, timeZone)
            let colour: Colour = due <= now ? Theme.danger : Theme.text
            next.append(Line(id: index, text: "⏰ \(when)   \(item.text)", colour: colour))
        }

        upcoming = next
    }

    /// Reads again what macOS allows: when the window comes forward, and after a button here.
    public func refreshPermissions() {
        permissions = requests.rows(key: keys.dictation, dictationKeyOn: dictationKeyOn)
    }

    /// A permission's button (`PermissionRequests.allow`).
    public func allow(_ kind: Permissions.Kind) {
        requests.allow(kind) { [weak self] in self?.refreshPermissions() }
    }

    /// The status card for `mode`, naming the dictation key `key` (Windows' `ShowMode`).
    nonisolated static func modeLine(_ mode: InteractionMode, key: String) -> ModeLine {
        switch mode {
        case .dictation:
            return ModeLine(
                title: "Typing", hint: "Speaking types into the chosen text box. Say “stop typing” when done.",
                colour: Colour(0xEA4335), toggle: "Pause listening")
        case .command:
            return ModeLine(
                title: "Listening for a command", hint: "Say a command now, e.g. “open TextEdit”.",
                colour: Colour(0x4C8DF6), toggle: "Pause listening")
        case .standby:
            return ModeLine(
                title: "Listening for “Hey Jarvis”", hint: "Tap \(key) any time to dictate; tap it again to finish.",
                colour: Colour(0x34A853), toggle: "Pause listening")
        case .paused:
            return ModeLine(
                title: "Paused", hint: "The microphone is off. Tapping \(key) still dictates.",
                colour: Colour(0x9AA0A6), toggle: "Start listening")
        }
    }

    /// The quick start's tips, naming the dictation key `key`.
    nonisolated static func tips(key: String) -> [String] {
        [
            "Tap \(key), speak, tap \(key) again: your words are typed where the cursor is.",
            "Say “Hey Jarvis, open Chrome”, then “go to the search box”.",
            "Tap \(key) and say “Add to my ideas, …” (tap again to finish) to save a thought without typing it "
                + "anywhere.",
            "“Hey Jarvis, remind me to stretch in 30 minutes.”",
        ]
    }

    /// What macOS hasn't allowed: the microphone; Accessibility (reading and using other apps, and typing); and Input
    /// Monitoring, which the dictation key needs only while Accessibility isn't allowed (ThumbFreeMac's `HotkeyTap`
    /// then listens with it). A button asks macOS ("Allow…") until macOS has asked, then opens System Settings.
    nonisolated static func permissionRows(
        _ checks: Permissions, key: String, dictationKeyOn: Bool, asked: Set<Permissions.Kind> = []
    ) -> [PermissionRow] {
        let allow = PermissionRow.allow
        let settings = PermissionRow.openSettings
        var rows: [PermissionRow] = []
        let microphone = checks.status(.microphone)
        if microphone != .granted {
            let button = microphone == .notDetermined ? allow : settings
            rows.append(
                PermissionRow(
                    kind: .microphone, name: "Microphone",
                    reason: "To hear “Hey Jarvis”, your commands and your dictation.", button: button))
        }

        let canType = checks.status(.postEvents) == .granted
        if checks.status(.accessibility) != .granted || !canType {
            let button = asked.contains(.accessibility) ? settings : allow
            rows.append(
                PermissionRow(
                    kind: .accessibility, name: "Accessibility",
                    reason: "To read and use other apps' windows, and to type what you dictate.", button: button))
        }

        if dictationKeyOn && !canType && checks.status(.inputMonitoring) != .granted {
            let button = asked.contains(.inputMonitoring) ? settings : allow
            rows.append(
                PermissionRow(
                    kind: .inputMonitoring, name: "Input Monitoring",
                    reason: "So tapping \(key) can start dictation while Accessibility isn't allowed.", button: button))
        }

        return rows
    }

    /// The choice for a language.
    nonisolated static func languageIndex(hinglish: Bool, accurate: Bool) -> Int {
        !hinglish ? 0 : accurate ? 2 : 1
    }

    /// "14:05": the hour and minute on `timeZone`'s clock, as Windows writes `HH:mm`.
    nonisolated static func time(_ date: Date, _ timeZone: TimeZone = .autoupdatingCurrent) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

/// Asking macOS for a permission, as Home's and the first-run guide's buttons do, as ThumbFree's menu does it: macOS's
/// own prompt where it can still ask, which also lists Voice Assistant in System Settings (an app nothing has asked
/// for isn't in the list), and System Settings at the switch when that didn't allow it. The microphone's prompt comes
/// the first time only; Accessibility's and Input Monitoring's are asked once here, then their buttons open System
/// Settings.
@MainActor
public final class PermissionRequests {
    public let checks: Permissions

    /// What macOS has been asked for here (Accessibility, Input Monitoring): it shows its prompt once, so their
    /// buttons open System Settings after.
    public private(set) var asked: Set<Permissions.Kind> = []

    public init(_ checks: Permissions) {
        self.checks = checks
    }

    /// What macOS hasn't allowed yet, each with its button (`HomeModel.permissionRows`).
    public func rows(key: String, dictationKeyOn: Bool) -> [PermissionRow] {
        HomeModel.permissionRows(checks, key: key, dictationKeyOn: dictationKeyOn, asked: asked)
    }

    /// A permission's button; `answered` runs once macOS has answered its prompt.
    public func allow(_ kind: Permissions.Kind, answered: @escaping @MainActor () -> Void) {
        if kind == .microphone {
            guard checks.status(.microphone) == .notDetermined else {
                checks.openSettings(.microphone)
                return
            }

            checks.request(.microphone) { _ in answered() }
            return
        }

        let pane: Permissions.Kind = kind == .inputMonitoring ? .inputMonitoring : .accessibility
        guard !asked.contains(pane) else {
            checks.openSettings(pane)
            return
        }

        asked.insert(pane)
        checks.request(pane) { [weak self] status in
            if status != .granted {
                self?.checks.openSettings(pane)
            }

            answered()
        }
    }
}

/// A permission macOS hasn't given yet, as Home's card lists it.
public struct PermissionRow: Equatable, Identifiable, Sendable {
    public var id: Permissions.Kind { kind }
    public let kind: Permissions.Kind
    public let name: String
    public let reason: String
    /// "Allow…", or "Open System Settings" once macOS has asked.
    public let button: String

    /// The buttons' texts.
    public static let allow = "Allow…"
    public static let openSettings = "Open System Settings"

    /// The button as VoiceOver says it, with the permission it's for: "Allow Microphone", "Open System Settings for
    /// Accessibility".
    public var buttonLabel: String {
        button == Self.allow ? "Allow \(name)" : "\(button) for \(name)"
    }
}

/// The page: `HomeContent` in a scroll.
struct HomePage: View {
    @ObservedObject var model: HomeModel

    var body: some View {
        ScrollView {
            HomeContent(model: model)
        }
    }
}

/// Home's cards: what macOS hasn't allowed yet; the status with the page's one prominent action; the dictation language
/// and what's coming up, side by side when the page is wide enough; the quick start; and this session's activity. At
/// most 920 points wide, in the middle of the page.
struct HomeContent: View {
    @ObservedObject var model: HomeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(verbatim: "Home").font(.largeTitle.weight(.bold))
            if !model.permissions.isEmpty {
                PermissionsCard(rows: model.permissions) { model.allow($0) }
            }

            status
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    language.card(fillsHeight: true)
                    upcoming.card(fillsHeight: true)
                }
                .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 16) {
                    language.card()
                    upcoming.card()
                }
            }

            tips.card()
            activity.card()
        }
        .padding(EdgeInsets(top: 20, leading: 28, bottom: 28, trailing: 28))
        .frame(maxWidth: 920, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private var status: some View {
        let line = model.modeLine
        let tint = Theme.adaptive(line.colour)
        return HStack(alignment: .center, spacing: 14) {
            Image(systemName: Self.symbol(model.mode))
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 46, height: 46)
                .background(Circle().fill(tint.opacity(0.15)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: line.title).font(.title2.weight(.semibold))
                Text(verbatim: line.hint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)
            Button(line.toggle) { model.toggleListening() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .animation(Motion.animation(220), value: model.mode)
        .card(padding: 18)
    }

    private var language: some View {
        let choice = Binding<Int>(get: { model.languageIndex }, set: { (index: Int) in model.chooseLanguage(index) })
        return VStack(alignment: .leading, spacing: 10) {
            Self.title("Dictation language", symbol: "character.bubble")
            Picker("Dictation language", selection: choice) {
                ForEach(HomeModel.languages.indices, id: \.self) { (index: Int) in
                    Text(verbatim: HomeModel.languages[index]).tag(index)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            Text(verbatim: model.languageHint)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var upcoming: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Self.title("Coming up", symbol: "bell")
                Spacer(minLength: 12)
                Button("Open board") { model.showBoard() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            if model.upcoming.isEmpty {
                Text(verbatim: HomeModel.noReminders)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(model.upcoming) { line in
                ReminderRow(line: line)
            }
        }
    }

    private var tips: some View {
        let tips = model.tips
        return VStack(alignment: .leading, spacing: 12) {
            Self.title("Quick start", symbol: "sparkles")
            Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 12) {
                ForEach(Array(stride(from: 0, to: tips.count, by: 2)), id: \.self) { (first: Int) in
                    GridRow {
                        TipTile(symbol: Self.tipSymbol(first), text: tips[first])
                        if first + 1 < tips.count {
                            TipTile(symbol: Self.tipSymbol(first + 1), text: tips[first + 1])
                        } else {
                            Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        }
                    }
                }
            }

            Button("Show the guide again") { model.showGuide() }
                .buttonStyle(.link)
        }
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: 8) {
            Self.title("Recent activity", symbol: "clock.arrow.circlepath")
            if model.activity.isEmpty {
                Text(verbatim: HomeModel.noActivity).font(.callout).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(model.activity.enumerated()), id: \.element.id) { index, line in
                    VStack(alignment: .leading, spacing: 0) {
                        if index > 0 {
                            Divider()
                        }

                        ActivityRow(line: line).padding(.vertical, 7)
                    }
                    .modifier(FadeInOnAppear(milliseconds: 220))
                }
            }
        }
    }

    /// A card's title, its symbol in the accent colour.
    static func title(_ text: String, symbol: String) -> some View {
        Label {
            Text(verbatim: text).font(.title3.weight(.semibold))
        } icon: {
            Image(systemName: symbol).foregroundStyle(.tint)
        }
    }

    /// The status's symbol for `mode`: the microphone while it waits for "Hey Jarvis", a waveform while it listens for
    /// a command, a keyboard while typing, the microphone struck through while paused.
    static func symbol(_ mode: InteractionMode) -> String {
        switch mode {
        case .standby: return "mic.fill"
        case .command: return "waveform"
        case .dictation: return "keyboard"
        case .paused: return "mic.slash.fill"
        }
    }

    /// A quick-start tip's symbol, in `HomeModel.tips`' order: dictating, a voice command, the idea board, a reminder.
    static func tipSymbol(_ index: Int) -> String {
        let symbols = ["keyboard", "mic", "lightbulb", "alarm"]
        return symbols.indices.contains(index) ? symbols[index] : "sparkles"
    }

    /// A line's two parts either side of the three spaces between them ("16:02   Opened Chrome."); without them, no
    /// first part.
    static func parts(_ text: String) -> (first: String, rest: String) {
        guard let gap = text.range(of: "   ") else { return ("", text) }
        return (String(text[..<gap.lowerBound]), String(text[gap.upperBound...]))
    }
}

/// One of Home's next reminders: what, then when (from "⏰ today 5:00 PM   Call mom"), in red once it's due.
struct ReminderRow: View {
    let line: HomeModel.Line

    var body: some View {
        let parts = HomeContent.parts(line.text)
        let when = parts.first.hasPrefix("⏰ ") ? String(parts.first.dropFirst(2)) : parts.first
        let due = line.colour == Theme.danger
        let tint: Color = due ? Color(nsColor: .systemRed) : .secondary
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: due ? "alarm.fill" : "alarm").foregroundStyle(tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: parts.rest).font(.body).fixedSize(horizontal: false, vertical: true)
                if !when.isEmpty {
                    Text(verbatim: when).font(.callout).foregroundStyle(tint)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A quick-start tip: its symbol in the accent colour and its text, on a tile.
struct TipTile: View {
    let symbol: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(verbatim: text).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.045)))
    }
}

/// A line of this session's activity: a symbol for an error or a warning, the time, and what happened. The words keep
/// the label colour, so the symbol says what kind of line it is and the text stays as legible as the rest.
struct ActivityRow: View {
    let line: HomeModel.Line

    var body: some View {
        let parts = HomeContent.parts(line.text)
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            symbol.frame(width: 16).accessibilityHidden(true)
            Text(verbatim: parts.first).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            Text(verbatim: parts.rest).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var symbol: some View {
        switch line.colour {
        case Theme.danger:
            Image(systemName: "xmark.octagon.fill").foregroundStyle(Color(nsColor: .systemRed))
        case Theme.warning:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color(nsColor: .systemOrange))
        default:
            Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(.tertiary)
        }
    }
}

/// The Mac's addition to Home: what macOS hasn't allowed yet, each with the one button that asks for it or opens System
/// Settings where it's switched on, and what to do when it's on there but this copy of the app still can't use it.
struct PermissionsCard: View {
    static let intro =
        "macOS asks for these once; after that they're switched on in System Settings › Privacy & Security."

    /// macOS keeps a permission for the copy of the app it was given to: a new build's signature differs, so System
    /// Settings can show Voice Assistant switched on while this copy is refused.
    static let newCopy =
        "Already switched on there? A new copy of Voice Assistant needs it again: select Voice Assistant in the list, "
        + "click −, then click + and add this copy."

    let rows: [PermissionRow]
    let allow: (Permissions.Kind) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(Color(nsColor: .systemOrange))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Theme.title("Permissions needed")
                    Text(verbatim: Self.intro)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, 8)
            ForEach(rows) { row in
                Divider()
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: Self.symbol(row.kind))
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .frame(width: 22)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: row.name).font(.headline)
                        Text(verbatim: row.reason)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 12)
                    Button(row.button) { allow(row.kind) }
                        .buttonStyle(.bordered)
                        .accessibilityLabel(Text(verbatim: row.buttonLabel))
                }
                .padding(.vertical, 10)
            }

            if rows.contains(where: { $0.button == PermissionRow.openSettings }) {
                Divider()
                Label {
                    Text(verbatim: Self.newCopy)
                } icon: {
                    Image(systemName: "info.circle")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 10)
            }
        }
        .card(padding: 18)
    }

    /// A permission's symbol.
    static func symbol(_ kind: Permissions.Kind) -> String {
        switch kind {
        case .microphone: return "mic.fill"
        case .inputMonitoring: return "keyboard"
        default: return "accessibility"
        }
    }
}
