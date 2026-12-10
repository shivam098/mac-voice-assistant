import AppKit
import SwiftUI
import ThumbFreeMac
import VoiceAssistantCore
import VoiceAssistantMac
import XCTest
@testable import VoiceAssistantApp

/// Settings (windows-voice-assistant SettingsPage.cs): Windows' fields with the Mac's dictation key, saving only what
/// was edited into settings.json as it is now, "Start when I log in" at once, and the AI brain's card.
final class SettingsPageTests: XCTestCase {
    @MainActor
    func testTheFieldsAreWindowsInItsOrderWithTheMacsDictationKey() {
        let rig = PageRig()
        defer { rig.folder.remove() }
        var launch = AppSettings()
        launch.dictationKey = .rightOption
        launch.insertMethod = "type"
        launch.awakeSeconds = 45
        launch.replacements = SettingsPairs(
            [(key: "git hub", value: "GitHub"), (key: "sign off", value: "Thanks,\nShivam \\o/")], ignoringCase: true)
        let model = rig.settings(launch, keys: KeyNames(dictation: "Right Option"))
        XCTAssertEqual(
            model.fields.map(\.id),
            [
                "listenOnStartup", "soundFeedback", "wakeAndClickEffects", "learnFromUsage", "pushToTalk", "dictationKey",
                "englishDictationModel", "maxDictationSeconds", "liveTyping", "livePreview", "removeFillerWords",
                "spokenPunctuation", "smartFormatting",
                "casualChatStyle", "insertMethod", "dictationEndSilenceMs", "dictationVocabulary", "profession",
                "replacements", "snippets", "wakeWordEnabled", "awakeSeconds", "hotkey", "pasteLastHotkey",
                "quickCaptureHotkey", "dictationLanguageHotkey", "brainEnabled", "brainModel", "brainKeepLoadedMinutes",
                "weeklyReviewReminder", "weeklyReviewTime", "listenWith", "headphonePress", "speed", "holdToTalkKey",
                "commandRecognition",
            ])
        let field = { (key: String) in model.fields[model.index(key)] }
        XCTAssertEqual(field("pushToTalk").label, "Tap Right Option to dictate into any app (tap again to finish)")
        XCTAssertEqual(field("pushToTalk").text, "True")
        XCTAssertEqual(field("dictationKey").input, .choice(["Fn (🌐)", "Right Option"]))
        XCTAssertEqual(field("dictationKey").text, "Right Option")
        XCTAssertEqual(
            field("englishDictationModel").input, .choice(["Standard", "Accurate", "Live", "Whisper small.en"]))
        XCTAssertEqual(field("englishDictationModel").text, "Standard")
        XCTAssertEqual(
            field("englishDictationModel").hint,
            "Standard is NVIDIA Parakeet 110M (a 136 MB download); Accurate is Parakeet 0.6B (661 MB; slower, and "
                + "needs 6 GB+ of memory); Live is Kroko (79 MB), which hears words as you say them; Whisper small.en "
                + "is what voice commands use. A model downloads once, in the background, and dictation uses Whisper "
                + "small.en until it's ready.")
        XCTAssertEqual(field("liveTyping").text, "True")
        XCTAssertEqual(field("insertMethod").text, "Type", "chosen case aside, as Windows' combo box")
        XCTAssertEqual(field("awakeSeconds").text, "45")
        XCTAssertEqual(field("hotkey").text, "Ctrl+Shift+Space", "as settings.json writes it")
        XCTAssertEqual(field("quickCaptureHotkey").text, "Ctrl+Shift+N")
        XCTAssertEqual(field("quickCaptureHotkey").label, "Quick capture hotkey (opens Quick Entry)")
        XCTAssertEqual(field("replacements").text, "git hub = GitHub\nsign off = Thanks,\\nShivam \\\\o/")
        XCTAssertFalse(model.fields.contains { $0.isChanged })

        XCTAssertEqual(
            field("dictationLanguageHotkey").hint,
            "Written as in settings.json: Ctrl+Shift+Space is ⌃⇧Space; Alt is ⌥ Option and Win is ⌘ Command. Windows' "
                + "defaults, as in a settings.json copied from Windows (Ctrl+Alt+Space, Alt+Shift+Z, Alt+Shift+H), "
                + "mean the Mac's: ⌃⇧Space, ⌃⇧Z and ⌃⇧H.")
        var fromWindows = AppSettings()
        fromWindows.hotkey = "Ctrl+Alt+Space"
        fromWindows.pasteLastHotkey = "Alt+Shift+Z"
        fromWindows.dictationLanguageHotkey = "Alt+Shift+H"
        let registered = [
            fromWindows.macHotkey, fromWindows.macPasteLastHotkey, fromWindows.macDictationLanguageHotkey,
        ]
        XCTAssertEqual(registered.map { AppSettings.hotkeyLabel($0) }, ["⌃⇧Space", "⌃⇧Z", "⌃⇧H"], "as the hint says")
    }

    @MainActor
    func testTheEnglishDictationModelSavesItsName() {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let model = rig.settings()
        model.fields[model.index("englishDictationModel")].text = "Whisper small.en"
        XCTAssertTrue(model.save())
        XCTAssertEqual(AppSettings.loadOrCreate(from: rig.paths.settingsFile).englishDictationModel, .whisper)
        XCTAssertTrue(TestFiles.text(rig.paths.settingsFile).contains(#""englishDictationModel": "Whisper""#))

        var live = AppSettings()
        live.englishDictationModel = .live
        XCTAssertEqual(rig.settings(live).fields.first { $0.id == "englishDictationModel" }?.text, "Live")

        model.fields[model.index("brainModel")].text = "Large"
        XCTAssertTrue(model.save())
        XCTAssertEqual(AppSettings.loadOrCreate(from: rig.paths.settingsFile).brainModel, .large)
    }

    /// Settings › Microphone: which microphone Jarvis listens with, and what the headphones' press does.
    @MainActor
    func testTheMicrophoneChoicesSaveTheirNames() {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let model = rig.settings()
        let field = { (key: String) in model.fields[model.index(key)] }
        XCTAssertEqual(
            field("listenWith").input,
            .choice(["Headphones or the Mac's selected input", "This Mac's built-in microphone"]))
        XCTAssertEqual(field("listenWith").text, "Headphones or the Mac's selected input")
        XCTAssertEqual(field("headphonePress").label, "Crown/stem press with headphones")
        XCTAssertEqual(field("headphonePress").input, .choice(["Play/pause music", "Mute Jarvis's microphone"]))
        XCTAssertEqual(field("headphonePress").text, "Play/pause music")

        model.fields[model.index("listenWith")].text = "This Mac's built-in microphone"
        model.fields[model.index("headphonePress")].text = "Mute Jarvis's microphone"
        XCTAssertTrue(model.save())
        let saved = AppSettings.loadOrCreate(from: rig.paths.settingsFile)
        XCTAssertEqual(saved.listenWith, .builtIn)
        XCTAssertEqual(saved.headphonePress, .muteMicrophone)
        XCTAssertTrue(
            TestFiles.text(rig.paths.settingsFile).contains(
                ",\n  \"headphonePress\": \"MuteMicrophone\",\n  \"listenWith\": \"BuiltIn\",\n  \"speed\""),
            "the microphone's keys, then Speed's")

        let again = rig.settings(saved)
        XCTAssertEqual(again.fields[again.index("listenWith")].text, "This Mac's built-in microphone")
        XCTAssertEqual(again.fields[again.index("headphonePress")].text, "Mute Jarvis's microphone")
    }

    @MainActor
    func testTheSpeedCardsChoicesSaveTheirNames() {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let model = rig.settings()
        let field = { (key: String) in model.fields[model.index(key)] }
        XCTAssertEqual(field("speed").input, .choice(["Accurate", "Fast"]))
        XCTAssertEqual(field("speed").text, "Accurate")
        XCTAssertEqual(
            field("holdToTalkKey").input, .choice(["Right Command", "Right Shift", "Right Control", "Off"]))
        XCTAssertEqual(field("holdToTalkKey").text, "Right Command")
        XCTAssertEqual(field("commandRecognition").input, .choice(["Whisper", "Fast English model"]))
        XCTAssertEqual(field("commandRecognition").text, "Whisper")

        model.fields[model.index("speed")].text = "Fast"
        model.fields[model.index("holdToTalkKey")].text = "Off"
        model.fields[model.index("commandRecognition")].text = "Fast English model"
        XCTAssertTrue(model.save())
        let saved = AppSettings.loadOrCreate(from: rig.paths.settingsFile)
        XCTAssertEqual(saved.speed, .fast)
        XCTAssertEqual(saved.holdToTalkKey, .off)
        XCTAssertEqual(saved.commandRecognition, .fastEnglish)
    }

    @MainActor
    func testSavingChangesOnlyTheFieldsEditedHereSoHandEditsSurvive() {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let model = rig.settings()
        // Edited by hand since the app started.
        TestFiles.write(
            rig.paths.settingsFile,
            """
            {
              // Faster commands.
              "awakeSeconds": 45,
              "threads": 3,
              "commandPrefix": "jarvis",
              "soundFeedback": true,
            }
            """)

        rig.now.update { $0 = PageRig.date("2026-11-26 17:05") }
        model.fields[model.index("soundFeedback")].text = "False"
        model.fields[model.index("wakeAndClickEffects")].text = "False"
        model.fields[model.index("pasteLastHotkey")].text = "  Ctrl+Alt+V "
        model.fields[model.index("quickCaptureHotkey")].text = "Ctrl+Alt+N"
        XCTAssertTrue(model.save())
        XCTAssertEqual(model.message, "Saved at 17:05. Restart to apply dictation and hotkey changes.")
        XCTAssertEqual(model.messageColour, Theme.muted)
        let saved = AppSettings.loadOrCreate(from: rig.paths.settingsFile)
        XCTAssertFalse(saved.soundFeedback)
        XCTAssertFalse(saved.wakeAndClickEffects)
        XCTAssertEqual(saved.pasteLastHotkey, "Ctrl+Alt+V")
        XCTAssertEqual(saved.quickCaptureHotkey, "Ctrl+Alt+N")
        XCTAssertEqual(AppUI.keyNames(saved).hotkeys.quickCapture, "⌃⌥N", "as the menu and Help show it")
        XCTAssertEqual(saved.awakeSeconds, 45, "the page showed 30, but the file's 45 wasn't edited here")
        XCTAssertEqual(saved.threads, 3)
        XCTAssertEqual(saved.commandPrefix, "jarvis", "a setting the page doesn't have")
        XCTAssertFalse(TestFiles.text(rig.paths.settingsFile).contains("Faster"), "comments go, as the page says")
        XCTAssertFalse(model.fields.contains { $0.isChanged })

        XCTAssertTrue(model.save())
        XCTAssertEqual(model.message, "Nothing to save.")
    }

    @MainActor
    func testAValueThatIsntRightIsntSavedAndTheLineSaysWhy() {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let model = rig.settings()
        TestFiles.write(rig.paths.settingsFile, "{ \"awakeSeconds\": 45 }")
        let file = TestFiles.text(rig.paths.settingsFile)

        model.fields[model.index("awakeSeconds")].text = "500"
        XCTAssertFalse(model.save())
        XCTAssertEqual(
            model.message,
            "Not saved: “Keep listening for commands after “Hey Jarvis” (seconds)” must be a number from 2 to 120.")
        XCTAssertEqual(model.messageColour, Theme.danger)
        model.fields[model.index("awakeSeconds")].text = "thirty"
        XCTAssertFalse(model.save())

        model.fields[model.index("awakeSeconds")].text = " 30 "
        XCTAssertFalse(model.fields[model.index("awakeSeconds")].isChanged, "trimmed, it's what was there")
        model.fields[model.index("replacements")].text = "git hub = GitHub\n= nothing heard"
        XCTAssertFalse(model.save())
        XCTAssertEqual(
            model.message,
            "Not saved: “= nothing heard” in “Personal dictionary (heard = typed, one per line)” needs the form: "
                + "heard = typed.")
        XCTAssertEqual(TestFiles.text(rig.paths.settingsFile), file, "nothing is written while a value is wrong")

        TestFiles.write(rig.paths.settingsFile, "{\n  \"awakeSeconds\": ,\n}")
        model.fields[model.index("replacements")].text = "git hub = GitHub"
        model.fields[model.index("livePreview")].text = "False"
        XCTAssertFalse(model.save())
        XCTAssertEqual(
            model.message,
            "Not saved: settings.json has an error near line 2. Fix it with Open settings file, or delete the file to "
                + "start over.")
        XCTAssertEqual(
            TestFiles.text(rig.paths.settingsFile), "{\n  \"awakeSeconds\": ,\n}",
            "a file with a mistake is never replaced")
    }

    @MainActor
    func testListsAndPairsAreSavedOneALine() {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let model = rig.settings()
        model.fields[model.index("dictationVocabulary")].text = "  GitHub Copilot \n\n Kubernetes\r\n"
        model.fields[model.index("replacements")].text =
            "git hub = GitHub\nGit Hub = GitHub!\nsign off = Thanks,\\nShivam \\\\o/ \\t\n\n"
        model.fields[model.index("snippets")].text = " "
        XCTAssertTrue(model.save())

        let saved = AppSettings.loadOrCreate(from: rig.paths.settingsFile)
        XCTAssertEqual(saved.dictationVocabulary, ["GitHub Copilot", "Kubernetes"])
        XCTAssertEqual(
            saved.replacements.pairs.map { $0.key }, ["git hub", "sign off"],
            "a key given twice keeps its first place, case aside")
        XCTAssertEqual(saved.replacements["git hub"], "GitHub!", "and takes its last value")
        XCTAssertEqual(saved.replacements["sign off"], "Thanks,\nShivam \\o/ \\t")
        XCTAssertTrue(saved.snippets.isEmpty)
        XCTAssertEqual(
            model.fields[model.index("replacements")].saved,
            "git hub = GitHub\nGit Hub = GitHub!\nsign off = Thanks,\\nShivam \\\\o/ \\t")

        XCTAssertEqual(SettingsModel.escape("a\\b\r\nc\nd"), "a\\\\b\\nc\\nd")
        XCTAssertEqual(SettingsModel.unescape("a\\\\b\\nc\\td\\"), "a\\b\nc\\td\\")
    }

    /// "What do you do?": saving a role adds its field's names and terms to the word list after the words there (an
    /// edit made at the same time included), case aside and nothing removed, and the box shows the list as saved.
    @MainActor
    func testChoosingWhatYouDoAddsYourFieldsWordsToTheWordList() {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let model = rig.settings()
        XCTAssertEqual(model.fields[model.index("profession")].text, "Not set")
        XCTAssertEqual(model.fields[model.index("profession")].input, .choice(SettingsModel.professions))

        model.fields[model.index("dictationVocabulary")].text = "github\nvibe coding"
        model.fields[model.index("profession")].text = "Developer"
        XCTAssertTrue(model.save())
        let saved = AppSettings.loadOrCreate(from: rig.paths.settingsFile)
        let developer = [
            "pull request", "Kubernetes", "Docker", "API", "JSON", "TypeScript", "JavaScript", "Python", "PostgreSQL",
            "VS Code",
        ]
        XCTAssertEqual(saved.profession, "Developer")
        XCTAssertEqual(saved.dictationVocabulary, ["github", "vibe coding", "GitHub Copilot"] + developer)
        XCTAssertEqual(
            model.fields[model.index("dictationVocabulary")].text, saved.dictationVocabulary.joined(separator: "\n"))
        XCTAssertFalse(model.fields[model.index("dictationVocabulary")].isChanged)

        model.fields[model.index("profession")].text = "Not set"
        XCTAssertTrue(model.save())
        let unset = AppSettings.loadOrCreate(from: rig.paths.settingsFile)
        XCTAssertNil(unset.profession)
        XCTAssertEqual(unset.dictationVocabulary, saved.dictationVocabulary, "nothing removed")
    }

    /// A word added elsewhere (a correction's Add) shows in the box and counts as saved, so saving an edit of the box
    /// keeps it.
    @MainActor
    func testAWordAddedElsewhereStaysInTheWordListWhenTheBoxIsSaved() {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let model = rig.settings()
        let words = model.index("dictationVocabulary")
        model.fields[words].text = "GitHub Copilot\nvibe coding\nJarvis"
        model.addedToWordList("Kubernetes")
        model.addedToWordList("kubernetes")
        XCTAssertEqual(model.fields[words].text, "GitHub Copilot\nvibe coding\nJarvis\nKubernetes")
        XCTAssertEqual(
            model.fields[words].saved, "GitHub Copilot\nvibe coding\niterate\npull request\ncommit\nKubernetes")

        XCTAssertTrue(model.save())
        XCTAssertEqual(
            AppSettings.loadOrCreate(from: rig.paths.settingsFile).dictationVocabulary,
            ["GitHub Copilot", "vibe coding", "Jarvis", "Kubernetes"])
    }

    @MainActor
    func testSaveAndRestartRestartsOnceItsSaved() {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let model = rig.settings()
        model.saveAndRestart()
        XCTAssertEqual(rig.restarts, 1, "nothing to save counts as saved, as on Windows")

        TestFiles.write(rig.paths.settingsFile, "{ oops")
        model.fields[model.index("livePreview")].text = "False"
        model.saveAndRestart()
        XCTAssertEqual(rig.restarts, 1)
        XCTAssertEqual(model.messageColour, Theme.danger)

        TestFiles.write(rig.paths.settingsFile, "{}")
        model.saveAndRestart()
        XCTAssertEqual(rig.restarts, 2)
        XCTAssertFalse(AppSettings.loadOrCreate(from: rig.paths.settingsFile).livePreview)
    }

    @MainActor
    func testStartWhenILogInAppliesAtOnceAndSaysWhenMacOSDidntChangeIt() {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let model = rig.settings()
        XCTAssertFalse(model.startsAtLogin)
        model.setStartsAtLogin(true)
        XCTAssertEqual(rig.login.asked, [true])
        XCTAssertTrue(model.startsAtLogin)
        XCTAssertNil(model.loginProblem)
        XCTAssertFalse(TestFiles.exists(rig.paths.settingsFile), "a login item, not a setting")

        rig.login.works = false
        model.setStartsAtLogin(false)
        XCTAssertTrue(model.startsAtLogin, "the box shows what macOS says")
        XCTAssertEqual(
            model.loginProblem, "Still on: remove Voice Assistant in System Settings › General › Login Items.")
        rig.login.enabled = false
        model.refresh()
        XCTAssertFalse(model.startsAtLogin)
        XCTAssertNil(model.loginProblem, "switched off in System Settings")

        model.setStartsAtLogin(true)
        XCTAssertEqual(
            model.loginProblem,
            "Not on yet: allow Voice Assistant in System Settings › General › Login Items, or move it to your "
                + "Applications folder and try again.")
        model.refresh()
        XCTAssertNotNil(model.loginProblem, "still not on")
    }

    @MainActor
    func testTheBrainCardShowsTheBrainsStateWithItsButtons() {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let model = rig.settings()
        let folder = rig.brain.folder
        XCTAssertEqual(
            model.brainCard,
            BrainCard(
                text: "Not downloaded yet: 2.2 GB, one time. It stays on this Mac (\(folder)).", showsDownload: true,
                showsFolder: true))

        rig.brain.status = .downloading(received: 536_870_912, total: 2_392_985_300)
        rig.brain.canDownload = false
        model.brainChanged()
        XCTAssertEqual(
            model.brainCard,
            BrainCard(
                text: "Downloading… 512 MB of 2.2 GB (22%). You can keep using the app.", showsStop: true,
                showsFolder: true))

        let states: [(BrainStatus, String, Bool)] = [
            (.installed, "Ready. Qwen3 4B loads when you next ask for something.", false),
            (.unloaded, "Ready. Qwen3 4B loads when you next ask for something.", false),
            (.starting, "Loading Qwen3 4B…", false),
            (.ready, "Ready: Qwen3 4B, running on this Mac.", false),
            (.failed("The download stopped: the network connection was lost."),
             "The download stopped: the network connection was lost.", true),
            (.failed(""), "It couldn't start. Open logs folder for details; it tries again when you next ask.", false),
        ]
        for (status, text, isError) in states {
            rig.brain.status = status
            model.brainChanged()
            XCTAssertEqual(model.brainCard, BrainCard(text: text, isError: isError, showsFolder: true), text)
        }

        rig.brain.status = .unavailable("The AI brain needs a Mac with Apple silicon.")
        model.brainChanged()
        XCTAssertEqual(
            model.brainCard, BrainCard(text: "The AI brain needs a Mac with Apple silicon."),
            "nothing is downloaded on this Mac: no folder to open")

        rig.brain.status = .notInstalled
        rig.brain.missingBytes = 0
        model.refresh()
        XCTAssertEqual(
            model.brainCard.text, "Its files aren't where settings.json says (brainServerPath / brainModelPath).")
        XCTAssertEqual(
            rig.settings(brainOn: false).brainCard, BrainCard(text: "Off. Switch it on and restart to use it."),
            "switched off: no buttons")
    }

    @MainActor
    func testTheTextAreasKeepWhatIsTypedAsItIsTyped() throws {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let model = rig.settings()
        let index = model.index("snippets")
        let hosted = Hosted(SettingsContent(model: model), size: CGSize(width: 808, height: 3_000))
        defer { hosted.close() }
        let boxes = hosted.views(NSTextView.self).filter { !$0.isFieldEditor }
        XCTAssertEqual(
            Set(boxes.map { $0.accessibilityLabel() ?? "" }),
            [
                "Words I use often (one per line)", "Personal dictionary (heard = typed, one per line)",
                model.fields[index].label,
            ],
            "each named for VoiceOver")
        let box = try XCTUnwrap(boxes.first { $0.accessibilityLabel() == model.fields[index].label })
        for box in boxes {
            XCTAssertFalse(box.isAutomaticQuoteSubstitutionEnabled, "System Settings › Keyboard may have them on")
            XCTAssertFalse(box.isAutomaticDashSubstitutionEnabled)
            XCTAssertFalse(box.isAutomaticTextReplacementEnabled)
            XCTAssertFalse(box.isAutomaticSpellingCorrectionEnabled)
            XCTAssertFalse(box.isRichText)
        }

        let typed = "sign off = \"Thanks\" -- Shivam's"
        for character in typed {
            box.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
        }

        XCTAssertEqual(model.fields[index].text, typed)
        XCTAssertTrue(model.save())
        XCTAssertEqual(
            AppSettings.loadOrCreate(from: rig.paths.settingsFile).snippets["sign off"], "\"Thanks\" -- Shivam's")

        model.fields[index].text = "a = b"
        PageRig.waitForMain { box.string == "a = b" }
        XCTAssertEqual(box.string, "a = b", "the box shows the field")
    }

    @MainActor
    func testTheButtonsOpenTheFilesAndFoldersAndAskTheApp() {
        let rig = PageRig()
        defer { rig.folder.remove() }
        var launch = AppSettings()
        launch.awakeSeconds = 40
        let model = rig.settings(launch)
        model.openSettingsFile()
        XCTAssertEqual(rig.opener.opened, ["TextEdit " + rig.paths.settingsFile])
        XCTAssertEqual(
            model.message,
            "settings.json is open in TextEdit. Before typing quotes there, turn off Edit › Substitutions › Smart "
                + "Quotes: the file needs straight ones.")
        XCTAssertEqual(
            AppSettings.loadOrCreate(from: rig.paths.settingsFile).awakeSeconds, 40,
            "written first, from the settings read at launch")
        TestFiles.write(rig.paths.settingsFile, "{ \"awakeSeconds\": 50 }")
        model.openSettingsFile()
        XCTAssertEqual(AppSettings.loadOrCreate(from: rig.paths.settingsFile).awakeSeconds, 50, "a file is kept")

        model.openLogsFolder()
        model.openBrainFolder()
        model.openSoundSettings()
        XCTAssertEqual(
            Array(rig.opener.opened.suffix(3)),
            [rig.paths.logs, rig.brain.folder, "x-apple.systempreferences:com.apple.preference.sound?input"])
        for folder in [rig.paths.logs, rig.brain.folder] {
            var isFolder: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), folder)
            XCTAssertTrue(isFolder.boolValue, "made first: \(folder)")
        }

        model.downloadBrain()
        model.stopBrainDownload()
        model.forgetLearned()
        XCTAssertEqual(rig.brain.calls, ["download", "stop download"])
        XCTAssertEqual(rig.assistant.calls, ["forget learned"])
    }
}
