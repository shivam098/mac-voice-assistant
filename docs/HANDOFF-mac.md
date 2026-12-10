# Handoff: finishing on a real Mac

For whoever picks this up on a Mac: a person, or a coding agent started in this repo (AGENTS.md points here). Work
through it in order: check where things stand, set up the Mac, build and test, install and set up the app, run the
checks only a real Mac can do, then report what you found.

Written on 26 November 2026 on a Windows PC with no Mac, while coding agents there finished the features through PRs,
and last updated when the v0.1.0 test build was published the same day. Until the owner's Mac arrived, everything was
built and tested only on GitHub's macOS runners.

## 1. Where things stand

Jarvis for Mac (the app is called Voice Assistant; you wake it with "Hey Jarvis"): hands-free voice control for macOS.
Open apps, dictate, navigate and send by voice, with an optional offline AI brain, all on the Mac. It's a port of the
Windows app (shivam098/windows-voice-assistant). Its dictation is ThumbFree for Mac's (shivam098/thumbfree-mac), which
this package pins to a commit of that repo's main (`606d7a4` for v0.1.0); the Mac workflow's daily run builds against
the tip of its main instead, to catch a change there. docs/design.md is the design and has the phase table.

Merged (main was `fee17c3` when this was last updated):

- **The idea board and the assistant's core in Swift** (PRs #1–#5): commands and the wake word, the navigation and
  editing grammars, the AI brain's prompt and plan reader, and the interaction controller. Every C# core test is
  ported.
- **The app's foundation** (#8): settings.json and learned.json in the Windows format, the log, model downloads, and
  the test build. The **App** workflow builds `VoiceAssistant-0.1.0.dmg` (artifact **VoiceAssistant-dmg**) on every
  push.
- **The AI brain** (#7, #12): llama.cpp's llama-server with Qwen3 4B (an optional 2.4 GB download), supervised so it
  never outlives the app, and a bench that scores it against Windows.
- **The desktop layer, part 1** (#9): apps, windows, keys, typing and focus through Accessibility. Also the core's
  fixes for the Mac (#10, #13).
- **The assistant host** (#14): always listening for "Hey Jarvis", Fn dictation with live preview, Hindi + English, the
  hotkeys (⌃⇧Space pause, ⌃⇧Z paste last, ⌃⇧H dictation language), start at login, and a `--self-test` runner.
- **The real desktop in the app** (#20), and a **Self-test** workflow that drives TextEdit on GitHub's Mac through the
  app itself (docs/self-test.md).
- **The UI, parts 1 and 2** (#15, #22): the menu bar, the status pill, the reminder cards, and the window (Home with a
  permissions card, Settings, and What you can say).
- **Release preparation** (#21): the Release workflow, [docs/testing.md](testing.md) (the real-Mac checklist for the
  app) and the v0.1.0 release notes.
- **The UI wiring** (#24): the menu bar, the pill, the window and the reminder cards are connected to the host, so the
  App workflow's .dmg is the whole app. The App workflow also opens the built app and checks that it starts.
- **The window's polish and the idea board page** (#23, #27): VoiceOver names, text boxes macOS doesn't alter, and the
  idea board in the window.
- **The desktop layer, part 2** (#25): navigation (clicking by name, number badges, browser tabs in Chrome, Edge, Brave
  and Safari), tested for real in Chrome, Edge, Safari, Finder, System Settings and TextEdit on GitHub's Mac.
- **The desktop layer, part 3** (#29): the AI brain's window list (at most 12; a hidden app's windows as minimized;
  alerts and panels left out) and switching to a window, so the Mac implements all 18 of the core's desktop
  requirements; a fix so Safari's address bar isn't taken for a page box; and the NavigationLab acceptance tests
  N1–N9, with N10 and N16, passing through the app's self-test in Chrome and Safari on GitHub's Mac (33 checks each).

- **The v0.1.0 release** (#28): thumbfree-mac pinned, the daily canary against its main, and the docs for the finished
  app.

**Published:** [v0.1.0](https://github.com/shivam098/mac-voice-assistant/releases/tag/v0.1.0), a pre-release (test
build) of the whole app, built by the Release workflow from `fee17c3`: `VoiceAssistant-0.1.0.dmg` and `SHA256SUMS`.

Nothing else is in review or being built on the Windows PC. The unfinished work once saved on `wip/` branches has since
been finished in #20, #22 and #25, and those branches are gone.

**What that means on this Mac today:** v0.1.0 is the whole app, navigation and window switching included, and testing
on the owner's Mac (an M1 Max with macOS 27.0.1 and Xcode 26.6) has started: building there needs #19 (Swift 6.3's
type check) until it merges. So: set up the Mac, run every test, including the ones that need a real Mac (sections 3
and 5), measure the AI brain on a real graphics chip, then install v0.1.0 (section 4) and go through the app checklist
in section 5.

Before you start, see what has changed since this was written:

```sh
git pull
gh pr list
gh release list
gh run list --branch main --limit 3
```

## 2. Set up this Mac

- **To run the app:** macOS 13 or later. The AI brain needs macOS 13.3 or later and Apple silicon.
- **To build it:** Xcode 16 with Swift 6.1 or later. CI uses Xcode 16.4 on macOS 15. Install Xcode from the App
  Store, open it once to finish installing, then:

  ```sh
  sudo xcode-select -s /Applications/Xcode.app
  xcodebuild -version
  swift --version
  ```

- **GitHub:** the GitHub CLI, signed in as shivam098, then the clone and the identity for commits:

  ```sh
  brew install gh          # or the installer from https://cli.github.com
  gh auth login
  gh repo clone shivam098/mac-voice-assistant
  cd mac-voice-assistant
  git config user.name shivam098
  git config user.email 39924466+shivam098@users.noreply.github.com
  ```

## 3. Build and test

```sh
swift package update     # thumbfree-mac at the commit Package.swift pins, as CI does (Package.resolved isn't committed)
swift build -c release
swift test
```

On CI, `swift test` runs about 867 tests on main, 12 of them skipped, with no failures. Four groups run only when you
ask for them, because they act on this Mac or download a lot. The 12 skipped on CI are the navigation tests (8), the
AI brain's integration test and bench (3), and the stand-in app that the brain supervisor's test starts (1); outside
GitHub Actions the 6 Accessibility tests skip too.

1. **The Accessibility tests** (`AccessibilityIntegrationTests`) open TextEdit, type into it and quit it. Give
   Accessibility to the app you run them from (Terminal or iTerm: System Settings › Privacy & Security ›
   Accessibility), keep your hands off the keyboard and mouse while they run, then:

   ```sh
   VOICE_ASSISTANT_AX_TESTS=1 swift test --filter AccessibilityIntegrationTests
   ```

   They change two of TextEdit's settings and put them back afterwards. On GitHub's runners they run anyway
   (`GITHUB_ACTIONS=true`).

2. **The navigation integration tests** (`NavigationIntegrationTests`) drive the NavigationLab pages in Chrome, Edge and
   Safari, and Finder, TextEdit and System Settings, for a few minutes, with the same permission and hands off:

   ```sh
   VOICE_ASSISTANT_NAVIGATION_TESTS=1 swift test --filter NavigationIntegrationTests
   ```

   `VOICE_ASSISTANT_AX_TESTS=1` runs them too. A browser that isn't installed is skipped, and unless the app you run
   them from may control Safari (Automation, which the Safari NavigationLab run asks for), Safari's test checks only
   what works without AppleScript.

3. **The AI brain's integration test** (`BrainIntegrationTests`, `BRAIN_INTEGRATION_FOLDER`) downloads llama.cpp
   (17 MB) and a 1.2 MB test model, starts llama-server on the graphics chip, and checks that the server ends when the
   app is killed:

   ```sh
   BRAIN_INTEGRATION_FOLDER="$HOME/brain-integration" swift test --filter BrainIntegrationTests
   ```

4. **The AI brain bench** (`BrainBenchTests`, `BRAIN_BENCH_FOLDER`) downloads the real 2.4 GB model: section 5, item 1.

5. **The Idea Board's AI with the real model** (`BoardBrainRealModelTests`) sends the board's prompts (Inbox
   suggestions, brainstorm summaries, the daily brief) to the installed brain, Qwen3 8B and 4B where downloaded, and
   prints each reply, what the app reads from it and how long it took. `JARVIS_REAL_BRAIN_MODELS=4b` picks one model,
   `JARVIS_REAL_BRAIN_FOLDER` another brain folder:

   ```sh
   JARVIS_REAL_BRAIN=1 JARVIS_REAL_BRAIN_REPORT="$HOME/board-brain.md" swift test --filter BoardBrainRealModelTests
   ```

6. **The AI brain's latency with the real model** (`BrainLatencyRealModelTests`, the same variables) times a launch
   (load and warm-up), plans, a Live Avatar chat, a Fast mode plan and a second launch that restores the saved prompt
   cache, with the server's token counts (how much of each prompt was cached):

   ```sh
   JARVIS_REAL_BRAIN=1 JARVIS_REAL_BRAIN_REPORT="$HOME/brain-latency.md" swift test --filter BrainLatencyRealModelTests
   ```

Anything that fails here but passes on CI is a finding: write it down (section 6).

## 4. Install and set up the app

1. **Get the app.** Download the v0.1.0 release and check it:

   ```sh
   gh release download v0.1.0 --repo shivam098/mac-voice-assistant
   shasum -a 256 -c SHA256SUMS
   ```

   For a newer main, download the .dmg CI built from the latest App run on main:

   ```sh
   gh run list --workflow App --branch main --limit 1
   gh run download <run id> -n VoiceAssistant-dmg
   ```

   Or build it here:

   ```sh
   scripts/make-app.sh      # dist/Voice Assistant.app and dist/VoiceAssistant-0.1.0.dmg
   ```

2. **Install it:** open the .dmg and drag Voice Assistant to Applications. Test builds are signed ad hoc, so macOS
   blocks them the first time: open it once, then choose System Settings › Privacy & Security › **Open Anyway**.
3. **Permissions:** the microphone; Accessibility, to read other apps and act on them, and to type; and Automation for
   Safari's tabs, when it asks. Each new test build needs Accessibility given again, because its ad-hoc signature
   changes: run `tccutil reset Accessibility io.github.shivam098.voiceassistant`, then turn it on again.
4. **First run** downloads the speech models (Whisper small.en, about 264 MB, and the Silero voice detector; the
   Hindi + English models on first use). Models ThumbFree for Mac has already downloaded are reused. The AI brain is a
   separate, optional 2.4 GB download from Settings.
5. **Its files:** settings.json, board.json, learned.json, `models/` and `brain/` are in
   `~/Library/Application Support/VoiceAssistant`; the logs are in `~/Library/Logs/VoiceAssistant`. They never contain
   your words.
6. **ThumbFree for Mac** uses Fn too. Run one of the two at a time; each warns while the other is running.

## 5. What only a real Mac can check

**Now, with main as it is:**

1. **The AI brain on a real graphics chip.** GitHub's Apple silicon runner had no graphics chip llama.cpp could use, so
   its speed and memory figures aren't a real Mac's. Here:

   ```sh
   BRAIN_BENCH_FOLDER="$HOME/brain-bench" BRAIN_BENCH_SUMMARY="$HOME/brain-bench/summary.md" \
     swift test --filter BrainBenchTests
   ```

   The summary has the correct answers out of 25, the time per request, the first load time and llama-server's peak
   memory. On GitHub's runners it scored 21/25 (17 of the first 21); Windows scores 22/25 (18 of 21) at about 1.9 s a
   request. Record the numbers with the Mac's chip and memory. Don't decide anything from them: that's the owner's
   call (section 8).
2. **The Accessibility tests, the navigation integration tests and the brain's integration test** (section 3) here.

**With the whole app installed** (v0.1.0, section 4):

3. **[docs/testing.md](testing.md)'s checklist**, top to bottom. It includes at least the following:
   - the menu bar item, its menu and the status pill;
   - "Hey Jarvis, open Notes", "start typing", a dictation, then "send";
   - Fn dictation with its live preview, and Esc to cancel;
   - Hindi + English dictation;
   - ⌃⇧Space (pause), ⌃⇧Z (paste last) and ⌃⇧H (dictation language);
   - the idea board and a reminder;
   - navigation by name and by numbers in Safari and Chrome;
   - the AI brain's download, then a request it has to plan;
   - Force Quit while the brain's model is loading: llama-server must not keep running (`pgrep llama-server` prints
     nothing);
   - Quit, start at login, and ThumbFree for Mac side by side.
4. **The NavigationLab acceptance tests** (N1–N9 of windows-voice-assistant's `docs/specs/acceptance-tests.md`, with
   N10 and N16): they pass on GitHub's Mac, so run them here, in Chrome and in Safari, with `tests/NavigationLab/run.sh`
   as docs/testing.md says (docs/self-test.md has the details). The Safari run refuses to start while Safari is open,
   and quits Safari when it's done.

## 6. Report what you found

- **Results:** write `docs/test-results/<YYYY-MM-DD>-<Mac model>.md` with the Mac model, chip and memory, the macOS
  version, what you tested (a commit, the App run's id, or a release), the bench's numbers, and each check as pass,
  fail (with what happened) or not tried. Open a PR with it.
- **Problems:** open one GitHub issue per problem, with the steps, what should have happened, what happened, the Mac
  model and macOS version, and the relevant lines from `~/Library/Logs/VoiceAssistant`. Label the issues `real-mac`
  (create the label if it doesn't exist).
- **Fixes:** fix only what is clearly broken, each fix in its own PR, with a test where one can be written. Check
  `gh pr list` first: agents on the Windows PC may be changing the same files.
- **Done:** update docs/design.md's phase table when a phase's "done when" is met on this Mac.

## 7. Rules for agents working here

- One change per PR. CI green and an independent review (for example a code-review agent) before merging, then
  squash-merge. Don't merge other people's or other agents' PRs without that review.
- PR descriptions start with the owner's Agent assessment block: between `<!-- copilot-assessment:v1 -->` and
  `<!-- /copilot-assessment -->`, a "### Agent assessment" heading, the line "Self-reported assessment, not an
  independent review.", "Assessed revision:" with the full head commit SHA, and a table scoring Change confidence out
  of 10 (bug fixes also score Diagnosis confidence and Evidence fit). Each score's rationale lists evidence items,
  marked ↑ (supports it) or ↓ (missing, unverified or against it).
- Commit as `shivam098 <39924466+shivam098@users.noreply.github.com>`.
- Never commit secrets, models, llama.cpp or build output (`*.gguf`, `*.bin`, `models/` and `dist/` are ignored).
- Behave as the Windows app does unless there's a Mac reason not to, and say why in the PR.
- Don't build a reduced version of a feature, or add security measures nobody asked for, without asking the owner.
  State measurements as findings, and ask the owner before drawing conclusions from them.
- Don't publish a release without the owner's go-ahead.

## 8. Decisions waiting for the owner

- **The AI brain on Intel Macs:** on GitHub's Intel runner it scored 21/25, at about 9 s a request (Windows: 1.9 s),
  50–68 s for the first request, and 4.9 GB of peak memory. Intel Macs aren't offered the brain today.
- **The brain on Apple silicon:** what the real-Mac bench shows (item 1 of section 5). docs/design.md also says to
  compare the Q4_K_M model with Q4_0 on the graphics chip before the first stable release; the bench can't switch
  models yet.
- **Commands on Parakeet:** docs/design.md also plans to compare Parakeet with Whisper small.en for "Hey Jarvis" and
  commands, on the same recordings, before the first stable release. Nothing here measures it yet.
- **Windows bugs found while porting:**
  - a reminder time that has passed moves exactly 24 hours, which is an hour off across a daylight-saving change;
  - "tonight" after 8 pm gives a time that has already passed;
  - "at १० pm" (digits that aren't ASCII) fails and the words are lost;
  - the brain prompt's line endings depend on how the Windows repo is checked out;
  - some web addresses with non-ASCII host names make the brain's request fail.

  The Mac keeps the first three for now, to behave the same, sends the prompt exactly as the Windows release does, and
  refuses such web addresses instead of failing. Fix them on both platforms?
- **Signing:** Developer ID signing and notarization need a paid Apple Developer account. Until then, every build needs
  Open Anyway and its permissions given again.
