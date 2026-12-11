import AppKit
import SwiftUI
import ThumbFreeCore
import ThumbFreeMac
import VoiceAssistantCore

/// What the first-run guide asks of the assistant host: `AssistantHost` in the app, a fake in tests.
public protocol GuideControls: AssistantControls {
    /// The speech model dictation needs is loaded.
    var speechReady: Bool { get }

    /// Why that model couldn't be downloaded or loaded; nil once it's loaded.
    var speechProblem: String? { get }

    /// Where the practice boxes take dictation.
    var practice: PracticeHost { get }

    /// "What do you do?": adds the role's words to "Words I use often" (`AssistantHost.addProfession`).
    func addProfession(_ role: String, done: @escaping @Sendable ([String]?) -> Void)
}

extension AssistantHost: GuideControls {}

/// The first-run guide (thumbfree-windows `GuideWindow`, PLAN 3.7): what Voice Assistant is, the permissions, the
/// speech model and dictation language, a first dictation, an email and a list to practise, "Hey Jarvis", "What do you
/// do?" and History. Every step can be skipped and changed later. It opens at launch until it's been finished,
/// skipped or closed once; Home, Settings and the menu offer it again.
@MainActor
public final class GuideModel: ObservableObject {
    public enum Step: Int, CaseIterable, Sendable {
        case welcome, permissions, speech, tryIt, email, list, heyJarvis, profession, history
    }

    /// The practice sentences (thumbfree-windows `PracticeTexts`, rows of ThumbFree's tests/vectors/layout.tsv).
    public enum Texts {
        public static let emailToSay =
            "Hey Tim, would love to connect. Are you available on Friday at 3 pm… actually 4 pm? Thanks, Ben."

        /// The email as a transcript.
        public static let emailHeard =
            "Hey Tim, would love to connect. Are you available on Friday at 3 PM... actually 4 PM? Thanks, Ben."

        public static let listToSay = "Things to do today: order groceries, go on a walk, and call mom."
    }

    @Published public private(set) var step = Step.welcome
    /// What macOS hasn't allowed yet.
    @Published public private(set) var permissions: [PermissionRow] = []
    /// `HomeModel.languages`' index: English, or Hindi + English, fast or accurate.
    @Published public private(set) var languageIndex: Int
    @Published public private(set) var speechReady: Bool
    /// While the speech model isn't ready: its download's or load's line ("Downloading speech model… 42%").
    @Published public private(set) var speechProgress: String?
    /// Why the speech model couldn't be downloaded or loaded, as the assistant said it.
    @Published public private(set) var speechProblem: String?
    @Published public private(set) var mode: InteractionMode
    /// "Listening…" or "Transcribing…" while a dictation runs.
    @Published public private(set) var dictation: String?
    /// "Hey Jarvis" was heard on its step.
    @Published public private(set) var heardWake = false
    /// The role chosen here.
    @Published public private(set) var profession: String?
    /// What choosing it added, or why nothing was.
    @Published public private(set) var professionNote: String?
    @Published public private(set) var keepHistory: Bool

    public let keys: KeyNames
    public let tryBox: PracticeBox
    public let emailBox: PracticeBox
    public let listBox: PracticeBox
    /// "Hey Jarvis" is on (settings.json's `wakeWordEnabled`).
    public let wakeWordOn: Bool
    /// Settings › Smart formatting: emails and lists are laid out.
    public let smartFormatting: Bool

    /// Opens Settings (the email step, when Smart formatting is off).
    public var openSettings: @MainActor () -> Void = {}

    private let assistant: GuideControls
    private let requests: PermissionRequests
    private let dictationKeyOn: Bool
    private let history: HistoryStore?
    private let saveDone: @MainActor () -> Void
    private let saveKeepHistory: @MainActor (Bool) -> Void
    private let finished: @MainActor () -> Void
    private var ended = false

    /// - Parameters:
    ///   - settings: The settings as read at launch.
    ///   - history: History, whose Keep history the last step sets; nil: none.
    ///   - permissions: What macOS allows.
    ///   - saveDone: Saves `guideDone` in settings.json.
    ///   - saveKeepHistory: Saves Keep history in settings.json.
    ///   - finished: Finish or Skip: the guide closes, and the window opens at Home.
    public init(
        assistant: GuideControls, keys: KeyNames, settings: AppSettings, history: HistoryStore?,
        permissions: Permissions = Permissions(), saveDone: @escaping @MainActor () -> Void,
        saveKeepHistory: @escaping @MainActor (Bool) -> Void, finished: @escaping @MainActor () -> Void
    ) {
        self.assistant = assistant
        self.keys = keys
        self.history = history
        self.saveDone = saveDone
        self.saveKeepHistory = saveKeepHistory
        self.finished = finished
        requests = PermissionRequests(permissions)
        dictationKeyOn = settings.pushToTalk
        wakeWordOn = settings.wakeWordEnabled
        smartFormatting = settings.smartFormatting
        profession = settings.profession
        keepHistory = history?.keeps ?? settings.keepHistory
        languageIndex = HomeModel.languageIndex(
            hinglish: assistant.hinglishDictation, accurate: assistant.hinglishAccurate)
        speechReady = assistant.speechReady
        speechProblem = assistant.speechProblem
        mode = assistant.mode
        tryBox = PracticeBox(email: false, practice: assistant.practice)
        emailBox = PracticeBox(email: true, practice: assistant.practice)
        listBox = PracticeBox(email: false, practice: assistant.practice)
        refreshPermissions()
    }

    // MARK: Moving through it

    public var stepNumber: Int { step.rawValue + 1 }

    public func next() {
        guard let after = Step(rawValue: step.rawValue + 1) else {
            finish()
            return
        }

        go(after)
    }

    public func back() {
        if let before = Step(rawValue: step.rawValue - 1) {
            go(before)
        }
    }

    public func go(_ step: Step) {
        if step == .heyJarvis {
            heardWake = false
        }

        self.step = step
        refresh()
    }

    /// Reads again what may have changed while the guide wasn't looking: what macOS allows, whether the assistant
    /// listens, and the speech model.
    public func refresh() {
        refreshPermissions()
        mode = assistant.mode
        speechReady = assistant.speechReady
        if let problem = assistant.speechProblem {
            speechProblem = problem
        } else if speechReady {
            speechProblem = nil
        }
    }

    /// Finish, or Skip: done for good (until it's asked for again), and the window opens at Home.
    public func finish() {
        end()
        finished()
    }

    /// The window was closed: done, as ThumbFree's guide is once closed.
    public func closed() {
        end()
    }

    private func end() {
        for box in [tryBox, emailBox, listBox] {
            box.takesDictation(false)
        }

        guard !ended else { return }
        ended = true
        saveDone()
    }

    // MARK: The steps' choices

    public func refreshPermissions() {
        permissions = requests.rows(key: keys.dictation, dictationKeyOn: dictationKeyOn)
    }

    public func allow(_ kind: Permissions.Kind) {
        requests.allow(kind) { [weak self] in self?.refreshPermissions() }
    }

    public func chooseLanguage(_ index: Int) {
        guard index != languageIndex, HomeModel.languages.indices.contains(index) else { return }
        languageIndex = index
        assistant.setDictationLanguage(hinglish: index > 0, accurate: index == 2)
    }

    /// "Start listening" on the "Hey Jarvis" step: as the assistant is now, never as the step last showed it, so it
    /// can't pause listening instead.
    public func startListening() {
        if assistant.mode == .paused {
            assistant.toggleListening()
        }

        mode = assistant.mode
    }

    /// A role of "What do you do?": its words go into "Words I use often" at once.
    public func chooseProfession(_ role: String) {
        profession = role
        professionNote = nil
        assistant.addProfession(role) { [weak self] added in
            MainActor.assumeIsolated {
                guard let self, self.profession == role else { return }
                self.professionNote = Self.professionNote(added)
            }
        }
    }

    /// Keep history, or keep nothing (which deletes History).
    public func setKeepHistory(_ on: Bool) {
        guard on != keepHistory else { return }
        keepHistory = on
        history?.keeps = on
        saveKeepHistory(on)
    }

    // MARK: The assistant's events

    public func showActivity(_ activity: AssistantActivity) {
        mode = activity.mode
        speechReady = assistant.speechReady
        let label = activity.label
        dictation = label == DictationLabels.listening || label == DictationLabels.transcribing ? label : nil
        if speechReady {
            speechProgress = nil
            speechProblem = nil
        } else if dictation == nil {
            // A download or load that ended without the model clears its line: the status says why.
            speechProgress = label
            if label != nil {
                speechProblem = nil
            }
        }
    }

    /// A status line: the mode, and while the speech model isn't ready, an error is why (its download or load failed).
    public func showStatus(_ update: AssistantStatus) {
        mode = update.mode
        speechReady = assistant.speechReady
        if speechReady {
            speechProblem = nil
        } else if update.kind == .error {
            speechProblem = update.message
        }
    }

    /// "Hey Jarvis" was heard.
    public func woke() {
        if step == .heyJarvis {
            heardWake = true
        }
    }

    public func setDictationLanguage(hinglish: Bool, accurate: Bool) {
        languageIndex = HomeModel.languageIndex(hinglish: hinglish, accurate: accurate)
    }

    // MARK: What the steps say

    /// Under a practice box: why dictation can't work yet, or what it's doing.
    public var practiceStatus: (text: String, warning: Bool)? {
        if !speechReady {
            if let speechProblem {
                return (speechProblem, true)
            }

            let progress = speechProgress.map { " (\($0))" } ?? ""
            return ("The speech model isn't ready yet\(progress). Try this once it is.", true)
        }

        if dictation == DictationLabels.listening {
            return ("Listening… tap \(keys.dictation) when you're done.", false)
        }

        return dictation == DictationLabels.transcribing ? (DictationLabels.transcribing, false) : nil
    }

    /// How the practice sentence is laid out in an empty box that takes line breaks: the formatter, then ThumbFree's
    /// layout.
    public nonisolated static func laidOut(_ heard: String, email: Bool) -> String {
        DictationLayout.apply(
            DictationFormatter().format(heard), LayoutContext(multiLine: true, atStart: true, email: email))
    }

    /// The first dictation worked.
    public nonisolated static func tried(_ text: String) -> Bool { !DotNet.isNullOrWhiteSpace(text) }

    /// The email was laid out, with only the correction.
    public nonisolated static func wroteEmail(_ text: String) -> Bool {
        let text = DotNet.replace(text, "\r\n", "\n")
        return text.contains("\n\n") && text.contains("4")
    }

    /// The list was made.
    public nonisolated static func madeList(_ text: String) -> Bool {
        DotNet.replace(text, "\r\n", "\n").contains("\n- ")
    }

    /// "Added GitHub, Kubernetes and Docker.", "Added … and 12 more.", or why nothing was.
    nonisolated static func professionNote(_ added: [String]?) -> String {
        guard let added else { return "Couldn't save your field's words. Try again in Settings." }
        switch added.count {
        case 0: return "Those words are already in your list."
        case 1: return "Added \(added[0])."
        case 2...6: return "Added \(added.dropLast().joined(separator: ", ")) and \(added[added.count - 1])."
        default: return "Added \(added.prefix(6).joined(separator: ", ")) and \(added.count - 6) more."
        }
    }

    /// A download's percentage in its line ("Downloading speech model… 42%"), from 0 to 1.
    nonisolated static func fraction(_ line: String?) -> Double? {
        guard let line, line.hasSuffix("%") else { return nil }
        let digits = line.dropLast().reversed().prefix { $0.isNumber }
        guard !digits.isEmpty, let percent = Double(String(digits.reversed())) else { return nil }
        return min(max(percent / 100, 0), 1)
    }
}

/// The guide's content: the steps' progress and Skip at the top, the step, and Back and its buttons at the bottom.
struct GuideView: View {
    @ObservedObject var model: GuideModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 18) {
                GuideProgress(at: model.step.rawValue, of: GuideModel.Step.allCases.count)
                Button("Skip") { model.finish() }
                    .buttonStyle(.link)
                    .foregroundStyle(.secondary)
                    .help("Close the guide. Home, Settings and the menu offer it again.")
            }
            .padding(EdgeInsets(top: 36, leading: 48, bottom: 4, trailing: 40))

            ScrollView {
                step
                    .padding(EdgeInsets(top: 8, leading: 48, bottom: 24, trailing: 48))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(model.step)
                    .transition(.opacity)
            }
            .animation(Motion.animation(180), value: model.step)

            HStack(spacing: 10) {
                if model.step != .welcome {
                    Button("Back") { model.back() }
                        .controlSize(.large)
                }

                Spacer()
                secondary
                Button(primaryTitle) { model.next() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(Self.returnGoesOn(model.step) ? .defaultAction : nil)
            }
            .padding(EdgeInsets(top: 12, leading: 48, bottom: 22, trailing: 48))
        }
        .frame(minWidth: 640, minHeight: 560)
    }

    /// Return presses the step's main button, except where there's a practice box, in which it types a new line.
    static func returnGoesOn(_ step: GuideModel.Step) -> Bool {
        ![.tryIt, .email, .list].contains(step)
    }

    private var primaryTitle: String {
        switch model.step {
        case .welcome: return "Get started"
        case .history: return "Finish"
        default: return "Next"
        }
    }

    @ViewBuilder private var secondary: some View {
        if model.step == .permissions && !model.permissions.isEmpty {
            Button("Not now") { model.next() }.controlSize(.large)
        } else if model.step == .profession && model.profession == nil {
            Button("Skip") { model.next() }.controlSize(.large)
        }
    }

    @ViewBuilder private var step: some View {
        switch model.step {
        case .welcome: welcome
        case .permissions: permissions
        case .speech: speech
        case .tryIt: tryIt
        case .email:
            GuidePractice(
                model: model, box: model.emailBox, heading: "Now try writing an email",
                toSay: GuideModel.Texts.emailToSay, caption: "Your email", placeholder: "Email",
                expected: GuideModel.laidOut(GuideModel.Texts.emailHeard, email: true),
                success: GuideModel.wroteEmail,
                well: "Well done. Voice Assistant laid out your email and kept only your correction.")
        case .list:
            GuidePractice(
                model: model, box: model.listBox, heading: "Now make a list", toSay: GuideModel.Texts.listToSay,
                caption: "Your notes", placeholder: "Notes",
                expected: GuideModel.laidOut(GuideModel.Texts.listToSay, email: false),
                success: GuideModel.madeList, well: "Great. Voice Assistant made the list for you.")
        case .heyJarvis: heyJarvis
        case .profession: profession
        case .history: history
        }
    }

    // MARK: Steps

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 0) {
            AppLogo.Mark(size: 64)
                .padding(.top, 8)
                .accessibilityHidden(true)
            GuideText.title("Talk to your Mac.\nNo internet needed.")
            GuideText.line(
                "Voice Assistant types what you say in any app, and does what you ask, entirely on this Mac.")
            GuidePoint(
                symbol: "lock.shield", head: "Your voice stays on this Mac",
                text: "Speech is recognised right here: no account, no cloud, and no recordings kept.")
            GuidePoint(
                symbol: "keyboard", head: "Tap, talk, tap",
                text: "Tap \(model.keys.dictation) and speak, watching your words appear. Tap it again and they're "
                    + "typed where the cursor is. Nothing to hold.")
            GuidePoint(
                symbol: "wand.and.stars", head: "Writes like you meant to",
                text: "No ums, punctuation added, and emails and lists laid out for you.")
            GuidePoint(
                symbol: "waveform", head: "“Hey Jarvis”",
                text: "Open apps, click buttons, type and send messages, and keep ideas and reminders, hands-free.")
            GuidePoint(
                symbol: "character.bubble", head: "English and Hinglish",
                text: "Hindi + English, typed in Roman letters.")
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 0) {
            GuideText.title("Let Voice Assistant hear you and type for you")
            GuideText.line(
                "The microphone listens for “Hey Jarvis” and to your dictation, and what it hears becomes text on this "
                    + "Mac. Accessibility lets it type what you say and use other apps for you.")
            if model.permissions.isEmpty {
                GuideText.done("macOS allows everything Voice Assistant needs.")
            } else {
                PermissionsCard(rows: model.permissions) { model.allow($0) }
                    .padding(.top, 14)
                Button("Check again") { model.refreshPermissions() }
                    .padding(.top, 12)
            }
        }
    }

    private var speech: some View {
        let choice = Binding<Int>(get: { model.languageIndex }, set: { (index: Int) in model.chooseLanguage(index) })
        return VStack(alignment: .leading, spacing: 0) {
            GuideText.title("Choose how you dictate")
            GuideText.line(
                "Speech becomes text through a model on this Mac. It downloads once, the first time, then never needs "
                    + "the internet.")
            Picker("Dictation language", selection: choice) {
                ForEach(HomeModel.languages.indices, id: \.self) { (index: Int) in
                    Text(verbatim: HomeModel.languages[index]).tag(index)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .padding(EdgeInsets(top: 16, leading: 0, bottom: 6, trailing: 0))
            GuideText.muted(
                (model.keys.hotkeys.language.isEmpty
                    ? "" : "\(model.keys.hotkeys.language) switches between English and Hindi + English at any time. ")
                    + "Voice commands are always English.")
            if model.speechReady {
                GuideText.done("The speech model is ready.")
            } else if let problem = model.speechProblem {
                GuideText.problem(problem)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: model.speechProgress ?? "Getting the speech model ready…").font(.headline)
                    if let fraction = GuideModel.fraction(model.speechProgress) {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }

                    Text(verbatim: "You can carry on while it downloads.").font(.callout).foregroundStyle(.secondary)
                }
                .padding(.top, 18)
            }
        }
    }

    private var tryIt: some View {
        TryItStep(model: model, box: model.tryBox)
    }

    private var heyJarvis: some View {
        VStack(alignment: .leading, spacing: 0) {
            GuideText.title("Say “Hey Jarvis”")
            GuideText.line(
                "Voice Assistant listens for “Hey Jarvis” on this Mac. The notch lights up when it hears you; then say "
                    + "a command, such as “show my ideas”. Saying nothing lets it go back to waiting.")
            if !model.wakeWordOn {
                GuideText.problem("“Hey Jarvis” is off in Settings.")
            } else if model.mode == .paused {
                GuideText.problem("Listening is paused, so it can't hear “Hey Jarvis”.")
                Button("Start listening") { model.startListening() }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 10)
            } else if model.heardWake {
                GuideText.done("Jarvis heard you.")
            } else {
                Label {
                    Text(verbatim: "Waiting for “Hey Jarvis”…")
                } icon: {
                    Image(systemName: "waveform").foregroundStyle(.tint)
                }
                .font(.headline)
                .padding(.top, 16)
            }

            GuideText.muted(
                "Esc cancels. "
                    + (model.keys.hotkeys.pause.isEmpty ? "" : "\(model.keys.hotkeys.pause) or ")
                    + "Pause in the bubble stops listening and turns the microphone off; tapping "
                    + "\(model.keys.dictation) still dictates.")
                .padding(.top, 14)
        }
    }

    private var profession: some View {
        VStack(alignment: .leading, spacing: 0) {
            GuideText.title("What do you do?")
            GuideText.muted(
                "Optional. Voice Assistant adds your field's names and terms to Words I use often, so they're spelled "
                    + "right from the start. They stay on this Mac, and you can edit the list in Settings.")
            WrapStack(spacing: 8, lineSpacing: 8) {
                ForEach(Professions.all.map(\.role), id: \.self) { (role: String) in
                    GuideChip(
                        label: role, chosen: model.profession.map { DotNet.equalsOrdinalIgnoreCase($0, role) } ?? false
                    ) { model.chooseProfession(role) }
                }
            }
            .padding(.top, 16)
            if let note = model.professionNote {
                GuideText.done(note)
            }
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 0) {
            GuideText.title("Your words stay yours")
            GuideText.muted("Choose what Voice Assistant keeps of what you dictate.")
            GuideChoice(
                head: "Keep 30 days of History", symbol: "clock.arrow.circlepath",
                text: "What you dictate is kept on this Mac only, never from private browser windows, so you can "
                    + "search it and copy it again. Delete it any time.",
                chosen: model.keepHistory
            ) { model.setKeepHistory(true) }
            GuideChoice(
                head: "Keep nothing", symbol: "lock",
                text: "Dictations are typed, then forgotten. History stays empty.", chosen: !model.keepHistory
            ) { model.setKeepHistory(false) }
        }
    }
}

/// "Try it": a first dictation into a box.
private struct TryItStep: View {
    @ObservedObject var model: GuideModel
    @ObservedObject var box: PracticeBox

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GuideText.title("Try it")
            GuideText.line(
                "Click in the box below. Tap \(model.keys.dictation), say anything you like, then tap "
                    + "\(model.keys.dictation) again.")
            PracticeEditor(box: box, placeholder: "Your words appear here", lines: 4)
                .padding(.top, 16)
            if GuideModel.tried(box.text) {
                GuideText.done("That's it. It works the same way in any app.")
            }

            GuidePracticeStatus(model: model)
        }
    }
}

/// A practice round: say the sentence into a box that lays it out, and compare with what Voice Assistant writes.
private struct GuidePractice: View {
    @ObservedObject var model: GuideModel
    @ObservedObject var box: PracticeBox
    let heading: String
    let toSay: String
    let caption: String
    let placeholder: String
    let expected: String
    let success: (String) -> Bool
    let well: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GuideText.title(heading)
            GuideText.muted(
                "Click in the box, tap \(model.keys.dictation), say this, then tap \(model.keys.dictation) again:")
            Text(verbatim: "“\(toSay)”")
                .font(.title3.italic())
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    GuideText.caption(caption)
                    PracticeEditor(box: box, placeholder: placeholder, lines: 7)
                }
                .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 6) {
                    GuideText.caption("Voice Assistant writes")
                    Text(verbatim: expected)
                        .font(.system(size: 14))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(EdgeInsets(top: 8, leading: 11, bottom: 10, trailing: 11))
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.08)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.accentColor.opacity(0.25)))
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.top, 16)
            if success(box.text) {
                GuideText.done(well)
            }

            if !model.smartFormatting {
                GuideText.problem("Smart formatting is off in Settings, so emails and lists aren't laid out.")
                Button("Open Settings") { model.openSettings() }
                    .padding(.top, 8)
            }

            GuidePracticeStatus(model: model)
        }
    }
}

/// Under a practice box: whether dictation can work yet, and what it's doing.
private struct GuidePracticeStatus: View {
    @ObservedObject var model: GuideModel

    var body: some View {
        if let status = model.practiceStatus {
            Text(verbatim: status.text)
                .font(.callout)
                .foregroundStyle(status.warning ? Color(nsColor: .systemOrange) : .secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 10)
        }
    }
}

/// The steps as segments, those done and the current one in the accent colour.
private struct GuideProgress: View {
    let at: Int
    let of: Int

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<of, id: \.self) { (index: Int) in
                Capsule()
                    .fill(index <= at ? Color.accentColor : Color(nsColor: .quaternaryLabelColor))
                    .frame(height: 4)
            }
        }
        .animation(Motion.animation(180), value: at)
        .accessibilityElement()
        .accessibilityLabel(Text(verbatim: "Step \(at + 1) of \(of)"))
    }
}

/// A point on the welcome step: its symbol in a soft circle, a head and a line.
private struct GuidePoint: View {
    let symbol: String
    let head: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.accentColor.opacity(0.12)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: head).font(.headline)
                Text(verbatim: text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 14)
    }
}

/// A role of "What do you do?", filled with the accent colour once it's chosen (in any window, key or not).
private struct GuideChip: View {
    private static let shape = Capsule(style: .circular)

    let label: String
    let chosen: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 6) {
                if chosen {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                }

                Text(verbatim: label)
            }
            .font(.system(size: 13, weight: chosen ? .semibold : .regular))
            .foregroundStyle(chosen ? Color.white : Color.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Self.shape.fill(chosen ? Color.accentColor : Color(nsColor: .controlBackgroundColor)))
            .overlay(Self.shape.strokeBorder(chosen ? Color.clear : Color(nsColor: .separatorColor)))
            .contentShape(Self.shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// One of the last step's two choices, as a card that shows when it's chosen.
private struct GuideChoice: View {
    let head: String
    let symbol: String
    let text: String
    let chosen: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: chosen ? "checkmark.circle.fill" : symbol)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(chosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .frame(width: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: head).font(.headline)
                    Text(verbatim: text)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(chosen ? Color.accentColor.opacity(0.10) : Color(nsColor: .controlBackgroundColor)))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        chosen ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: chosen ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 14)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// The guide's kinds of text.
private enum GuideText {
    static func title(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 28, weight: .bold))
            .fixedSize(horizontal: false, vertical: true)
            .padding(EdgeInsets(top: 18, leading: 0, bottom: 10, trailing: 0))
            .accessibilityAddTraits(.isHeader)
    }

    static func line(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.title3)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 2)
    }

    static func muted(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.body)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 2)
    }

    static func caption(_ text: String) -> some View {
        Text(verbatim: text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    }

    static func done(_ text: String) -> some View {
        Label {
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(nsColor: .systemGreen))
        }
        .font(.headline)
        .padding(.top, 14)
    }

    static func problem(_ text: String) -> some View {
        Label {
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color(nsColor: .systemOrange))
        }
        .font(.headline)
        .padding(.top, 14)
    }
}
