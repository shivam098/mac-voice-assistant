import AppKit
import SwiftUI
import ThumbFreeCore
import ThumbFreeMac
import VoiceAssistantBoard
import VoiceAssistantCore
import VoiceAssistantMac
import XCTest
@testable import VoiceAssistantApp

/// The window's pages (see `Renderer`), to compare with the Windows app's: the window at each page, Home with and
/// without the permissions card, Settings with the AI brain downloading, ready and failed and with the microphone
/// choices changed, and "What you can say" with searches. Reduce motion is on, so the pages show without their fades.
extension UIRenderTests {
    @MainActor
    func testTheWindowAtHome() throws {
        try Self.withoutMotion {
            let rig = PageRig()
            defer { rig.folder.remove() }
            let board = try rig.board()
            try board.add(.reminders, "Call mom", due: rig.now.value.addingTimeInterval(25 * 60))
            try board.add(.reminders, "Book the dentist for Thursday morning", due: PageRig.date("2026-11-27 09:00"))
            rig.system.microphone = .notDetermined
            rig.system.accessibility = false
            rig.system.postEvents = false
            rig.system.listen = false
            let first = rig.home(board: board)
            first.showStatus(
                AssistantStatus(mode: .standby, kind: .info, message: "Ready. Press ⌃⇧Space to start listening."))
            Renderer.render(Self.window(rig, home: first), "window-1-home-permissions-needed")

            let other = PageRig()
            defer { other.folder.remove() }
            let full = try other.board()
            let now = other.now.value
            try full.add(.reminders, "Water the plants", due: nil)
            try full.add(.reminders, "Stretch", due: PageRig.date("2026-11-26 18:00"))
            try full.add(.reminders, "Call mom", due: now.addingTimeInterval(25 * 60))
            try full.add(.reminders, "Pay the rent", due: now.addingTimeInterval(-10 * 60))
            other.assistant.mode = .command
            other.assistant.hinglishDictation = true
            let home = other.home(board: full)
            for (minute, kind, message) in Self.session {
                other.now.update { $0 = PageRig.date("2026-11-26 16:0\(minute)") }
                home.showStatus(AssistantStatus(mode: .command, kind: kind, message: message))
            }

            Renderer.render(Self.window(other, home: home), "window-2-home")
            Renderer.render(
                HomeContent(model: home).frame(width: 950).background(Color(Theme.background)), "home-full-page")

            let ideas = Self.model(other, board: other.ideas(full))
            ideas.showBoard(.reminders)
            Renderer.render(Self.window(ideas), "window-3-idea-board-show-my-reminders")
        }
    }

    @MainActor
    func testTheSettingsPage() {
        Self.withoutMotion {
            let rig = PageRig()
            defer { rig.folder.remove() }
            rig.brain.status = .downloading(received: 1_073_741_824, total: 2_392_985_300)
            rig.brain.canDownload = false
            let downloading = rig.settings()
            let window = Self.model(rig, settings: downloading)
            window.show(.settings)
            Renderer.render(Self.window(window), "window-4-settings")
            Renderer.render(Self.settings(downloading), "settings-1-brain-downloading")

            rig.brain.status = .ready
            let ready = rig.settings()
            ready.fields[ready.index("soundFeedback")].text = "False"
            ready.save()
            Renderer.render(Self.settings(ready), "settings-2-brain-ready-saved")

            rig.brain.status = .failed("The download stopped: the network connection was lost. Download carries on.")
            rig.brain.canDownload = true
            rig.login.works = false
            var rightOption = AppSettings()
            rightOption.dictationKey = .rightOption
            let failed = rig.settings(rightOption, keys: KeyNames(dictation: "Right Option"))
            failed.setStartsAtLogin(true)
            failed.fields[failed.index("awakeSeconds")].text = "500"
            failed.save()
            Renderer.render(Self.settings(failed), "settings-3-brain-failed-not-saved-right-option")

            Renderer.render(Self.brainCards(rig), "settings-4-brain-card-states")
            Renderer.render(
                SettingsContent(model: ready).padding(24).frame(width: 670).background(Color(Theme.background)),
                "settings-5-narrowest-window")

            var microphone = AppSettings()
            microphone.listenWith = .builtIn
            microphone.headphonePress = .muteMicrophone
            Renderer.render(Self.settings(rig.settings(microphone)), "settings-6-built-in-microphone-press-mutes")

            // Settings › Speed with Fast mode, Right Shift to hold and the fast English model for commands.
            var fast = AppSettings()
            fast.speed = .fast
            fast.holdToTalkKey = .rightShift
            fast.commandRecognition = .fastEnglish
            Renderer.render(Self.settings(rig.settings(fast)), "settings-7-speed-fast")
        }
    }

    /// The real window as the compositor draws it, in Light and Dark appearance: the system's sidebar (Liquid Glass on
    /// macOS 26 and later), the cards and the native controls, at Home with Accessibility missing after macOS asked
    /// for it, on the board, in Settings and in What you can say. Only when the pictures are kept.
    @MainActor
    func testTheWindowInLightAndDarkAppearance() async throws {
        guard Renderer.folder != nil else { return }
        guard #available(macOS 14.4, *) else { throw XCTSkip("needs ScreenCaptureKit's own-window capture") }
        let reduceMotion = Motion.reduceMotion
        Motion.reduceMotion = { true }
        defer { Motion.reduceMotion = reduceMotion }
        let rig = PageRig()
        defer { rig.folder.remove() }
        let board = try rig.board()
        try board.add(.reminders, "Call mom", due: rig.now.value.addingTimeInterval(25 * 60))
        try board.add(.reminders, "Pay the rent", due: rig.now.value.addingTimeInterval(-10 * 60))
        try board.add(.ideas, "A voice game for kids")
        try board.add(.todo, "Book the dentist for Thursday morning")
        rig.system.accessibility = false
        rig.system.postEvents = false
        rig.system.listen = false
        let keys = KeyNames(dictation: "Right Option")
        let home = rig.home(board: board, keys: keys)
        home.allow(.accessibility)
        for (minute, kind, message) in Self.session {
            rig.now.update { $0 = PageRig.date("2026-11-26 16:0\(minute)") }
            home.showStatus(AssistantStatus(mode: .paused, kind: kind, message: message))
        }

        let clock = Locked(rig.now.value.addingTimeInterval(-26 * 3600))
        let history = HistoryStore(path: nil, keeps: true, clock: { clock.value })
        for (minutes, app, text) in Self.dictations {
            clock.update { $0 = $0.addingTimeInterval(TimeInterval(minutes * 60)) }
            history.add(text, app: app)
        }

        for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            for page in [AppPage.home, .ideas, .history, .settings, .help] {
                let model = WindowModel(
                    home: home, settings: rig.settings(keys: keys), help: HelpModel(keys: keys),
                    board: rig.ideas(board, keys: keys), history: HistoryModel(store: history, saveKeep: { _ in }))
                model.show(page)
                let window = MainWindow.makeWindow()
                window.appearance = NSAppearance(named: appearance)
                window.contentView = NSHostingView(rootView: MainWindowView(model: model))
                try await WindowCapture.save(window, "window-modern-\(page)-\(suffix)")
            }
        }
    }

    @MainActor
    func testWhatYouCanSay() {
        Self.withoutMotion {
            let rig = PageRig()
            defer { rig.folder.remove() }
            let window = Self.model(rig)
            window.show(.help)
            Renderer.render(Self.window(window), "window-5-what-you-can-say")
            for (index, search) in ["remind", "tab", "delete", "zzz"].enumerated() {
                window.help.filter = search
                Renderer.render(Self.window(window), "help-\(index + 1)-search-\(search)")
            }
        }
    }

    /// Dictations for History: minutes after the one before, the app, and the text.
    private static let dictations: [(Int, String, String)] = [
        (0, "Notes", "Things to do today:\n- Order groceries.\n- Go on a walk.\n- Call mom."),
        (95, "Mail", "Hey Tim,\n\nWould love to connect. Are you available on Friday at 4 PM?\n\nThanks,\nBen"),
        (1300, "Slack", "Sounds good, see you at 5"),
        (60, "Visual Studio Code", "Rename it to userName, then commit."),
    ]

    @MainActor
    func testTheLiveAvatarPage() {
        EmmaFaceLoader.shared.loadNow()
        Self.withoutMotion {
            let rig = PageRig()
            defer { rig.folder.remove() }
            let avatar = AvatarModel(
                paths: rig.paths,
                assistant: rig.assistant,
                secrets: MemoryAvatarSecretStore(),
                autoAnimate: false)
            let window = WindowModel(
                home: rig.home(board: nil),
                settings: rig.settings(),
                help: HelpModel(keys: KeyNames()),
                board: rig.emptyIdeas(),
                avatar: avatar)
            window.show(.avatar)
            var speakingFrame = AvatarExpressionFrame()
            speakingFrame.jawOpen = 0.24
            speakingFrame.mouthSmile = 0.35
            speakingFrame.browInnerUp = 0.14
            speakingFrame.headPitch = -0.02
            speakingFrame.headYaw = 0.04
            speakingFrame.gestureBeat = 0.56
            speakingFrame.gestureOpenPalm = 0.62
            speakingFrame.voiceEnergy = 0.38
            XCTAssertEqual(avatar.settings.engineStyle, .photorealisticFace, "Emma is the default face")
            avatar.setEngineStyle(.human3D)
            avatar.applyExpressionForPreview(speakingFrame, turnState: .speaking)
            Renderer.render(Self.window(window), "window-7-live-avatar-3d-human")

            avatar.applyExpressionForPreview(AvatarExpressionFrame(), turnState: .offline)
            avatar.setEngineStyle(.photorealisticFace)
            avatar.setVoiceProvider(.openAIRealtime)
            Renderer.render(Self.window(window), "window-8-live-avatar-photoreal-face")

            Renderer.render(
                AvatarCompanionView(model: avatar, onExpand: {}, onClose: {}).padding(12).background(Color(Theme.background)),
                "avatar-companion-panel")

            // Emma's mouth and eyes in a few states, on the floating companion's stage.
            for (name, frame) in Self.emmaStates {
                avatar.applyExpressionForPreview(frame, turnState: .speaking)
                Renderer.render(
                    AvatarStageCard(model: avatar, compact: true).frame(width: 248, height: 268),
                    "avatar-emma-\(name)")
            }

            // Emma saying "Hello, I'm Jarvis", one picture per viseme, as the text lip-sync drives her.
            // The 3D human follows the same visemes through its blendshapes.
            if Renderer.folder != nil {
                let frames = Self.lipSyncFrames("Hello, I'm Jarvis")
                for (index, (label, frame)) in frames.enumerated() {
                    avatar.applyExpressionForPreview(frame, turnState: .speaking)
                    Renderer.render(
                        AvatarStageCard(model: avatar, compact: true).frame(width: 248, height: 268),
                        String(format: "avatar-emma-lipsync-%02d-%@", index, label))
                }
                avatar.setEngineStyle(.human3D)
                for (label, frame) in frames where ["O", "PP", "I"].contains(label) {
                    avatar.applyExpressionForPreview(frame, turnState: .speaking)
                    Renderer.render(
                        AvatarStageCard(model: avatar, compact: true).frame(width: 248, height: 268),
                        "avatar-3d-lipsync-\(label)")
                }
                avatar.setEngineStyle(.photorealisticFace)
            }
        }
    }

    /// Expression frames at the middle of each viseme of `text`, spoken at an average pace with a voice that pauses
    /// at its punctuation, through `TextLipSync` as the app runs it (60 samples a second).
    private static func lipSyncFrames(_ text: String) -> [(String, AvatarExpressionFrame)] {
        let secondsPerUnit = 0.075
        let track = LipsyncEnglish.track(for: text)
        let lead = 0.1
        let length = lead + track.totalUnits * secondsPerUnit + 0.1
        let envelope = (0..<Int(length * 100)).map { frame -> Float in
            let units = (Double(frame) * 0.01 - lead) / secondsPerUnit
            guard units >= 0, units < track.totalUnits else { return 0 }
            let viseme = track.segments[track.index(at: units)].viseme
            return viseme == .sil ? 0 : viseme.isVowel ? 0.22 : 0.09
        }
        var sync = TextLipSync()
        sync.completeText(text)
        sync.appendAudio(ScheduledSpeechAudio(start: 0, end: length, envelope: envelope))
        sync.finishGeneration()

        let centres = track.segments.filter { $0.viseme != .sil }
            .map { ($0.viseme.code, lead + ($0.start + $0.duration / 2) * secondsPerUnit) }
        var frames: [(String, AvatarExpressionFrame)] = []
        var next = 0
        var time = 0.0
        while next < centres.count, time < length {
            let sample = sync.sample(at: time)
            if time + 0.5 / 60 >= centres[next].1, let sample {
                let quiet = VisemeProsodyAnalyzer.VisemeSample(
                    jawOpen: 0, mouthWide: 0, mouthFunnel: 0, mouthPucker: 0, lipPress: 0, browLift: 0.1,
                    beatImpulse: 0, energy: sample.loudness * 0.6)
                let mouth = VisemeArticulation.blend(sample, with: quiet)
                var frame = AvatarExpressionFrame()
                frame.jawOpen = mouth.jawOpen
                frame.mouthWide = mouth.mouthWide
                frame.mouthFunnel = mouth.mouthFunnel
                frame.mouthPucker = mouth.mouthPucker
                frame.lipPress = mouth.lipPress
                frame.mouthSmile = 0.2
                frame.voiceEnergy = mouth.energy
                frame.visemes = sample.top(4)
                frame.visemeConfidence = sample.confidence
                frames.append((centres[next].0, frame))
                next += 1
            }
            time += 1.0 / 60
        }
        return frames
    }

    /// Expression frames for Emma's renders: an open vowel, rounded lips, a sibilant, closed lips and a blink.
    private static var emmaStates: [(String, AvatarExpressionFrame)] {
        var open = AvatarExpressionFrame()
        open.jawOpen = 0.7
        open.voiceEnergy = 0.6
        var round = AvatarExpressionFrame()
        round.jawOpen = 0.35
        round.mouthFunnel = 0.8
        round.mouthPucker = 0.6
        var spread = AvatarExpressionFrame()
        spread.jawOpen = 0.08
        spread.mouthWide = 0.8
        var closed = AvatarExpressionFrame()
        closed.jawOpen = 0.1
        closed.lipPress = 0.7
        var blink = AvatarExpressionFrame()
        blink.eyeBlinkLeft = 1
        blink.eyeBlinkRight = 1
        return [("aa", open), ("o", round), ("ss", spread), ("pp", closed), ("blink", blink)]
    }

    /// A session's messages: minute, kind and text.
    private static let session: [(Int, StatusKind, String)] = [
        (1, .info, "Ready. Press ⌃⇧Space to start listening."),
        (2, .success, "Opened Google Chrome."),
        (3, .success, "Opened YouTube in a new tab."),
        (4, .warning, "Sorry, I didn't catch that."),
        (
            5, .error,
            "The microphone isn't working. Check System Settings › Privacy & Security › Microphone, then try again."
        ),
        (6, .success, "Added to your ideas: a voice game for kids."),
    ]

    /// Runs `body` with Reduce motion on.
    @MainActor
    static func withoutMotion(_ body: () throws -> Void) rethrows {
        let reduceMotion = Motion.reduceMotion
        defer { Motion.reduceMotion = reduceMotion }
        Motion.reduceMotion = { true }
        try body()
    }

    @MainActor
    private static func model(
        _ rig: PageRig, home: HomeModel? = nil, settings: SettingsModel? = nil, keys: KeyNames = KeyNames(),
        board: BoardModel? = nil
    ) -> WindowModel {
        WindowModel(
            home: home ?? rig.home(board: nil, keys: keys), settings: settings ?? rig.settings(keys: keys),
            help: HelpModel(keys: keys), board: board ?? rig.emptyIdeas())
    }

    /// The window's contents at its size when it opens.
    @MainActor
    static func window(_ model: WindowModel) -> some View {
        MainWindowView(model: model).frame(width: MainWindow.size.width, height: MainWindow.size.height)
    }

    @MainActor
    private static func window(_ rig: PageRig, home: HomeModel) -> some View {
        window(model(rig, home: home))
    }

    /// The whole Settings page, without its scroll, at its widest (760 and the page's margins).
    @MainActor
    private static func settings(_ model: SettingsModel) -> some View {
        SettingsContent(model: model).padding(24).frame(width: 808).background(Color(Theme.background))
    }

    /// The AI brain's card in each state.
    @MainActor
    private static func brainCards(_ rig: PageRig) -> some View {
        var cards: [(String, BrainCard)] = []
        rig.brain.canDownload = true
        rig.brain.status = .notInstalled
        cards.append(("Not downloaded", BrainCard.describe(rig.brain)))
        rig.brain.canDownload = false
        let states: [(String, BrainStatus)] = [
            ("Downloading", .downloading(received: 361_758_720, total: 2_392_985_300)),
            ("Installed", .installed), ("Loading", .starting), ("Ready", .ready), ("Unloaded", .unloaded),
            ("Failed", .failed("llama-server stopped (exit 6). Open logs folder for details.")),
            ("Failed, no reason", .failed("")),
            ("Unavailable", .unavailable("The AI brain needs a Mac with Apple silicon and 8 GB of memory.")),
        ]
        for (name, status) in states {
            rig.brain.status = status
            cards.append((name, BrainCard.describe(rig.brain)))
        }

        rig.brain.missingBytes = 0
        rig.brain.status = .notInstalled
        cards.append(("Files not where settings.json says", BrainCard.describe(rig.brain)))
        cards.append(("Switched off", BrainCard.describe(nil)))
        let shown = cards
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(shown.indices, id: \.self) { (index: Int) in
                VStack(alignment: .leading, spacing: 0) {
                    Theme.label(shown[index].0, size: 11, colour: Theme.muted).padding(.bottom, 6)
                    BrainCardView(card: shown[index].1, download: {}, stop: {}, openFolder: {})
                }
                .themeCard()
            }
        }
        .padding(24)
        .frame(width: 808)
        .background(Color(Theme.background))
    }
}
