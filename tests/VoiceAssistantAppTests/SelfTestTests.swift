import Foundation
import VoiceAssistantBoard
import VoiceAssistantCore
import XCTest
@testable import VoiceAssistantApp

/// The scripted self-test (windows-voice-assistant `SelfTest`) on a fake desktop: what it records, and what it never
/// records.
final class SelfTestTests: XCTestCase {
    func testAScriptRunsThroughTheControllerAndRecordsOnlyChecksAndKinds() async throws {
        let output = try await run(
            """
            # Comments and blank lines are skipped.

            listen
            say: hey jarvis
            fg
            expecttitle: notes
            expectfocus: MESSAGE
            ptt: hello world
            read
            expect: Hello
            expectvalue: Hello world.
            expectboard: Todo Draft a reply
            clipboard
            insert Type
            typing 50 10
            """)

        XCTAssertFalse(output.contains("Comments"))
        XCTAssertTrue(output.contains("> listen\n   [Standby] Info: Say “…” to give a command.\n"))
        XCTAssertTrue(output.contains("> say: hey jarvis\n   [Command] Info: Yes? Say a command.\n"))
        XCTAssertTrue(output.contains("> fg\n   foreground: com.apple.TextEdit\n"))
        XCTAssertTrue(output.contains("   PASS: foreground title contains the expected phrase\n"))
        XCTAssertTrue(output.contains("   PASS: focused control has the expected name\n"))
        XCTAssertTrue(output.contains("> ptt: hello world\n   [Command] Success: Typed.\n"))
        XCTAssertTrue(output.contains("   focused: AXTextArea len=12 hash=\(SelfTest.hash("Hello world."))\n"))
        XCTAssertTrue(output.contains("   PASS: focused text contains the expected phrase (field len=12)\n"))
        XCTAssertTrue(
            output.contains("   PASS: focused text equals the expected text (field len=12, expected len=12)\n"))
        XCTAssertTrue(output.contains("   FAIL: board does not have the expected note (notes=0)\n"))
        XCTAssertTrue(output.contains("   clipboard fingerprint: formats=[(empty)] textHash=E3B0C44298FC len=0\n"))
        XCTAssertTrue(output.hasSuffix("> typing 50 10\n"))
        XCTAssertEqual(insertMethod.value, "Type")

        // The window's title stays out of it.
        XCTAssertFalse(output.contains("Notes.txt"))
    }

    func testStopOnFailStopsAtTheFirstFailedCheck() async throws {
        let output = try await run(
            """
            stoponfail
            expecttitle: Nav Lab
            say: hey jarvis
            listen
            """)

        XCTAssertTrue(
            output.hasSuffix(
                "> expecttitle: Nav Lab\n   FAIL: foreground title does not contain the expected phrase\n"
                    + "> say: hey jarvis\n!! stopped after a failed check\n"))
    }

    func testANumberThatIsntOneEndsTheScriptAsWindowsSays() async throws {
        let output = try await run("wait soon\nlisten\n")

        XCTAssertTrue(
            output.hasSuffix("> wait soon\n!! FormatException: The input string 'soon' was not in a correct format.\n"))
    }

    /// `braindownload` is ok once the AI brain's files are all here, even when its model then can't start: that isn't
    /// a failed download (C#'s `BrainError` is the download's alone). A download that stops with files missing fails.
    func testABrainDownloadIsOkOnceItsFilesAreHereEvenIfTheModelCantStart() async throws {
        let startFails = FakeBrain(missingBytes: 100) { brain in
            brain.missingBytes = 0
            brain.change(to: .installed)
            brain.change(to: .starting)
            brain.change(to: .failed("It couldn't start: llama-server stopped. It tries again when you next ask."))
        }

        let downloadStops = FakeBrain(missingBytes: 100) { brain in
            brain.missingBytes = 40
            brain.change(to: .failed("The download stopped. Check the internet connection and try again."))
        }

        let started = try await run("braindownload\n", brain: startFails)
        let stopped = try await run("braindownload\n", brain: downloadStops)

        XCTAssertTrue(started.contains("> braindownload\n"))
        XCTAssertTrue(started.contains("   brain download: ok\n"))
        XCTAssertTrue(stopped.contains("   brain download: failed\n"))
    }

    /// Without Accessibility the desktop can neither read nor type: the run says so and runs nothing.
    func testWithoutAccessibilityNothingRuns() async throws {
        let output = try await run("listen\nsay: hey jarvis\n", missingPermissions: ["accessibility", "postEvents"])

        XCTAssertEqual(
            output,
            "!! missing permissions: accessibility, postEvents. Allow the app, or the terminal that starts it, in "
                + "System Settings › Privacy & Security › Accessibility. Nothing was run.\n")
    }

    /// Each line reaches the output file as it comes, so a run that hangs or is stopped leaves what it did.
    func testTheOutputIsWrittenAsTheRunGoes() async throws {
        let folder = TempFolder()
        defer { folder.remove() }
        let output = folder.file("lab.out.txt")
        let running = start("listen\nwait 3000\nfg\n", in: folder, output: output)

        let waiting = await eventually(2.5) { TestFiles.text(output).hasSuffix("> wait 3000\n") }
        XCTAssertTrue(waiting)
        XCTAssertTrue(TestFiles.text(output).contains("> listen\n   [Standby] Info: Say “…” to give a command.\n"))
        await running.value
        XCTAssertTrue(TestFiles.text(output).hasSuffix("> wait 3000\n> fg\n   foreground: com.apple.TextEdit\n"))
    }

    func testStatusLinesAreRedacted() {
        XCTAssertEqual(
            SelfTest.redact("Typing into “Notes.txt”. Say “stop typing” when done."),
            "Typing into “…”. Say “…” when done.")
        XCTAssertEqual(SelfTest.choicesLine(nil), "   choices shown: 0")
        XCTAssertEqual(
            SelfTest.choicesLine([
                ChoiceBadge(number: 1, rect: ScreenRect(x: 10.4, y: 20.6, width: 30, height: 40), label: "Save")
            ]),
            "   choices shown: 1 at 10,21 30x40")
        XCTAssertEqual(
            SelfTest.pointerLine(PointerCue(rect: ScreenRect(x: 1, y: 2, width: 3, height: 4),
                                            caption: "Type in “Subject”", intent: .act)),
            "   pointer: Type in “…”")
        XCTAssertNil(
            SelfTest.pointerLine(PointerCue(rect: ScreenRect(x: 1, y: 2, width: 3, height: 4),
                                            caption: "Go to the address bar", intent: .act, followsFocus: true)),
            "a pointer following keys comes whenever the focus moves: left out")
        XCTAssertEqual(
            SelfTest.stepsLine(StepChecklist(
                steps: [TaskStep("Open “Mail”", .done), TaskStep("Press ⌘N", .failed), TaskStep("Click “Send”")],
                finished: true)),
            "   steps: ✓ Open “…” · ✕ Press ⌘N · ○ Click “…”")
    }

    /// "show numbers" numbers what can be clicked: `expectchoices` checks how many show and `expectchoice` that one is
    /// on something with a name, never writing the names; the platform draws them as the app does, then hides them.
    func testChecksTheNumbersShownAndDrawsThem() async throws {
        let drawn = Locked<[Int]>([])
        let clickable = [
            UiElement(id: 1, name: "New", role: .button, rect: ScreenRect(x: 10, y: 10, width: 80, height: 30)),
            UiElement(id: 2, name: "Library", role: .link, rect: ScreenRect(x: 10, y: 60, width: 80, height: 30)),
        ]
        let output = try await run(
            """
            listen
            say: hey jarvis
            say: show numbers
            expectchoices: 2
            expectchoice: library
            expectchoice: Delete account
            say: hide numbers
            expectchoices: 0
            """,
            clickable: clickable, drawn: drawn)

        XCTAssertTrue(output.contains("   choices shown: 2 at 10,10 80x30; 10,60 80x30\n"))
        XCTAssertTrue(output.contains("> expectchoices: 2\n   PASS: 2 numbers shown, 2 expected\n"))
        XCTAssertTrue(
            output.contains(
                "> expectchoice: library\n   PASS: a number is on something with the expected name (numbers=2)\n"))
        XCTAssertTrue(
            output.contains(
                "> expectchoice: Delete account\n   FAIL: a number is not on something with the expected name "
                    + "(numbers=2)\n"))
        XCTAssertTrue(output.contains("> expectchoices: 0\n   PASS: 0 numbers shown, 0 expected\n"))
        XCTAssertFalse(output.contains("Library"))
        XCTAssertEqual([2, 0], drawn.value)
    }

    /// Where the pointer goes and a task's steps are recorded, names left out as in status lines.
    func testThePointerAndTheStepsAreRecordedWithoutNames() async throws {
        let clickable = [UiElement(id: 1, name: "Library", role: .button, rect: ScreenRect(x: 10, y: 10, width: 80, height: 30))]
        let output = try await run(
            """
            listen
            say: hey jarvis, where is the library button
            say: hey jarvis, click library and start typing
            """,
            clickable: clickable)

        XCTAssertTrue(output.contains(
            "> say: hey jarvis, where is the library button\n   pointer (show): Click “…”\n"
                + "   [Command] Success: Click “…” — I'm pointing at it.\n"), output)
        XCTAssertTrue(output.contains("   pointer: Click “…”\n"), output)
        XCTAssertTrue(output.contains("   steps: ✕ Click “…” · ○ Start typing\n"), output)
        XCTAssertFalse(output.contains("Library"))
    }

    /// `clockat` pins the board's clock (a Monday, 7 pm), so a capture's stage, a reminder's due time and its
    /// corrections and undo are checked directly, the same whenever the test runs.
    func testBoardNotesAreCheckedOnAFixedClock() async throws {
        let output = try await run(
            """
            listen
            clockat: 2026-12-07 19:00
            say: hey jarvis note down call the bank about the card
            expectnote: Call the bank about the card | list=Ideas | stage=inbox | due=none
            expectnote: Call the bank about the card | source=voice | transcript=yes | done=no
            say: hey jarvis remind me to file taxes today
            expectnote: File taxes | LIST=reminders | stage=Today | due=none
            say: hey jarvis remind me to call mom tomorrow at 5 pm
            expectnote: Call mom | stage=anytime | due=+1 17:00
            say: no, 6 pm
            expectnote: Call mom | due=2026-12-08 18:00
            say: make it this evening
            expectnote: Call mom | stage=inbox | due=+1 18:00
            say: undo that
            expectnotes: 2
            expectnote: Call mom
            clockat: 07:00
            say: hey jarvis remind me to file the report today
            expectnote: File the report | stage=anytime | due=09:00
            """)

        XCTAssertTrue(output.contains("> clockat: 2026-12-07 19:00\n   board clock: 2026-12-07 19:00\n"))
        XCTAssertTrue(output.contains("   PASS: board note has the expected list, stage, due (notes=1)\n"))
        XCTAssertTrue(output.contains("   PASS: board note has the expected source, transcript, done (notes=1)\n"))
        XCTAssertTrue(output.contains("   [Command] Success: Saved to Today with no time (9:00 AM has passed): “…”.\n"))
        XCTAssertTrue(output.contains("   PASS: board note has the expected list, stage, due (notes=2)\n"))
        XCTAssertTrue(output.contains("   [Command] Success: Reminder set for Tue 8 Dec, 5:00 PM: “…”.\n"))
        XCTAssertTrue(output.contains("   PASS: board note has the expected stage, due (notes=3)\n"))
        XCTAssertTrue(output.contains("   [Command] Success: Reminder moved to Tue 8 Dec, 6:00 PM: “…”.\n"))
        XCTAssertTrue(output.contains("   PASS: board note has the expected due (notes=3)\n"))
        XCTAssertTrue(
            output.contains("   [Command] Success: Moved to Today with no time (6:00 PM has passed): “…”.\n"))
        XCTAssertTrue(output.contains("   FAIL: board note differs: stage=today, due=none (notes=3)\n"))
        XCTAssertTrue(output.contains("> expectnotes: 2\n   PASS: 2 notes on the board, 2 expected\n"))
        XCTAssertTrue(output.contains("> expectnote: Call mom\n   FAIL: board has no such note (notes=2)\n"))
        XCTAssertTrue(output.contains("   [Command] Success: Reminder set for Mon 7 Dec, 9:00 AM: “…”.\n"))
        XCTAssertTrue(output.contains("   PASS: board note has the expected stage, due (notes=3)\n"))
    }

    /// Quick Entry saves as ⏎ and ⌘⏎ do, refusing a time that has passed; its capture is the one "undo that" reaches;
    /// requests to open the board and the weekly review are recorded.
    func testQuickEntryAndTheBoardsRequestsAreRecorded() async throws {
        let output = try await run(
            """
            listen
            clockat: 2026-12-07 19:00
            say: hey jarvis weekly review
            say: hey jarvis show my reminders
            say: hey jarvis open my idea board
            quickentry: Pay rent | when=tomorrow 9 am | notes=New account
            expectnote: Pay rent | list=Reminders | stage=anytime | due=+1 09:00 | source=quickEntry
            quickentry: Plan the offsite | kind=idea | today
            expectnote: Plan the offsite | list=Ideas | stage=today | due=none
            quickentry: File taxes | when=today
            expectnote: File taxes | stage=today | due=none
            quickentry: Too late | when=today 9 am
            quickentry: Someday maybe | when=after the launch
            say: hey jarvis undo that
            expectnotes: 2
            """)

        XCTAssertTrue(output.contains("   [Command] Info: Opening your weekly review.\n"))
        XCTAssertTrue(output.contains("   board: weekly review requested\n"))
        XCTAssertTrue(output.contains("   board: show Reminders requested\n"))
        XCTAssertTrue(output.contains("   board: show board requested\n"))
        XCTAssertTrue(output.contains("   [Command] Success: Reminder set for Tue 8 Dec, 9:00 AM: “…”.\n"))
        XCTAssertTrue(output.contains("   [Command] Success: Saved to Today: “…”.\n"))
        XCTAssertTrue(output.contains("   [Command] Success: Saved to Today with no time (9:00 AM has passed): “…”.\n"))
        XCTAssertTrue(output.contains("> quickentry: Too late | when=today 9 am\n   quick entry: not saved\n"))
        XCTAssertTrue(
            output.contains("> quickentry: Someday maybe | when=after the launch\n   quick entry: not saved\n"))
        XCTAssertTrue(output.contains("   [Command] Success: Removed “…” from your board.\n"))
        XCTAssertTrue(output.contains("> expectnotes: 2\n   PASS: 2 notes on the board, 2 expected\n"))
        XCTAssertFalse(output.contains("FAIL"))
    }

    func testBoardLinesAreReadOrRefused() throws {
        XCTAssertEqual(SelfTest.BoardTime("9:00"), SelfTest.BoardTime(day: .relative(0), hour: 9, minute: 0))
        XCTAssertEqual(SelfTest.BoardTime("+1 17:30"), SelfTest.BoardTime(day: .relative(1), hour: 17, minute: 30))
        XCTAssertEqual(SelfTest.BoardTime(" -2  08:05 "), SelfTest.BoardTime(day: .relative(-2), hour: 8, minute: 5))
        XCTAssertEqual(
            SelfTest.BoardTime("2026-12-07 19:00"),
            SelfTest.BoardTime(day: .date(BoardDay(year: 2026, month: 12, day: 7)), hour: 19, minute: 0))
        for bad in ["", "9", "24:00", "9:5", "tomorrow 9:00", "+x 9:00", "+1", "2026-12-07 19:00 pm"] {
            XCTAssertNil(SelfTest.BoardTime(bad), bad)
        }

        let check = try SelfTest.NoteCheck(" Call mom | Due = none | source=QuickEntry | done=yes ")
        XCTAssertEqual(check.text, "Call mom")
        XCTAssertEqual(check.due, SelfTest.NoteCheck.Due.noTime)
        XCTAssertEqual(check.source, .quickEntry)
        XCTAssertEqual(check.done, true)
        XCTAssertNil(check.stage)
        for bad in ["", " | stage=inbox", "Call mom | stage", "Call mom | stage=later", "Call mom | colour=red",
                    "Call mom | due=tomorrow", "Call mom | transcript=maybe"] {
            XCTAssertThrowsError(try SelfTest.NoteCheck(bad), bad)
        }

        let entry = try SelfTest.quickEntry("Plan the offsite | kind=Brainstorm | when=friday | notes=a=b | TODAY")
        XCTAssertEqual(entry.draft.title, "Plan the offsite")
        XCTAssertEqual(entry.draft.kind, .brainstorm)
        XCTAssertEqual(entry.draft.when, "friday")
        XCTAssertEqual(entry.draft.notes, "a=b")
        XCTAssertTrue(entry.today)
        XCTAssertFalse(try SelfTest.quickEntry("Pay rent").today)
        XCTAssertThrowsError(try SelfTest.quickEntry("Pay rent | kind=chore"))
        XCTAssertThrowsError(try SelfTest.quickEntry("Pay rent | due=friday"))

        // "08:00" is read on the board's day, which `clockat` may have moved; "real" puts the Mac's clock back.
        let zone = TimeZone(identifier: "Asia/Kolkata")!
        let real = Date(timeIntervalSince1970: 1_796_258_760) // 2026-12-03 06:16 in Kolkata
        let monday = Date(timeIntervalSince1970: 1_796_650_200) // 2026-12-07 19:00 in Kolkata
        XCTAssertEqual(
            try SelfTest.boardClockOffset("2026-12-07 19:00", boardNow: real, realNow: real, timeZone: zone),
            monday.timeIntervalSince(real))
        XCTAssertEqual(
            try SelfTest.boardClockOffset("08:00", boardNow: monday, realNow: real, timeZone: zone),
            monday.addingTimeInterval(-11 * 3600).timeIntervalSince(real))
        XCTAssertEqual(try SelfTest.boardClockOffset("real", boardNow: monday, realNow: real, timeZone: zone), 0)
        XCTAssertThrowsError(try SelfTest.boardClockOffset("7 pm", boardNow: real, realNow: real, timeZone: zone))
        XCTAssertEqual(SelfTest.BoardTime.describe(monday, now: real, timeZone: zone), "+4 19:00")
        XCTAssertEqual(SelfTest.BoardTime.describe(real, now: monday, timeZone: zone), "-4 06:16")
    }

    func testABoardLineItCantReadEndsTheScript() async throws {
        let output = try await run("expectnote: Call mom | colour=red\nlisten\n")

        XCTAssertTrue(
            output.hasSuffix(
                "> expectnote: Call mom | colour=red\n!! FormatException: The expectnote property 'colour' isn't one "
                    + "it knows.\n"))
    }

    private let insertMethod = Locked("Paste")

    /// The script's output, run with the fake desktop and focus (a text area holding "Hello world."), `brain`, the
    /// permissions the desktop is missing, what the window in front has that can be clicked, and where the numbers
    /// drawn go (how many each time).
    private func run(
        _ script: String, brain: AssistantBrain? = nil, missingPermissions: [String] = [],
        clickable: [UiElement] = [], drawn: Locked<[Int]>? = nil
    ) async throws -> String {
        let folder = TempFolder()
        defer { folder.remove() }
        let output = folder.file("lab.out.txt")
        let running = start(
            script, in: folder, output: output, brain: brain, missingPermissions: missingPermissions,
            clickable: clickable, drawn: drawn)
        await running.value
        return TestFiles.text(output)
    }

    /// The self-test running `script` in `folder`, writing to `output`.
    private func start(
        _ script: String, in folder: TempFolder, output: String, brain: AssistantBrain? = nil,
        missingPermissions: [String] = [], clickable: [UiElement] = [], drawn: Locked<[Int]>? = nil
    ) -> Task<Void, Never> {
        let path = folder.file("lab.selftest.txt")
        TestFiles.write(path, script)
        let desktop = FakeDesktop()
        desktop.focus = FocusInfo(name: "Message", editable: true, inPage: true)
        desktop.clickable = clickable
        let paths = AppPaths(data: folder.path, logs: folder.file("logs"))
        let parts = HostParts(
            desktop: desktop, microphone: FakeMicrophone(), speech: FakeSpeech(),
            models: FakeModels(folder: paths.models, present: []), brain: brain, makeSounds: { FakeCues(enabled: $0) },
            copyText: { _ in })
        let insertMethod = self.insertMethod
        var showBadges: (@Sendable ([ChoiceBadge]?) -> Void)?
        if let drawn {
            showBadges = { badges in drawn.update { $0.append(badges?.count ?? 0) } }
        }

        let platform = SelfTestPlatform(
            focusedText: { (kind: "AXTextArea", text: "Hello world.") },
            clipboardFingerprint: { "formats=[(empty)] textHash=\(SelfTest.hash("")) len=0" },
            setInsertMethod: { insertMethod.value = $0 },
            missingPermissions: { missingPermissions },
            showBadges: showBadges)
        let events = DispatchQueue(label: "VoiceAssistantAppTests.selfTest")
        return Task {
            await SelfTest.run(
                scriptPath: path, outputPath: output, settings: AppSettings(), paths: paths, parts: parts,
                platform: platform, post: { events.async(execute: $0) })
        }
    }
}
