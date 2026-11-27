import AppKit
import ThumbFreeCore
import ThumbFreeMac
import VoiceAssistantCore
import XCTest
@testable import VoiceAssistantApp

/// The first-run guide (`GuideModel`, `PracticeBox`) and how a dictation reaches its practice boxes
/// (`AssistantHost.practice`).
final class GuideTests: XCTestCase {
    // MARK: The model

    /// Next and Back go through the steps; Finish (or Skip) saves that it's done once and opens Home, and closing the
    /// window afterwards saves nothing more. Closing it early counts as done too, without opening Home.
    @MainActor
    func testFinishingOrClosingTheGuideMarksItDone() {
        let guide = GuideRig()
        XCTAssertEqual(guide.model.step, .welcome)
        guide.model.back()
        XCTAssertEqual(guide.model.step, .welcome)
        for _ in 1..<GuideModel.Step.allCases.count {
            guide.model.next()
        }

        XCTAssertEqual(guide.model.step, .history)
        guide.model.back()
        XCTAssertEqual(guide.model.step, .profession)
        guide.model.go(.history)
        guide.model.next()
        guide.model.closed()
        XCTAssertEqual(guide.saved, 1)
        XCTAssertEqual(guide.finished, 1)

        let closed = GuideRig()
        closed.model.next()
        closed.model.closed()
        XCTAssertEqual(closed.saved, 1)
        XCTAssertEqual(closed.finished, 0)
    }

    /// The speech step follows the model's download until it's loaded; until then a practice box says it can't work
    /// yet, and while dictating it says what's happening.
    @MainActor
    func testThePracticeBoxesSayWhenDictationCantWorkYet() {
        let guide = GuideRig(ready: false)
        guide.model.showActivity(AssistantActivity(mode: .paused, label: "Downloading speech model… 42%"))
        XCTAssertEqual(guide.model.speechProgress, "Downloading speech model… 42%")
        XCTAssertEqual(GuideModel.fraction(guide.model.speechProgress) ?? 0, 0.42, accuracy: 0.0001)
        XCTAssertEqual(guide.model.practiceStatus?.warning, true)
        XCTAssertTrue(guide.model.practiceStatus?.text.contains("42%") == true)

        guide.assistant.speechReady = true
        guide.model.showActivity(AssistantActivity(mode: .standby, label: DictationLabels.listening))
        XCTAssertNil(guide.model.speechProgress)
        XCTAssertEqual(guide.model.practiceStatus?.text, "Listening… tap Right Option when you're done.")
        guide.model.showActivity(AssistantActivity(mode: .standby, label: nil))
        XCTAssertNil(guide.model.practiceStatus)
    }

    /// A download that fails says why, on the speech step and under the practice boxes, rather than stopping at its
    /// last progress.
    @MainActor
    func testAFailedDownloadSaysWhyInsteadOfItsLastProgress() {
        let guide = GuideRig(ready: false)
        guide.model.showActivity(AssistantActivity(mode: .paused, label: "Downloading speech model… 42%"))
        let failed = "Couldn't download the speech model. Check the internet connection and restart Voice Assistant."
        guide.model.showStatus(AssistantStatus(mode: .paused, kind: .error, message: failed))
        guide.model.showActivity(AssistantActivity(mode: .paused, label: nil))
        XCTAssertNil(guide.model.speechProgress)
        XCTAssertEqual(guide.model.speechProblem, failed)
        XCTAssertEqual(guide.model.practiceStatus?.text, failed)

        guide.model.showActivity(AssistantActivity(mode: .paused, label: "Downloading speech model… 3%"))
        XCTAssertNil(guide.model.speechProblem, "trying again")

        // Opened again after the failure, the guide still says why.
        guide.assistant.speechProblem = failed
        guide.model.refresh()
        XCTAssertEqual(guide.model.speechProblem, failed)
    }

    /// "Start listening" goes by whether the assistant listens now, not by what the step last showed: it never pauses
    /// listening.
    @MainActor
    func testStartListeningNeverPausesListening() {
        let guide = GuideRig()
        guide.model.showStatus(AssistantStatus(mode: .paused, kind: .info, message: ""))
        guide.assistant.mode = .standby
        guide.model.startListening()
        XCTAssertEqual(guide.assistant.calls, [])
        XCTAssertEqual(guide.model.mode, .standby)
    }

    /// The choices act at once: the dictation language, listening, "What do you do?" and History.
    @MainActor
    func testTheStepsChoicesActAtOnce() {
        let guide = GuideRig()
        guide.model.chooseLanguage(2)
        XCTAssertEqual(guide.model.languageIndex, 2)
        guide.model.setDictationLanguage(hinglish: false, accurate: false)
        XCTAssertEqual(guide.model.languageIndex, 0)

        guide.assistant.mode = .paused
        guide.model.showStatus(AssistantStatus(mode: .paused, kind: .info, message: ""))
        guide.model.startListening()
        guide.model.woke()
        XCTAssertFalse(guide.model.heardWake, "only on its step")
        guide.model.go(.heyJarvis)
        guide.model.woke()
        XCTAssertTrue(guide.model.heardWake)

        guide.model.chooseProfession("Developer")
        XCTAssertEqual(guide.assistant.roles, ["Developer"])
        guide.assistant.answer(["GitHub", "Kubernetes", "Docker"])
        XCTAssertEqual(guide.model.professionNote, "Added GitHub, Kubernetes and Docker.")

        guide.history.add("Kept until now", app: "Notes")
        guide.model.setKeepHistory(false)
        XCTAssertFalse(guide.history.keeps)
        XCTAssertEqual(guide.history.entries(), [])
        XCTAssertEqual(guide.keptHistory, [false])
        XCTAssertEqual(
            guide.assistant.calls,
            ["language hinglish: true accurate: true", "toggle listening"])
    }

    func testWhatChoosingARoleAddedIsSaidShortly() {
        XCTAssertEqual(GuideModel.professionNote([]), "Those words are already in your list.")
        XCTAssertEqual(GuideModel.professionNote(["JSON"]), "Added JSON.")
        XCTAssertEqual(
            GuideModel.professionNote(["A", "B", "C", "D", "E", "F", "G", "H"]), "Added A, B, C, D, E, F and 2 more.")
        XCTAssertEqual(
            GuideModel.professionNote(nil), "Couldn't save your field's words. Try again in Settings.")
    }

    /// The practice sentences come out as ThumbFree lays them out (tests/vectors/layout.tsv), which is what the guide
    /// shows next to the boxes and checks for.
    func testThePracticeSentencesAreLaidOutAsThumbFreeLaysThemOut() {
        let email = GuideModel.laidOut(GuideModel.Texts.emailHeard, email: true)
        XCTAssertEqual(email, "Hey Tim,\n\nWould love to connect. Are you available on Friday at 4 PM?\n\nThanks,\nBen")
        XCTAssertTrue(GuideModel.wroteEmail(email))
        XCTAssertFalse(GuideModel.wroteEmail(GuideModel.Texts.emailHeard))
        let list = GuideModel.laidOut(GuideModel.Texts.listToSay, email: false)
        XCTAssertEqual(list, "Things to do today:\n- Order groceries.\n- Go on a walk.\n- Call mom.")
        XCTAssertTrue(GuideModel.madeList(list))
        XCTAssertFalse(GuideModel.madeList(GuideModel.Texts.listToSay))
    }

    // MARK: The practice boxes

    /// A box takes dictation only while it says so, and not once it's gone; the text before its cursor is how the next
    /// dictation is laid out.
    @MainActor
    func testAPracticeBoxTakesDictationWhileFocusedAndTellsWhereItsCursorIs() async {
        let practice = PracticeHost()
        var box: PracticeBox? = PracticeBox(email: true, practice: practice)
        box?.takesDictation(true)
        XCTAssertTrue(practice.active === box)
        box?.edited("Hi Tim,\n\nSee you", caret: 9)
        XCTAssertEqual(box?.target, DictationTarget(multiLine: true, textBefore: "Hi Tim,\n\n", email: true))
        box?.insert("Thanks")
        await Task.yield()
        let inserted = await eventuallyOnMain { box?.text == "Hi Tim,\n\nSee youThanks" }
        XCTAssertTrue(inserted, box?.text ?? "")
        box?.takesDictation(false)
        XCTAssertNil(practice.active)
        box?.takesDictation(true)
        box = nil
        XCTAssertNil(practice.active, "held weakly")
    }

    // MARK: The host

    /// While a practice box takes dictation, a dictation goes to it, laid out as for an email box, and nowhere else:
    /// nothing is typed into the app in front, and History keeps nothing. Afterwards dictation types as before.
    func testADictationGoesToTheGuidesPracticeBoxAndNowhereElse() async throws {
        var settings = HostRig.settings()
        settings.livePreview = false
        let history = HistoryStore(path: nil, keeps: true)
        let rig = HostRig(settings: settings, history: history)
        _ = await rig.startListening()
        let box = PracticeRecorder(DictationTarget(multiLine: true, textBefore: "", email: true))
        rig.host.practice.setActive(box)
        await dictate(rig, 1, GuideModel.Texts.emailHeard)
        let practised = await eventually { !box.inserted.value.isEmpty }
        XCTAssertTrue(practised)
        XCTAssertEqual(box.inserted.value, [GuideModel.laidOut(GuideModel.Texts.emailHeard, email: true)])
        XCTAssertEqual(rig.desktop.typed, [])
        XCTAssertEqual(history.entries(), [])

        rig.host.practice.release(box)
        await dictate(rig, 2, "hello world")
        let typed = await eventually { rig.desktop.typed.joined().contains("Hello world") }
        XCTAssertTrue(typed, "\(rig.desktop.typed)")
        XCTAssertEqual(box.inserted.value.count, 1)
        await rig.close()
    }

    /// "What do you do?" adds the role's words to settings.json and spells dictation with them at once, saying which
    /// were added; a second time, none are.
    func testChoosingARoleAddsItsWordsAtOnce() async throws {
        var settings = HostRig.settings()
        settings.livePreview = false
        let rig = HostRig(settings: settings)
        _ = await rig.startListening()
        let added = Locked<[[String]?]>([])
        rig.host.addProfession("Developer") { words in added.update { $0.append(words) } }
        let answered = await eventually { added.value.count == 1 }
        XCTAssertTrue(answered)
        let words = try XCTUnwrap(added.value.first ?? nil)
        XCTAssertTrue(words.contains("Kubernetes"), "\(words)")
        let file = try AppSettings.loadForEdit(from: rig.paths.settingsFile)
        XCTAssertEqual(file.profession, "Developer")
        XCTAssertTrue(file.dictationVocabulary.contains("Kubernetes"))

        await dictate(rig, 1, "deploy it on kubernetis")
        let spelled = await eventually { rig.desktop.typed.joined().contains("Kubernetes") }
        XCTAssertTrue(spelled, "\(rig.desktop.typed)")

        rig.host.addProfession("Developer") { words in added.update { $0.append(words) } }
        let again = await eventually { added.value.count == 2 }
        XCTAssertTrue(again)
        XCTAssertEqual(added.value.last, .some([]))
        await rig.close()
    }

    // MARK: The app's UI

    /// The guide opens at launch, instead of the window, until it's done; Finish opens the window at Home. Once done,
    /// launch opens the window, and the menu's "Show the guide again" opens the guide.
    @MainActor
    func testTheGuideOpensAtLaunchUntilItsDone() async throws {
        let rig = try AppUIRig()
        var made: [GuideRecorder] = []
        var events: [AppUI.GuideEvents] = []
        let guide = { (given: AppUI.GuideEvents) -> GuideShowing in
            let recorder = GuideRecorder()
            made.append(recorder)
            events.append(given)
            return recorder
        }

        rig.makeUI(guide: guide)
        rig.ui.showAtLaunch(background: true)
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(made[0].brought, 1)
        XCTAssertEqual(rig.window.opened, [])
        let listening = await rig.startListening()
        XCTAssertTrue(listening)
        XCTAssertTrue(made[0].statuses.contains(HostRig.listening), "the guide follows the assistant's status")
        rig.ui.showGuide()
        XCTAssertEqual(made.count, 1, "brought forward, not made again")
        XCTAssertEqual(made[0].brought, 2)

        events[0].finished()
        XCTAssertTrue(made[0].closedByApp)
        events[0].closed()
        XCTAssertEqual(rig.window.opened, [.home])
        XCTAssertNil(rig.ui.guide)
        await rig.close()

        let done = try AppUIRig()
        var settings = AppSettings()
        settings.guideDone = true
        made = []
        done.makeUI(settings: settings, guide: guide)
        done.ui.showAtLaunch(background: false)
        XCTAssertEqual(made.count, 0)
        XCTAssertEqual(done.window.opened, [.home])
        done.menuBar.menu.click(done.menuBar.menu.guide)
        XCTAssertEqual(made.count, 1)
        await done.close()
    }

    // MARK: Helpers

    /// A dictation with the dictation key: `words` are what the speech model hears.
    private func dictate(_ rig: HostRig, _ id: Int, _ words: String) async {
        rig.host.beginDictationCapture(id)
        let recording = await eventually { rig.log.labels.filter { $0 == DictationLabels.listening }.count == id }
        XCTAssertTrue(recording)
        rig.microphone.feed(TestAudio.tone(1))
        rig.speech.english.hears(words)
        rig.host.endDictationCapture(cancel: false)
    }

    @MainActor
    private func eventuallyOnMain(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if condition() {
                return true
            }

            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        return condition()
    }
}

/// A guide and what it told the app.
@MainActor
final class GuideRig {
    let assistant: GuideAssistant
    let history = HistoryStore(path: nil, keeps: true)
    private(set) var model: GuideModel!
    private(set) var saved = 0
    private(set) var finished = 0
    private(set) var keptHistory: [Bool] = []

    init(ready: Bool = true, permissions: Permissions = Permissions(system: PagePermissionSystem())) {
        assistant = GuideAssistant(ready: ready)
        model = GuideModel(
            assistant: assistant, keys: KeyNames(dictation: "Right Option"), settings: AppSettings(), history: history,
            permissions: permissions, saveDone: { [unowned self] in saved += 1 },
            saveKeepHistory: { [unowned self] on in keptHistory.append(on) },
            finished: { [unowned self] in finished += 1 })
    }
}

/// The assistant host as the guide sees it, recording what it's asked.
final class GuideAssistant: GuideControls, @unchecked Sendable {
    var mode = InteractionMode.standby
    var hinglishDictation = false
    var hinglishAccurate = false
    var speechReady: Bool
    var speechProblem: String?
    let practice = PracticeHost()
    private(set) var calls: [String] = []
    private(set) var roles: [String] = []
    private var pending: (@Sendable ([String]?) -> Void)?

    init(ready: Bool) {
        speechReady = ready
    }

    func toggleListening() {
        calls.append("toggle listening")
    }

    func setDictationLanguage(hinglish: Bool, accurate: Bool) {
        calls.append("language hinglish: \(hinglish) accurate: \(accurate)")
    }

    func forgetLearned() {
        calls.append("forget learned")
    }

    func addProfession(_ role: String, done: @escaping @Sendable ([String]?) -> Void) {
        roles.append(role)
        pending = done
    }

    /// The host's answer to `addProfession`, as it comes: on the main thread.
    func answer(_ words: [String]?) {
        pending?(words)
        pending = nil
    }
}

/// A practice box in the host's tests: what it was given.
final class PracticeRecorder: PracticeTarget, @unchecked Sendable {
    let target: DictationTarget
    let inserted = Locked<[String]>([])
    let live = Locked<[String?]>([])

    init(_ target: DictationTarget) {
        self.target = target
    }

    func showLive(_ text: String?) {
        live.update { $0.append(text) }
    }

    func insert(_ text: String) {
        inserted.update { $0.append(text) }
    }
}

/// The guide's window, recording what the app asked of it.
@MainActor
final class GuideRecorder: GuideShowing {
    var isVisible = false
    private(set) var brought = 0
    private(set) var closedByApp = false
    private(set) var activities: [AssistantActivity] = []
    private(set) var statuses: [String] = []
    private(set) var wakes = 0

    func bring() {
        brought += 1
        isVisible = true
    }

    func close() {
        closedByApp = true
        isVisible = false
    }

    func showActivity(_ activity: AssistantActivity) {
        activities.append(activity)
    }

    func showStatus(_ update: AssistantStatus) {
        statuses.append(update.message)
    }

    func woke() {
        wakes += 1
    }

    func setDictationLanguage(hinglish: Bool, accurate: Bool) {}

    func refreshPermissions() {}
}
