import Foundation
import ThumbFreeCore
import ThumbFreeMac
import ThumbFreeSpeech
import VoiceAssistantBoard
import VoiceAssistantCore
import VoiceAssistantMac
import XCTest
@testable import VoiceAssistantApp

/// The desktop the host types into and opens apps on, in memory.
final class FakeDesktop: JarvisDesktop, @unchecked Sendable {
    static let textEdit = WindowInfo(
        handle: 7, processId: 70, processName: "com.apple.TextEdit", title: "Notes.txt", appName: "TextEdit")

    let brainPlatform = BrainPlatform.mac

    private let lock = NSLock()
    private var frontWindow: WindowInfo? = FakeDesktop.textEdit
    private var fieldCheck = AssistantFieldCheck.safe
    private var focusInfo: FocusInfo?
    private var typedTexts: [String] = []
    private var openedApps: [String] = []
    private var clickableElements: [UiElement] = []
    private var dictationBox: DictationTarget?
    private var selected: String?

    /// The text selected in the focused box; typing replaces it.
    var selection: String? {
        get { lock.withLock { selected } }
        set { lock.withLock { selected = newValue } }
    }

    /// The focused box as dictation reads it; nil: it can't be read.
    var box: DictationTarget? {
        get { lock.withLock { dictationBox } }
        set { lock.withLock { dictationBox = newValue } }
    }

    var front: WindowInfo? {
        get { lock.withLock { frontWindow } }
        set { lock.withLock { frontWindow = newValue } }
    }

    /// What the window in front has that can be clicked ("show numbers").
    var clickable: [UiElement] {
        get { lock.withLock { clickableElements } }
        set { lock.withLock { clickableElements = newValue } }
    }

    var field: AssistantFieldCheck {
        get { lock.withLock { fieldCheck } }
        set { lock.withLock { fieldCheck = newValue } }
    }

    var focus: FocusInfo? {
        get { lock.withLock { focusInfo } }
        set { lock.withLock { focusInfo = newValue } }
    }

    var typed: [String] { lock.withLock { typedTexts } }

    var opened: [String] { lock.withLock { openedApps } }

    func foregroundWindow() -> WindowInfo? { front }

    func openOrActivate(_ app: AppEntry, newWindow: Bool) async throws -> DesktopResult {
        lock.withLock { openedApps.append(app.name) }
        return .ok("Opened \(app.name).", window: front)
    }

    func prepareTextTarget(_ window: WindowInfo, profile: AppEntry?) async throws -> TextTargetResult {
        TextTargetResult(success: true, message: "Ready.", hasTrailingText: false, focusIsEditable: true)
    }

    func focusSearchBox(_ window: WindowInfo) async throws -> TextTargetResult {
        TextTargetResult(success: false, message: "There's no search box.")
    }

    func checkFocusedField() -> AssistantFieldCheck { field }

    func focusedTextEndsWithNonWhitespace() -> Bool? { false }

    func dictationTarget() -> DictationTarget? { box }

    func selectedText() -> String? { selection }

    func typeText(_ text: String) throws {
        lock.withLock {
            typedTexts.append(text)
            selected = nil
        }
    }

    func pressKeys(_ chord: String) throws {}

    func backspace(_ count: Int) throws {}

    func describeFocus() -> FocusInfo? { focus }

    func listClickable(_ window: WindowInfo) async throws -> [UiElement] { clickable }
}

/// A microphone the test speaks into.
final class FakeMicrophone: Microphone, @unchecked Sendable {
    struct Unplugged: Error {}

    private let lock = NSLock()
    private var running = false
    private var problem: Error?
    private var holding = false
    private var begun = 0
    private var samplesHandler: (@Sendable ([Float]) -> Void)?
    private var failureHandler: (@Sendable (Error) -> Void)?

    var isRunning: Bool { lock.withLock { running } }

    /// What `start` throws.
    var startError: Error? {
        get { lock.withLock { problem } }
        set { lock.withLock { problem = newValue } }
    }

    func setHandlers(samples: @escaping @Sendable ([Float]) -> Void, failure: @escaping @Sendable (Error) -> Void) {
        lock.withLock {
            samplesHandler = samples
            failureHandler = failure
        }
    }

    /// `start` waits until this is false again, as the permission check and the audio engine take a moment.
    var holdsStart: Bool {
        get { lock.withLock { holding } }
        set { lock.withLock { holding = newValue } }
    }

    /// How many times `start` was called.
    var startsBegun: Int { lock.withLock { begun } }

    func start() async throws {
        lock.withLock { begun += 1 }
        while holdsStart {
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        try lock.withLock {
            if let problem {
                throw problem
            }

            running = true
        }
    }

    func stop() async {
        lock.withLock { running = false }
    }

    /// Sends `audio` as the microphone does: in 30 ms chunks, here and now.
    func feed(_ audio: [Float]) {
        let handler = lock.withLock { samplesHandler }
        var at = 0
        while at < audio.count {
            let end = min(at + 480, audio.count)
            handler?(Array(audio[at..<end]))
            at = end
        }
    }

    /// The microphone stops by itself, as when it's unplugged.
    func fail() {
        let handler: (@Sendable (Error) -> Void)? = lock.withLock {
            running = false
            return failureHandler
        }

        handler?(Unplugged())
    }
}

/// A speech model that hears what the test says it hears.
final class FakeModel: SpeechModel, @unchecked Sendable {
    let name: String

    private let lock = NSLock()
    private var replies: [String] = []
    private var standing = ""
    private var byLevel: [(level: Float, text: String)] = []
    private var heard: [Int] = []
    private var isClosed = false

    init(_ name: String) {
        self.name = name
    }

    /// What it hears next, one call each, before `always`.
    func hears(_ texts: String...) {
        lock.withLock { replies += texts }
    }

    /// What it hears when nothing else is queued.
    var always: String {
        get { lock.withLock { standing } }
        set { lock.withLock { standing = newValue } }
    }

    /// Phrases told apart by how loud they are (`TestAudio.tone(_:level:)`): what it hears is the text of each
    /// stretch of sound in the audio, in order, whatever audio it's given and however often. Before `hears`.
    var phrases: [(level: Float, text: String)] {
        get { lock.withLock { byLevel } }
        set { lock.withLock { byLevel = newValue } }
    }

    /// The lengths of the audio it was given, silence aside.
    var calls: [Int] { lock.withLock { heard } }

    var closed: Bool { lock.withLock { isClosed } }

    func transcribe(_ samples: [Float]) throws -> Transcription {
        lock.withLock {
            // A warm-up's silence hears nothing and doesn't use up a reply.
            guard samples.contains(where: { $0 != 0 }) else { return Transcription(text: "", probability: 0) }
            heard.append(samples.count)
            if !byLevel.isEmpty {
                let texts = TestAudio.sounds(in: samples).compactMap { sound in
                    byLevel.first { abs($0.level - sound.peak) < 0.02 }?.text
                }

                return Transcription(text: texts.joined(separator: " "), probability: 0.9, elapsed: 0.01)
            }

            let text = replies.isEmpty ? standing : replies.removeFirst()
            return Transcription(text: text, probability: 0.9, elapsed: 0.01)
        }
    }

    func close() {
        lock.withLock { isClosed = true }
    }
}

/// Kroko in memory, phrases told apart by how loud they are (`phrases`, as `FakeModel.phrases`). A session finishes
/// each stretch of sound once 0.7 s of silence follows it; the one still going is the partial, unpunctuated; `finish`
/// finishes it too.
final class FakeStreamingModel: StreamingSpeechModel, @unchecked Sendable {
    private let lock = NSLock()
    private var byLevel: [(level: Float, text: String)] = []
    private var made: [FakeSession] = []
    private var whole = 0

    var phrases: [(level: Float, text: String)] {
        get { lock.withLock { byLevel } }
        set { lock.withLock { byLevel = newValue } }
    }

    /// The sessions it started, in order.
    var sessions: [FakeSession] { lock.withLock { made } }

    /// Recordings it heard whole, rather than as they were spoken (warm-ups aside).
    var transcriptions: Int { lock.withLock { whole } }

    func text(of peak: Float) -> String {
        lock.withLock { byLevel.first { abs($0.level - peak) < 0.02 }?.text ?? "" }
    }

    func transcribe(_ samples: [Float]) throws -> Transcription {
        guard samples.contains(where: { $0 != 0 }) else { return Transcription(text: "", probability: 0) }
        lock.withLock { whole += 1 }
        let text = TestAudio.sounds(in: samples).map { self.text(of: $0.peak) }.joined(separator: " ")
        return Transcription(text: text, probability: 0.9, elapsed: 0.01)
    }

    func startSession() throws -> SpeechSession {
        let session = FakeSession(self)
        lock.withLock { made.append(session) }
        return session
    }

    func close() {}
}

final class FakeSession: SpeechSession, @unchecked Sendable {
    private let model: FakeStreamingModel
    private let lock = NSLock()
    private var audio: [Float] = []
    private var finishes = 0
    private var isClosed = false

    init(_ model: FakeStreamingModel) {
        self.model = model
    }

    var finished: [String] { heard(atEnd: false).finished }

    var partial: String { heard(atEnd: false).partial }

    var acceptedSamples: Int { lock.withLock { audio.count } }

    var finishCalls: Int { lock.withLock { finishes } }

    var closed: Bool { lock.withLock { isClosed } }

    func accept(_ chunk: [Float]) {
        lock.withLock { audio += chunk }
    }

    func finish() -> [String] {
        lock.withLock { finishes += 1 }
        return heard(atEnd: true).finished
    }

    func close() {
        lock.withLock { isClosed = true }
    }

    private func heard(atEnd: Bool) -> (finished: [String], partial: String) {
        let audio = lock.withLock { self.audio }
        let sounds = TestAudio.sounds(in: audio)
        var finished: [String] = []
        var partial = ""
        for (i, sound) in sounds.enumerated() {
            let next = i + 1 < sounds.count ? sounds[i + 1].start : audio.count
            let text = model.text(of: sound.peak)
            if atEnd || next - sound.end >= 11_200 {
                finished.append(text)
            } else {
                partial = text.trimmingCharacters(in: CharacterSet(charactersIn: ".?!")).lowercased()
            }
        }

        return (finished, partial)
    }
}

/// Silero that finds speech in all of the audio, or in none of it, or (`bySound`) where there's sound.
final class FakeDetector: SpeechDetecting, @unchecked Sendable {
    private let lock = NSLock()
    private var finds = true
    private var sounds = false

    /// Speech is each stretch of sound (`TestAudio.sounds`), so pauses end phrases.
    var bySound: Bool {
        get { lock.withLock { sounds } }
        set { lock.withLock { sounds = newValue } }
    }

    /// False: no speech anywhere, as in music or noise.
    var findsSpeech: Bool {
        get { lock.withLock { finds } }
        set { lock.withLock { finds = newValue } }
    }

    func detect(_ samples: [Float]) throws -> [SpeechRegion] {
        guard findsSpeech, !samples.isEmpty else { return [] }
        if bySound {
            return TestAudio.sounds(in: samples).map {
                SpeechRegion(start: Double($0.start) / 16_000, end: Double($0.end) / 16_000)
            }
        }

        return [SpeechRegion(start: 0, end: Double(samples.count) / 16_000)]
    }

    func close() {}
}

/// ThumbFreeSpeech's Whisper recognizer as `WhisperSpeech` uses it: its options, and the recognizers made to share its
/// model.
final class FakeRecognizer: WhisperRecognizing, @unchecked Sendable {
    let options: RecognizerOptions

    private let lock = NSLock()
    private var sharing: [FakeRecognizer] = []

    init(_ options: RecognizerOptions) {
        self.options = options
    }

    /// The recognizers `sharingModel` made, in order.
    var shared: [FakeRecognizer] { lock.withLock { sharing } }

    func transcription(_ samples: [Float]) throws -> Transcription { Transcription(text: "") }

    func sharingModel(_ options: RecognizerOptions) throws -> WhisperRecognizing {
        let other = FakeRecognizer(options)
        lock.withLock { sharing.append(other) }
        return other
    }

    func close() {}
}

/// whisper.cpp in memory: a model for each kind, by file name; and English dictation's model (ThumbFree's).
final class FakeSpeech: SpeechEngine, @unchecked Sendable {
    let english = FakeModel("english")
    let wake = FakeModel("wake")
    let hinglish = FakeModel("hinglish")
    let accurate = FakeModel("accurate")
    let dictation = FakeModel("dictation")
    let live = FakeStreamingModel()
    let detector = FakeDetector()

    private let lock = NSLock()
    private var loadedFiles: [String] = []
    private var dictationLoads: [String] = []
    private var dictationBroken = false
    private var given: [String: WhisperOptions] = [:]
    private var wakeGiven: WhisperOptions?
    private var warmed = 0

    /// The model files loaded, in order.
    var loaded: [String] { lock.withLock { loadedFiles } }

    /// The options each file was loaded with.
    var options: [String: WhisperOptions] { lock.withLock { given } }

    /// The standby check's options.
    var wakeOptions: WhisperOptions? { lock.withLock { wakeGiven } }

    var warmUps: Int { lock.withLock { warmed } }

    /// English dictation's models loaded: "<id> from <folder> with <threads> threads".
    var dictationLoaded: [String] { lock.withLock { dictationLoads } }

    /// English dictation's model can't be loaded, as a damaged file can't.
    var dictationFails: Bool {
        get { lock.withLock { dictationBroken } }
        set { lock.withLock { dictationBroken = newValue } }
    }

    func loadDictationModel(_ spec: ModelSpec, from directory: String, threads: Int) throws -> SpeechModel {
        try lock.withLock {
            if dictationBroken {
                throw SpeechError.invalidData("Couldn't load the Parakeet model.")
            }

            dictationLoads.append("\(spec.id) from \(directory) with \(threads) threads")
        }

        return spec.streaming ? live : dictation
    }

    func loadModel(at path: String, options: WhisperOptions) throws -> SpeechModel {
        let file = (path as NSString).lastPathComponent
        lock.withLock {
            loadedFiles.append(file)
            given[file] = options
        }

        let settings = AppSettings()
        switch file {
        case settings.hinglishModelFile:
            return hinglish
        case settings.hinglishAccurateModelFile:
            return accurate
        default:
            return english
        }
    }

    func variant(of model: SpeechModel, options: WhisperOptions) throws -> SpeechModel {
        lock.withLock { wakeGiven = options }
        return wake
    }

    func loadDetector(at path: String) throws -> SpeechDetecting { detector }

    func warmUp() {
        lock.withLock { warmed += 1 }
    }
}

/// The model files, in a folder that holds `present` (file names, and ThumbFree models' ids); a download makes a file
/// or model present, unless downloads fail.
final class FakeModels: ModelFiles, @unchecked Sendable {
    static let small = "ggml-small.en-q8_0.bin"
    static let vad = "ggml-silero-v6.2.0.bin"
    static let hinglish = "ggml-hinglish-swift-q8_0.bin"
    static let accurate = "ggml-hinglish-apex-q8_0.bin"

    let folder: String

    private let lock = NSLock()
    private var present: Set<String>
    private var fetched: [String] = []
    private var offline = false
    private var holding = false

    init(folder: String, present: Set<String>) {
        self.folder = folder
        self.present = present
    }

    /// What was downloaded, in order: file names, and ThumbFree models' ids.
    var downloads: [String] { lock.withLock { fetched } }

    /// ThumbFree models' downloads fail, as without the internet.
    var failsDownloads: Bool {
        get { lock.withLock { offline } }
        set { lock.withLock { offline = newValue } }
    }

    func find(_ name: String) -> String? {
        lock.withLock { present.contains(name) } ? (folder as NSString).appendingPathComponent(name) : nil
    }

    /// Whisper downloads wait until this is false again, as a slow first-run download does.
    var holdsDownloads: Bool {
        get { lock.withLock { holding } }
        set { lock.withLock { holding = newValue } }
    }

    func isDownloadable(_ name: String) -> Bool { ModelDownloader.canDownload(name) }

    func download(_ name: String, progress: @escaping @Sendable (Int) -> Void) async throws {
        lock.withLock { fetched.append(name) }
        while holdsDownloads {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        for percent in [0, 50, 100] {
            progress(percent)
        }

        _ = lock.withLock { present.insert(name) }
    }

    func isInstalled(_ spec: ModelSpec) -> Bool { lock.withLock { present.contains(spec.id) } }

    func directory(of spec: ModelSpec) -> String { (folder as NSString).appendingPathComponent(spec.id) }

    func download(_ spec: ModelSpec, progress: @escaping @Sendable (Int) -> Void) async throws {
        let fails = lock.withLock {
            fetched.append(spec.id)
            return offline
        }

        if fails {
            throw DownloadError("The Internet connection appears to be offline.")
        }

        for percent in [0, 5, 50, 100] {
            progress(percent)
        }

        _ = lock.withLock { present.insert(spec.id) }
    }
}

/// The cues played, when they're on.
final class FakeCues: CuePlayer, @unchecked Sendable {
    let enabled: Bool

    private let lock = NSLock()
    private var cues: [Cue] = []

    init(enabled: Bool) {
        self.enabled = enabled
    }

    var played: [Cue] { lock.withLock { cues } }

    func play(_ cue: Cue) {
        if enabled {
            lock.withLock { cues.append(cue) }
        }
    }

    func close() {}
}

/// An AI brain that thinks until it's stopped, and downloads as the test says.
final class FakeBrain: AssistantBrain, @unchecked Sendable {
    private let lock = NSLock()
    private let download: (@Sendable (FakeBrain) async -> Void)?
    private var current = BrainStatus.ready
    private var missing: Int64
    private var handler: (@Sendable (BrainStatus) -> Void)?
    private var asked = 0
    private var done: [String] = []
    private var rewriting: (@Sendable (String, String) -> String)?

    /// - Parameters:
    ///   - missingBytes: What a download would fetch.
    ///   - download: What a download does once the status says it's downloading: it changes the status and the missing
    ///     bytes as LlamaBrain would, and the download ends when it returns. Nil: `startDownload` only records the call.
    init(missingBytes: Int64 = 0, download: (@Sendable (FakeBrain) async -> Void)? = nil) {
        missing = missingBytes
        self.download = download
    }

    var availability: BrainAvailability { .ready }

    var status: BrainStatus { lock.withLock { current } }

    var canDownload: Bool { false }

    var folder: String { "brain" }

    var missingBytes: Int64 {
        get { lock.withLock { missing } }
        set { lock.withLock { missing = newValue } }
    }

    var onStatusChange: (@Sendable (BrainStatus) -> Void)? {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }

    /// How many requests it was given.
    var requests: Int { lock.withLock { asked } }

    /// What it was told to do, in order.
    var calls: [String] { lock.withLock { done } }

    func complete(_ messages: [ChatTurn]) async throws -> String {
        lock.withLock { asked += 1 }
        try await Task.sleep(nanoseconds: 60_000_000_000)
        return ""
    }

    /// How it rewrites the text with the instruction; nil: it can't.
    var rewrites: (@Sendable (String, String) -> String)? {
        get { lock.withLock { rewriting } }
        set { lock.withLock { rewriting = newValue } }
    }

    func rewrite(_ text: String, as instruction: String) async throws -> String {
        record("rewrite: \(instruction)")
        guard let rewrites else { throw BrainRewriteUnsupported() }
        return rewrites(text, instruction)
    }

    @discardableResult
    func startDownload() -> Task<Void, Never> {
        record("startDownload")
        guard let download else { return Task {} }
        change(to: .downloading(received: 0, total: missingBytes))
        return Task { await download(self) }
    }

    func cancelDownload() {
        record("cancelDownload")
    }

    func ensureReady() async throws {}

    func warmUp() {
        record("warmUp")
    }

    func shutdown() {
        record("shutdown")
    }

    /// Says its status changed, as LlamaBrain does.
    func change(to status: BrainStatus) {
        let handler: (@Sendable (BrainStatus) -> Void)? = lock.withLock {
            current = status
            return self.handler
        }

        handler?(status)
    }

    private func record(_ call: String) {
        lock.withLock { done.append(call) }
    }
}

/// What the host raised, in order.
final class HostLog: @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [AssistantStatus] = []
    private var activities: [String?] = []
    private var stoppedIds: [Int] = []
    private var previewTexts: [String?] = []
    private var languageChanges: [DictationLanguage] = []
    private var untypedChanges: [Bool] = []
    private var brainChanges: [BrainStatus] = []

    init(_ host: AssistantHost) {
        host.status.subscribe { [self] status in lock.withLock { statuses.append(status) } }
        host.activity.subscribe { [self] activity in lock.withLock { activities.append(activity.label) } }
        host.captureStopped.subscribe { [self] id in lock.withLock { stoppedIds.append(id) } }
        host.dictationPreview.subscribe { [self] text in lock.withLock { previewTexts.append(text) } }
        host.dictationLanguageChanged.subscribe { [self] language in
            lock.withLock { languageChanges.append(language) }
        }
        host.untypedTextChanged.subscribe { [self] has in lock.withLock { untypedChanges.append(has) } }
        host.brainChanged.subscribe { [self] status in lock.withLock { brainChanges.append(status) } }
    }

    var messages: [String] { lock.withLock { statuses.map { $0.message } } }

    var labels: [String?] { lock.withLock { activities } }

    var stopped: [Int] { lock.withLock { stoppedIds } }

    var previews: [String?] { lock.withLock { previewTexts } }

    /// The last preview cleared it.
    var previewCleared: Bool {
        lock.withLock {
            guard let last = previewTexts.last else { return false }
            return last == nil
        }
    }

    var languages: [DictationLanguage] { lock.withLock { languageChanges } }

    var untyped: [Bool] { lock.withLock { untypedChanges } }

    var brain: [BrainStatus] { lock.withLock { brainChanges } }
}

/// A host on fakes, in a temporary folder, with its events raised on a queue of their own.
final class HostRig {
    static let listening = "Say “Hey Jarvis” to give a command."

    let folder: TempFolder
    let paths: AppPaths
    let desktop = FakeDesktop()
    let microphone = FakeMicrophone()
    let speech = FakeSpeech()
    let models: FakeModels
    let brain: FakeBrain?
    let host: AssistantHost
    let log: HostLog
    let events = DispatchQueue(label: "VoiceAssistantAppTests.events")

    private let sounds = Locked<FakeCues?>(nil)
    private let copiedTexts = Locked<[String]>([])

    /// - Parameters:
    ///   - present: The model files already on this Mac.
    ///   - prepare: Runs before the host is made, with its folders.
    ///   - post: Where the host raises its events: `events` by default; the main thread for the app's UI. After
    ///     `prepare`, so `HostRig { paths in … }` gives `prepare`.
    init(
        settings: AppSettings = HostRig.settings(),
        present: Set<String> = [FakeModels.small, FakeModels.vad],
        brain: FakeBrain? = nil,
        board: Board? = nil,
        history: HistoryStore? = nil,
        persistMemory: Bool = true,
        prepare: (AppPaths) -> Void = { _ in },
        post: AssistantHost.Post? = nil
    ) {
        folder = TempFolder()
        paths = AppPaths(data: folder.path, logs: folder.file("logs"))
        prepare(paths)
        models = FakeModels(folder: paths.models, present: present)
        self.brain = brain
        let sounds = self.sounds
        let copied = copiedTexts
        let events = self.events
        let onEvents: AssistantHost.Post = { events.async(execute: $0) }
        let parts = HostParts(
            desktop: desktop, microphone: microphone, speech: speech, models: models, brain: brain,
            makeSounds: { enabled in
                let cues = FakeCues(enabled: enabled)
                sounds.value = cues
                return cues
            },
            copyText: { text in copied.update { $0.append(text) } },
            bundleIdentifier: { [desktop] processId in
                // The fake's windows have bundle identifiers for process names.
                desktop.front.flatMap { $0.processId == processId ? $0.processName : nil }
            })
        host = AssistantHost(
            settings: settings, paths: paths, parts: parts, board: board, history: history,
            persistMemory: persistMemory, post: post ?? onEvents)
        log = HostLog(host)
    }

    /// The defaults, with a fixed number of threads, English dictation heard with Whisper small.en (the voice
    /// commands' model), so no other model loads, and dictation typed at the end, so the live preview doesn't use up
    /// a model's replies.
    static func settings() -> AppSettings {
        var settings = AppSettings()
        settings.threads = 4
        settings.englishDictationModel = .whisper
        settings.liveTyping = false
        return settings
    }

    var cues: [Cue] { sounds.value?.played ?? [] }

    var copied: [String] { copiedTexts.value }

    /// The host is listening for the wake word.
    func startListening() async -> Bool {
        host.start()
        return await eventually { self.log.messages.contains(HostRig.listening) }
    }

    /// Waits for the queue to run everything before this, then for the events it raised.
    func settle() async throws {
        try await host.runOnQueue {}
        events.sync {}
    }

    func close() async {
        await host.shutdown()
        folder.remove()
    }
}

/// Audio the segmenter takes for speech: tones and silence at 16 kHz.
enum TestAudio {
    static func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * 16_000)) }

    /// A 440 Hz tone `level` loud at its peak.
    static func tone(_ seconds: Double, level: Float = 0.3) -> [Float] {
        (0..<Int(seconds * 16_000)).map { Float(sin(2 * Double.pi * 440 * Double($0) / 16_000)) * level }
    }

    /// The stretches of sound in `samples` (runs without 0.1 s of silence), in order: where each starts and ends,
    /// and its peak.
    static func sounds(in samples: [Float]) -> [(start: Int, end: Int, peak: Float)] {
        var found: [(start: Int, end: Int, peak: Float)] = []
        var quiet = 0
        for (i, sample) in samples.enumerated() {
            if sample == 0 {
                quiet += 1
                continue
            }

            if let last = found.last, i - last.end <= 1_600 {
                found[found.count - 1] = (last.start, i + 1, max(last.peak, abs(sample)))
            } else {
                found.append((i, i + 1, abs(sample)))
            }

            quiet = 0
        }

        return found
    }

    /// A quiet room, a phrase, and the pause that ends it.
    static func phrase(_ seconds: Double = 1) -> [Float] { silence(0.5) + tone(seconds) + silence(1) }

    /// A phrase while voice typing, which a longer pause ends (`dictationEndSilenceMs`).
    static func typedPhrase(_ seconds: Double) -> [Float] { silence(0.5) + tone(seconds) + silence(1.5) }
}

/// Waits until `condition` holds, checking every 20 ms, for `timeout` seconds at most. False if it never did.
func eventually(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() {
            return true
        }

        try? await Task.sleep(nanoseconds: 20_000_000)
    }

    return condition()
}
