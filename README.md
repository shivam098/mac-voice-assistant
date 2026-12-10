# Mac Voice Assistant

Talk to your Mac: dictate into any app, control apps hands-free with **"Hey Jarvis"**, keep ideas, to-dos and
reminders on a voice **idea board**, and ask an AI brain that runs on your Mac for anything else.

**Status: first test build.** v0.1.0 is a pre-release for trying Jarvis on a real Mac: see
[Install a test build](#install-a-test-build). This is the Mac version of
[Windows Voice Assistant](https://github.com/shivam098/windows-voice-assistant); the design and the plan are in
[docs/design.md](docs/design.md).

Everything runs **on your Mac** by default: speech is recognised locally and the AI model runs on the Mac's graphics
chip, with nothing uploaded and no account needed (optional cloud speech-to-speech providers in **Live avatar** connect
only when you add your own API key and start an avatar session).

## What it does

- **Dictate anywhere.** Tap **Fn (🌐)**, speak, and tap it again: your words are typed into the app you're using as
  you speak, a phrase at each pause, cleaned up and punctuated, in English or Hindi + English. Emails get their
  greeting and sign-off on lines of their
  own, spoken lists become lists ("things to do today: order groceries, go on a walk, and call mom"), "3 pm… actually
  4 pm" types 4 pm, and the words you list in Settings are spelled your way. In chat apps a message ends without a
  full stop, and in code editors and terminals "camel case user name" types `userName`. Fix a name it got wrong and
  it offers to remember your spelling. A dictation that can't go into a text box (nothing focused, a list, a page
  with no box chosen, an app that won't take it) is saved to your Idea board's Inbox instead, and the pill says so.
  History keeps 30 days of what you dictate, only on this Mac and never from
  private browser windows, to search and copy again. English is heard with NVIDIA's Parakeet (Settings also has its
  larger, more accurate model, Kroko, which hears words as you say them, and Whisper). This is ThumbFree's dictation,
  from
  [thumbfree-mac](https://github.com/shivam098/thumbfree-mac).
- **"Hey Jarvis".** Open and switch apps, start typing in the right box and send, go to a tab by position or name,
  click buttons by name or by number, and edit what you've typed ("delete the last three words", "replace Monday with
  Tuesday"). Before Jarvis clicks, presses, opens a link or puts the cursor in a box, a small glowing pointer flies
  from the notch to it and a caption says what it's doing ("Click “Don't Save”"); a task with several steps shows them
  as a checklist. "Where is the Save button?", "how do I archive this?" or "show me the Send button" only point. Or
  hold **Right Command**, say the command and let go: it runs at once, with no wake word and no wait for a pause (the
  key is a setting, under Speed: on in a new install, off after an update until you turn it on).
- **Speed.** Settings › Speed › **Fast** makes Jarvis act in about a second: the AI brain runs the standard model
  (Qwen3 4B, even when Large is chosen, if it's on the Mac), reads less of the screen, plans once with a short reply,
  waits at most 2 seconds for a window to appear, and says when it can't (with a hint to switch) rather than handing
  the request to slower helpers. **Accurate**, the default, is how it has always worked. Commands can also be heard
  with the fast English model (Parakeet 110M) instead of Whisper; "Hey Jarvis" is always heard with Whisper. Each
  command's timings (end of speech → transcript → command or plan → done, never words) are one line in the log.
- **Idea board.** "Add renew passport to my to-do list", "remind me to call mom tomorrow at 5 pm" (read back as
  "Reminder set for Fri 4 Dec, 5:00 PM"; within 20 seconds "no, 6 pm" or "make it Friday" moves it, and "undo that"
  within 10 seconds takes back anything just saved), "note down call the bank". Captures land in an Inbox to sort (Task,
  Idea, Brainstorm, Today, Someday) into smart lists: Today with must-dos and overdue reminders, Upcoming by day,
  Anytime, Someday, Ideas & Brainstorms, and Done & Archive; search everything (⌘F), filter, pin, and switch to a board
  of columns (⌘2), all from the keyboard too. ⌃⇧N, or Quick capture… in the menu bar, opens Quick Entry: type a note
  and a time like "tomorrow 5 pm", ⏎ saves to the Inbox, ⌘⏎ to Today. Reminder cards snooze 10 min, 1 hour or until
  tomorrow 9 AM. When the AI brain is loaded it suggests what a capture is, when it's due, a clearer title, a split or
  a duplicate, and Summarize sums up a brainstorm or all your ideas; nothing changes until you Accept. Today opens
  with a short daily brief ("Hey Jarvis, what's on today" reads it aloud), and "Hey Jarvis, weekly review" walks
  through the Inbox, what's due, Anytime and Someday, with an optional weekly reminder in Settings.
- **AI brain.** Requests the commands don't cover ("open the MrBeast video on YouTube", "open Photo Booth and then
  capture the photo", "reply thanks to Rahul on WhatsApp") are planned by an on-device language model on your Mac
  (Qwen3 4B by default, or Qwen3 8B in Settings), reading window controls and the app's menu bar, with a 10-second
  follow-up window after each command and asking before it sends, deletes or closes anything. Its fixed instructions
  are read once and kept in llama-server's prompt cache, saved to disk so the next launch restores them in milliseconds
  rather than reading them again (about 100 MB in brain/prompt-cache). Select text and say
  "make this more formal", "fix the grammar" or "translate it into Hindi" (after "Hey Jarvis", or with the dictation
  key) and it's rewritten in place.
- **Live avatar.** Talk face-to-face with a switchable **3D Human** (60 fps `SceneKit` facial morphs and hand gestures)
  or **Photorealistic Face** (the default: Emma, a photoreal portrait lip-synced on the GPU from a LivePortrait viseme
  atlas with flow-warped blending, blinks and head motion; or your own photo with Apple `Vision` landmark lip-sync; or
  an optional live neural portrait WebSocket). The lips follow the reply's words: its text is turned into visemes
  (TalkingHead's English letter-to-sound rules), lined up with the speech audio as it plays (re-synced at its pauses)
  and crossfaded, falling back to the audio alone when there's no text. It's backed by
  **Local VibeVoice-Realtime-0.5B** on Apple silicon or **OpenAI Realtime** / **Gemini Live** speech-to-speech, with
  Mac desktop actions, Idea board tools, Copilot CLI delegation, and a floating companion panel. Locally, everyday chat
  is answered by the on-device AI brain and coding, terminal and file tasks by one Copilot CLI session kept open (Agent
  Client Protocol), each standing in for the other when it isn't available. A live session shows in the notch and the
  menu bar wherever you are (listening, thinking, acting, speaking, with a stop button), answers anything said for 30
  seconds after each exchange, then only "Hey Jarvis …", and ignores fillers and silence.

It follows the same specs as Windows
([docs/specs](https://github.com/shivam098/windows-voice-assistant/tree/main/docs/specs)), with Mac shortcuts (⌘ where
Windows uses Ctrl).

## Voice Assistant and ThumbFree

ThumbFree for Mac is the dictation-only app: no wake word, and the microphone is on only while you dictate. Both apps
use the same dictation engine and the same key, Fn, so run one at a time; each one tells you if the other is running.

## Install a test build

Test builds are for trying Jarvis on a Mac before it's finished, and saying what breaks; the first is v0.1.0. They're
for macOS 13 or later, on Apple silicon and Intel Macs; the AI brain needs Apple silicon and macOS 13.3 or later.

1. From the latest pre-release on the [Releases](https://github.com/shivam098/mac-voice-assistant/releases) page,
   download `VoiceAssistant-<version>.dmg` and `SHA256SUMS`, and check the download: `shasum -a 256 -c SHA256SUMS`.
   The release's notes say what's in it and what isn't done yet.
2. Open the `.dmg` and drag Voice Assistant to Applications. Test builds are signed ad hoc, not by Apple, so the first
   time, open it, then choose System Settings › Privacy & Security › **Open Anyway**.
3. A first-run guide opens: it asks for the microphone and Accessibility (each with a button that asks macOS), shows
   the speech models downloading (about 265 MB; English dictation's 136 MB follows in the background), and has you try
   dictation in its own boxes, an email and a list among them, and "Hey Jarvis". Every step can be skipped; Home,
   Settings and the menu offer the guide again.

[docs/testing.md](docs/testing.md) has each step, the checklist to test it with, and how to report a problem.

## Develop

A Swift package for macOS 13 or later. GitHub's macOS runners build and test it on every change, with thumbfree-mac at
the commit Package.swift pins, and daily against the tip of thumbfree-mac's main:

```sh
swift build
swift test
```

Releases are built by CI. The Release workflow, run by hand on `main`, builds the app as the App workflow does (below)
and publishes `VoiceAssistant-<version>.dmg` and `SHA256SUMS`, with `docs/release-notes/v<version>.md` as the notes, as
the pre-release `v<version>`. By default it's a dry run, which keeps the files as the run's artifact instead.
`scripts/check-release.sh` refuses a version that isn't the app's (`VoiceAssistantCore.version`), and a real release
unless it was started on `main` and `Package.swift` pins thumbfree-mac to a commit; a tag or a release that exists is
never replaced.

`scripts/make-app.sh` builds `Voice Assistant.app` (Apple silicon and Intel, signed ad hoc) and
`VoiceAssistant-<version>.dmg` in `dist/`. The App workflow runs it for every pull request and every change to `main`
that touches the app, and keeps the `.dmg` as the run's artifact (`VoiceAssistant-dmg`). To try one, open the `.dmg`,
drag the app to Applications, open it, and the first time choose System Settings › Privacy & Security › Open Anyway.
It opens at Home, with its icon in the menu bar and a floating status panel. Home lists what macOS
hasn't allowed yet, each with a button that asks for it: the microphone, and Accessibility (System Settings › Privacy &
Security › Accessibility) to open apps and type. The first time, it downloads the speech model (about 264 MB), then
English dictation's (136 MB) in the background. Then
"Hey Jarvis" and tap-to-dictate with Fn work, reminders pop up as cards, and what happens is in the log
(`~/Library/Logs/VoiceAssistant`). "Show numbers" draws its numbers over the app in front, and the window's Idea board
page is the board. The settings are in `~/Library/Application Support/VoiceAssistant/settings.json`. The App workflow
also opens the app on the runner and checks that it starts into its UI (`scripts/launch-check.sh`), keeping its log
and a screenshot as the run's artifact (`launch-check`).

In this development build (not v0.1.0), **nothing is drawn at the notch in standby**. Say “Hey Jarvis”, click just
below the middle of the camera, or start dictating with your configured key. One translucent glass bubble opens
under the camera, with a thin rainbow reflection. On macOS 26 and later, builds made with the macOS 26 SDK use
[Apple's Liquid Glass](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views);
older systems and SDKs use a standard system material. Your words and results expand downward without taking focus.
Click **Pause** (Ⅱ) in the bubble to turn off the microphone, discarding a dictation still being recorded.
Resume from the menu bar or with **Control–Shift–Space**. Esc still cancels dictation or an AI action.
The bubble disappears when the interaction ends; ambient speech doesn't bring it back. Without a notch it opens
below the middle of the menu bar. Reduce Motion keeps the reflection still. Menu › **Show expanded notch details**
adds what Jarvis heard and where it acted. Settings › General can turn off the glass, click-to-wake and click ripples.
The bubble names what Jarvis is doing in a word (Listening, Thinking, Pointing, Acting, Speaking, Done or Couldn't)
and shows what you said. Reduce Motion skips the pointer's flight: the box and caption just fade in.

**AirPods and Beats.** While Jarvis listens with their microphone, macOS 14 and later turn a press of the stem or of
AirPods Max's Digital Crown into "mute the microphone", so it no longer plays or pauses music. Jarvis takes that press
and, by default, plays or pauses what's playing while it keeps listening. Settings › Microphone › **Crown/stem press
with headphones** can make it mute Jarvis instead (shown as paused until you press again, resume or dictate), and
**Listen with** can choose this Mac's built-in microphone, which leaves the headphones' microphone and press alone
(with the lid closed, Jarvis uses the selected input and says so). Neither changes the Mac's input or output.

The self-test ([docs/self-test.md](docs/self-test.md)) runs scripted transcripts through the real controller and
desktop, as the acceptance labs do. The TextEdit lab opens TextEdit, types into it and quits it, and the NavigationLab
runs the voice navigation acceptance tests (N1–N9) on its pages in Chrome or Safari, so leave the Mac alone while they
run (and give Terminal Accessibility; for Safari, Terminal asks to control it):

```sh
swift package update     # thumbfree-mac at the commit Package.swift pins (Package.resolved isn't committed)
swift build -c release
tests/TextEditLab/run.sh .build/release/VoiceAssistant
tests/NavigationLab/run.sh .build/release/VoiceAssistant chrome   # or safari, with Safari closed
```

The Self-test workflow runs the labs on GitHub's runners for pull requests that touch the app, with each lab's result
in the job's summary, and keeps their output and the app's log as the run's artifact (`self-test-results`).
