# Mac Voice Assistant: design and plan

What the assistant does is specified once, for every platform, in windows-voice-assistant's
[docs/specs](https://github.com/shivam098/windows-voice-assistant/tree/main/docs/specs). How each Windows capability
maps to macOS APIs is in its
[platform porting guide](https://github.com/shivam098/windows-voice-assistant/blob/main/docs/specs/platform-porting.md).
This page records the Mac decisions made since, the shape of the code, and the order of work.

## Decisions (November 2026)

- **Two Mac apps, one dictation engine.** ThumbFree for Mac, the dictation-only app, is built first, in
  [thumbfree-mac](https://github.com/shivam098/thumbfree-mac) (the porting guide's step 3, "the dictation-only app").
  This app depends on its Swift packages for everything dictation needs: formatting, emails and lists, live typing and
  the field rules (`ThumbFreeCore`); the speech engines and model downloads (`ThumbFreeSpeech`); and the Fn key, the
  microphone, reading and typing into the text box, the pill and the permissions (`ThumbFreeMac`). Only the
  assistant's own parts live here.
- **The same key as ThumbFree: Fn (🌐),** tap to start and tap again to finish, as the porting guide planned. Run one
  app at a time; each one warns you when the other is running.
- **Dictation is ThumbFree's.** Jarvis on Windows has its own copies of the formatter and `TranscriptText`. The Mac
  uses ThumbFreeCore's, which is held to the shared test data on every ThumbFree platform and has the same options and
  `Format` call, and adds only what is Jarvis's own: snippets. The dictation key and voice typing both run ThumbFree's
  whole text pipeline (its PLAN.md, 3.2 and 3.3): the word list's spellings, the formatter continuing the sentence
  before the cursor, smart formatting (emails, lists and corrected times; Settings › Smart formatting) and the field
  rules (no full stop in a search box, spaces for line breaks where a box takes none), on the box as
  `MacDesktop.dictationTarget` reads it with ThumbFreeMac's rules. Voice typing shapes each phrase on its own, so a list
  or an email said in one go is laid out, and one spread over pauses isn't.
- **The core is Swift,** ported from `src/VoiceAssistant.Core` and `src/VoiceAssistant.Board` together with their
  unit tests (same inputs, same expected outputs), as ThumbFree's core is ported from C#.
- **The AI brain comes to the Mac too** (the porting guide still lists it as not ported): llama.cpp's `llama-server`
  with Metal, and the same model, prompt and safety limits as Windows.
- **Rewriting the selected text is the Mac's addition.** "Make this more formal", "fix the grammar", "translate it
  into Hindi" (`RewriteGrammar`: the whole phrase is an instruction about "this", "it" or the text), after "Hey Jarvis"
  or with the dictation key while text is selected. The brain gets the selection (4,000 characters at most) and the
  instruction in its own short prompt (`RewritePrompt`, apart from the measured plan prompt), answered in free text
  rather than with the plan grammar, and the result is typed over the selection, so the app's undo takes it back.
  Nothing is replaced if the window or the selection changed meanwhile, in a password box, or in a terminal. It counts
  as the brain at work, so Esc stops it.

## Shape

| Swift target | Ported from (windows-voice-assistant) | Uses |
|---|---|---|
| `VoiceAssistantBoard` | `src/VoiceAssistant.Board`: notes, lists, reminder times, the board's voice grammar, the JSON store | Nothing |
| `VoiceAssistantCore` | `src/VoiceAssistant.Core`: command parser and wake word, navigation and editing grammars, text editing, utterance segmenter, phrase memory, app catalog, screen summary, the brain's prompt and plan reader, the interaction controller, and the `IDesktop` interface | Board, ThumbFreeCore |
| `VoiceAssistantMac` | The Windows `IDesktop` (Win32 and UI Automation in `src/VoiceAssistant.App`), rebuilt on `AXUIElement`, `NSWorkspace` and `CGEvent`; the number badges and click outlines; the brain's `llama-server` and its download | Core, ThumbFreeMac |
| `VoiceAssistant` (the app) | The menu-bar app: the pill, the window (Home, Idea board, History, Settings, What you can say), the first-run guide, reminders | Everything, ThumbFreeSpeech |

- Settings, the board and what it has learned go in `~/Library/Application Support/VoiceAssistant`, in the same files
  and formats as Windows (`settings.json`, `board.json`, `learned.json`). What the Mac's board keeps beyond
  `board.json` (each note's kind, stage — Inbox, Today, Anytime, Someday, archived — pin, notes, transcript and the
  brain's suggestion) is in `board-extras.json` next to it, so `board.json` stays byte for byte as Windows writes it;
  the first run with no extras file copies `board.json` to `board-backup-<yyyy-MM-dd>.json` and files every note in
  Anytime. Captures that don't name a list ("note down …", dictation with no text box) go to the Inbox. Quick Entry
  (⌃⇧N, `quickCaptureHotkey`, or Quick capture… in the menu) is a non-activating panel that still takes the keyboard;
  its "When?" is read as voice reminders are (`BoardGrammar.timeOnly`) and shown resolved before saving. The board
  remembers its latest capture (voice, dictation, Quick Entry; never typing on the board) for "Undo last capture" and
  "undo that" (10 s, `BoardStore.undoWindow`) and, for a reminder, a spoken correction ("no, 6 pm", "make it Friday":
  `BoardGrammar.followUp`, 20 s), which the controller (and the avatar, for its own captures) only applies while
  nothing else was said since. A reminder that names today with no clock time once that time has passed ("…today" at
  3 pm, Quick Entry's "today") goes on Today with no time instead of popping up at once; a clock time that has passed
  is kept by voice and refused by Quick Entry. A correction to a time that has passed works the same way
  (`BoardGrammar.correction`): "make it this evening" at 7 pm puts it on Today with no time, "today at 9 am" is
  refused and the reminder stays. A reminder that came due while Jarvis couldn't show it (on the board
  and due before the app started, or due during a gap of over 2 minutes between the 15-second checks, i.e. asleep)
  is flagged `missed` in the extras (`BoardViews.missed`) for Today to say so. The board's AI (`BoardAssistant`, prompts and readers in
  `BoardAI`) only suggests, on the local brain (`BrainModel.converse`): a capture in the Inbox (within a day) gets a
  suggestion of its kind, stage, due time, a tidier title, a split or a duplicate, read defensively from the reply's
  JSON and saved as the note's `suggestion` in the extras, never applied until Accept (a rejected one is kept, marked,
  so it isn't asked again). It asks only while the model is loaded and nothing else uses it (`AssistantHost
  .brainIsFree`: no dictation, queued speech, brain request or live avatar session), one note at a time, within 20 s.
  Summarize (a brainstorm, or the Ideas & Brainstorms list) is asked for, so it may load the model; it comes back as a
  suggestion to add to the note's notes, or a card whose Accept files a new brainstorm. Today's daily brief is the
  template `BoardBrief` (2 to 4 sentences: overdue, must-dos, due later today, the Inbox), worded by the brain when it's
  loaded (kept only if it names no number the facts don't have), made on the first look at Today each day and on
  Regenerate; "Hey Jarvis, what's on today" says it aloud (`AVSpeechSynthesizer`; the microphone's sound meanwhile is
  dropped). The weekly review (`BoardReview`, `WeeklyReviewSheet`) goes Inbox → Overdue & upcoming (7 days) → Anytime
  → Someday with counts and one-key actions; it opens from the board's sidebar or "Hey Jarvis, weekly review", and a
  weekly card can remind you (`weeklyReviewReminder`, `weeklyReviewTime`, Friday 5:00 PM; off by default). When the
  card was last answered, its snooze and today's brief are kept in `app-state.json` (`AppState`), so a restart (every
  Settings change is one) neither brings the card back nor makes the brief again. A suggested due time that has passed
  by Accept isn't kept: the note goes on Today with no time, as the chip says. History,
  the last 30 days of what the dictation key typed, is in `Dictations.noindex/history.txt` there, in ThumbFree's format, out of Spotlight and Time
  Machine; Keep history off deletes it and keeps nothing. As ThumbFree does (its `PrivateWindows`), it leaves out
  browser windows that are or may be private: Chrome's, Brave's and Firefox's private windows by their titles, Tor
  Browser and Mullvad Browser, a browser window whose title can't be read, and every browser whose private windows
  look like its others (Safari, Edge, Arc…). Logs hold states and timings, never words.
- The first-run guide is ThumbFree for Windows' (`GuideWindow`), for Voice Assistant: what it is, the permissions, the
  speech model and dictation language, a first dictation, an email and a list to practise, "Hey Jarvis", "What do you
  do?" and History. It opens at launch until it's been finished, skipped or closed once (`guideDone` in
  settings.json); Home, Settings and the menu open it again. Voice Assistant never types into its own windows, so a
  dictation that starts while a practice box has the keyboard focus goes to that box (`PracticeHost`, as ThumbFree
  has it), laid out as the dictation key would type it into a box like it, and nowhere else: nothing is typed, filed
  or kept in History.
- Reminders pop up as cards in the bottom-right corner, as on Windows, with **Done**, **Snooze 10 min** and **Open
  board**: floating panels that never take the focus and stay until they're answered, which Notification Center's
  banners don't, and they need no permission.
- The window is a modern Mac window rather than Windows' light-only one, as Apple's Human Interface Guidelines ask: the
  system's sidebar (a floating glass panel on macOS 26 and later) with SF Symbols, the system's text styles, colours
  and controls, one prominent button per page, and Light or Dark appearance as the Mac is set (the board's notes stay
  paper-coloured). The floating reminder cards and balloon keep Windows' look. Closing it hides it (the assistant
  keeps running in the menu bar), **Settings…** is ⌘, and **Quit Voice Assistant** is ⌘Q. Home adds a card for the
  permissions macOS hasn't given yet (the microphone, Accessibility, and Input Monitoring when the Fn key needs it),
  whose buttons ask macOS, then open System Settings, and which says what to do when a new build is refused a
  permission that's switched on for an older copy. The window opens at Home when the app starts, unless it started
  at login, and then too while a permission is missing.
- What Windows says in tray balloons (a hotkey another app has, the Fn key the app can't see yet, ThumbFree running too,
  a failed restart, a change the board can't save) shows in a balloon under the menu bar icon, one at a time as
  Windows shows them: what's said at the same moment waits its turn. While ThumbFree runs with the same key, the menu
  also says so under its status line, until ThumbFree quits.
- The idea board's page (`BoardModel`, `BoardPage`) is Things-style smart lists rather than Windows' four columns: an
  inner sidebar with counts (Inbox, Today, Upcoming, Anytime, Someday, Ideas & Brainstorms, Done & Archive), a search
  across every note that says where and why it matched (its notes or the words said), a filter (kind, pinned, due
  time), and List or Board (⌘1 / ⌘2), the board grouping the open list by stage or kind with drag between columns (a
  note can also be dropped on a sidebar list). Inbox rows have a triage bar (Task · Idea · Brainstorm · Today ·
  Someday · Archive, keys A I B T S and ⌘⌫); Today has Must do, Overdue and Plan your day (pull in from Anytime);
  Upcoming is grouped by day; each list has an Add box that files into it. A note opens in place (⏎, double-click) to
  edit its title, notes, kind, stage, due time and pin, with what was said under a disclosure. Keys: ↑ ↓, Space done,
  ⌘T Today, ⌘⇧T must-do, ⌘P pin, ⌘⌫ archive, ⌘F search, ⌘N add, Esc close; read by a local key monitor while the page
  is shown, and left to a text box that has the keyboard. "Show my board" opens the Inbox while it has notes (else
  Today), "show my reminders" Today (or Upcoming when nothing today has a time), lit up for a moment. The brain's
  suggestion shows as a chip with Accept and Reject (and per-part Accept for a split, the whole summary for a
  Summarize); Today opens with the daily brief's card (who wrote it, when, Regenerate) and the sidebar has Weekly
  review, a sheet over the page with its own keys. A note with a due time can be snoozed from
  its menu or editor (10 minutes, 1 hour, tomorrow 9 AM). Drags are SwiftUI's (`onDrag`/`onDrop`): a dragged note
  carries its id as text only this app can read, and a drop acts only on an id that's on the board, so text dragged
  in from another app moves nothing. On the board view a note opens in a popover, a child window of the window: the
  keyboard going there doesn't count as the window losing it, which saves and closes the note.

## Speech

- **Dictation** uses ThumbFree's models and engines. English is heard with the model `englishDictationModel` names:
  Standard, Parakeet 110M (the default); Accurate, Parakeet 0.6B; Live, Kroko, which streams; or Whisper, the
  commands' small.en. ThumbFree's models download once, in the background, into their own folders (or are used from
  ThumbFree's), and dictation uses small.en until they're ready. Their pieces are up to 30 s, as in ThumbFree;
  Whisper's are 14 s. Hindi + English uses its own Whisper models.
- **Type as I speak** (`liveTyping`, on by default) is ThumbFree's live typing, its `LiveTyping` rules unchanged:
  - A pause of 0.7 s ends a phrase, which is heard once more by the model that types (Kroko's session finishes its
    own phrases), and a phrase is typed once the next one has finished too, so "…actually 4 pm" and "scratch that"
    still change it. Nothing typed is ever taken back; lists and emails are typed whole at the end. The bubble shows
    the words not typed yet.
  - The text goes only into the box the dictation started in (same window, same focused element). If the focus
    moves, or typing fails, nothing more is typed and the rest goes to the Inbox as one note (the safety net, below;
    kept for "Copy the untyped text" without a board or while a password is being typed). Esc and pausing stop it;
    what's typed stays.
  - It's typed at the end, as before, when text is selected (it may be a rewrite instruction), when it starts the way
    a request to the idea board does (add, put, save, write, note or jot), in code editors and terminals (code
    casing runs across phrases), when the box can't be read, in the guide's practice boxes, and with the accurate
    Hindi + English model (its preview runs on the fast one), and where the focus isn't positively a text box but its
    text can be read (the end checks whether it went in). A dictation with nothing typed while it was spoken ends
    exactly as before, from the whole recording.
- **The safety net:** a dictation the dictation key can't put into a text box goes to the idea board's Inbox (source
  dictation, its words kept, so the board's AI suggests what it is; "remind me …" and a named list are honoured as
  ever), and the pill says so ("No text box, so I saved it to your Inbox: …"). Password boxes are still refused, and a
  dictation refused because a password is being typed (secure input) isn't filed; "paste last", the practice boxes and
  rewrites are unchanged. It covers:
  - Nothing that takes text has the focus (`AssistantFieldCheck.notText`). An app built on Chromium (Electron apps,
    browsers) says nothing has the focus until it's asked to describe its pages: `checkFocusedField` asks it
    (`wake`: AXManualAccessibility or AXEnhancedUserInterface) and checks again for up to 2.5 s; once its window is
    described, nothing focused, or the focus on its window or a pane that takes no text, is no text box. Elsewhere
    the focus on a window still gets the text (some terminals draw their own).
  - Typed, but it didn't go in: where the focus isn't positively a text box (an editable box, or a terminal's text:
    Terminal's AXTextArea can't be set but its value, length and cursor can be read, measured) and its text can be
    read, a fingerprint of it (length, selection, a hash of the value; never the text) is taken before typing and
    watched for 0.6 s after (`typingProbe`, `typingLanded`); unchanged, the dictation is filed. A focus whose text
    can't be read (a custom view, a window) is typed into as before and never filed, so nothing is saved twice; "paste
    last" has it.
  - The final pass heard nothing, or found no speech, but the live preview showed words: those are typed instead.
  - Typing threw (no permission to send keys, the pasteboard): the dictation is filed and the reason said. A typing
    goes line by line, so one that fails after its first lines went in says how many (`TypingInterrupted`), and only
    the lines after them are filed; "paste last" has all of it.
  - Type as I speak: no text box when it starts means nothing is typed as it's spoken (the end files it), and the
    words that couldn't be typed after it stopped go to the Inbox as one note: never words already typed (when the
    phrases changed after some were typed, only the phrases after those; with none, it's kept to copy as before).
- **"Hey Jarvis" and commands** start on whisper.cpp with the same `small.en` model and Silero filter as Windows, so the
  command measurements in
  [BENCHMARKS.md](https://github.com/shivam098/windows-voice-assistant/blob/main/docs/BENCHMARKS.md) carry over.
  Parakeet is compared with it on the same recordings before the first stable release.
- Listening for "Hey Jarvis" keeps the microphone on, so macOS shows its orange microphone dot. **Pause listening**
  turns the microphone off; Fn dictation still works while paused, as Ctrl+Win does on Windows.
- **Headphone press** (`HeadphonePress`, settings.json's `headphonePress`). Since macOS 14, a press of AirPods' stem or
  AirPods Max's Digital Crown (and some Beats) while an app uses their microphone is the "mute" gesture, handed to the
  app through AVAudioApplication's input-mute handler (macOS only), so music no longer plays or pauses. Jarvis
  registers the handler; with it registered macOS mutes nothing itself. The value it's called with can't be trusted:
  in the app every Digital Crown press came as "unmute" while unmuted (the probe, scripts/headphone-press-probe.swift,
  saw "mute"), and calls with no press come as the app's input starts or its audio route changes. So any call is a
  press except the echo of Jarvis setting its input back, a second call within 0.3 s, and calls within 1.5 s of audio
  starting or changing (`InputActivity`: the handler's registration, each start of the microphone's input and its
  device changes, Live Avatar's audio, any audio engine's configuration change, the default input or output
  changing). The handler always returns true (false makes macOS show "Cannot Control Mic"), and the app's input is set
  back to unmuted afterwards unless Jarvis is muted. `PlayPause` (the default): a press sends the ⏯ media key
  (NX_KEYTYPE_PLAY as a system-defined event) and nothing is muted. `MuteMicrophone`: each press toggles Jarvis's own
  mute, whatever the value: the host drops the microphone's samples and pauses listening while the microphone stays
  open, so the next press reaches it; resuming, the dictation key and Live Avatar end the mute. During a Live Avatar
  session the press doesn't mute (its own engine has the microphone). Each call is logged with its value, the app's
  and Core Audio's input mute and the time since the microphone started; never audio.
- **Listen with** (`MicrophoneSource`, settings.json's `listenWith`). `SelectedInput` (the default) is ThumbFreeMac's
  `AudioCapture` as it is, following the default input. `BuiltIn` gives `AudioCapture` its own input (`ChosenInput`):
  an input audio queue on the built-in microphone, so headphones keep their microphone free; choosing the device of
  AVAudioEngine's input node instead blocked the main thread for 3 to 6 seconds. The audio queue fills buffers made in
  advance on Core Audio's real-time thread and hands each full one (100 ms) to a serial queue, where the app's work
  runs, so none of it runs on the real-time thread. Any channel count works (multichannel interfaces and aggregate
  devices are averaged to mono, as `AudioCapture` does). With the lid
  closed (IOKit's AppleClamshellState) or no built-in microphone it uses the default input and says so, and it
  watches the devices, the default input and the lid to switch back. The Mac's default input and output never change.
- **Hold-to-talk** (`holdToTalkKey`: Right Command in a new install's settings.json; Off in a file from before it, so
  an update never turns it on; Right Shift, Right Control or Off): hold the key, say a
  command, let go, and it runs as a command addressed to Jarvis, with no wake word and no wait for the segmenter's
  pause; the recording is transcribed as the key goes up. Right Command because nothing in the app uses it (the
  dictation key is Fn or Right Option, the hotkeys ⌃⇧ chords) and every Mac keyboard has it; held with another key
  or a click it's the usual ⌘ shortcut. `HoldToTalkKeys` reads the keys from an event tap of its own
  (`HoldToTalkTap`, ThumbFreeMac's `HotkeyTap.SystemTap`), as `FnTapKeys` does the dictation key's: recording starts
  as the key goes down, so the first words aren't lost; another key, a click or Esc cancels it (a shortcut), as does a
  press under 0.3 s (a tap); with Secure Input on (a password box hides the other keys of a shortcut), a press never
  starts and a hold is cancelled at key-up, as `FnTapKeys` does. Until the hold is confirmed (0.3 s, no other key)
  nothing changes: a paused microphone isn't started, and with listening on the segmenter carries on as ever while the
  audio is also kept for the command. Once confirmed, the pill shows its "Listening, release to send" state (the level
  meter, and with Live preview on the words heard so far, `heardSoFar`, every 0.6 s), the microphone starts if it was paused, and the half-heard phrase is dropped. A hold
  recording past 17 s (15 s heard, plus a margin: its key-up may have been lost) is stopped and thrown away, the keys
  forget the press, and the pill says so. The recording is the dictation's (`capturing`), so the wake word isn't
  listened for meanwhile, Live Avatar's dictation gate covers it, and it works while listening is paused (paused
  again after) and during a Live Avatar session. One hold is one command: out of standby it's straight back to
  standby after it (unless the command started typing), so nothing overheard runs without the wake word, and the
  result stays in the pill and the notch's glass for its usual 6 seconds. While typing, a held command is read as if said after "Hey Jarvis".
- **Command recognition** (`commandRecognition`): Whisper (default), or the fast English model, Parakeet 110M
  (English dictation's Standard model, loaded once for both). It hears held commands and commands in the window after
  "Hey Jarvis"; the wake word, speech while typing, and commands while dictation is in Hindi + English stay on
  Whisper. Parakeet gives no token probabilities, so instead of the confidence gate an unscored transcript must match
  the command grammar to run as a fixed command, and reaches the AI brain only when plainly addressed (the wake word
  in the same breath, "Hey Jarvis" alone just before, or the held key), never from the follow-up window. A command
  that can't be taken back (`CommandKind.isIrreversible`: send, clear, delete, replace, scratch that, "yes", a
  numbered choice, a click, a key press such as "close tab", a rewrite, the board) outside a hold runs only once
  Whisper, hearing the same audio again, is sure of the same command (its confidence gate, and the same kind and
  argument); otherwise it's ignored as unclear. That re-check rather than requiring the wake word: it keeps Accurate's
  own gate for exactly these commands, two models must agree, so a mishearing doesn't run, and the awake window still
  works for them (it costs Whisper's 0.1 to 0.2 s, only then).
- **Timings**: one line per command, never words: `timing: speed=fast via=hold asr=parakeet end→text=…ms
  text→plan=…ms →done=…ms total=…ms` (`via=voice` adds the segmenter's `pause`).

## The Mac desktop layer

The porting guide's capability map is the plan. These are the points it leaves open:

- **Mac shortcuts:** ⌘C, ⌘V, ⌘X, ⌘Z, ⇧⌘Z, ⌘A and ⌘S for editing; ⌘T, ⌘W and ⌘R for tabs; ⌘[ and ⌘] for back and
  forward; ⌘↑ for the parent folder in Finder. "Maximize this window" zooms the window to fill the screen through
  Accessibility, instead of Win+Up. The built-in app list (`apps` in settings) gets Mac keys, and TextEdit, Notes and
  Safari join the apps that exist on both.
- **Finding apps:** the app bundles in `/Applications`, `/System/Applications` and `~/Applications`, by name and display
  name, instead of the Start menu. Misheard names are matched as on Windows.
- **Browser tabs:** Chrome, Edge, Brave and the other Chromium browsers describe their tab strips to Accessibility, as
  Firefox does. Their pages, and Electron apps', may be described only once an assistive app asks
  (`AXEnhancedUserInterface`, `AXManualAccessibility`): the host's ThumbFree reader asks each app that comes to the
  front, and a scan asks one the desktop hasn't asked yet; any scan within 2.5 s of the ask waits for the page. Chromium
  turns its page descriptions on 2 s after the last ask, and answers each ask with "no such attribute" while acting on
  it, so each browser is asked once. Safari's tabs come from AppleScript, which needs the Automation permission;
  it's asked for the first time Safari's tabs are wanted, and they're listed from then on.
- **Clicking by name and the numbers:** a scan walks the window's Accessibility tree, as UI Automation's `FindAll`
  does on Windows: the buttons, links, tabs, menu items, checkboxes, radio buttons, pop-up buttons and rows that are
  enabled, named and show (inside the window and every scroll area around them), at most 1,500. A click uses
  Accessibility's own actions (`AXPress`, `AXSelected`, `AXDisclosing`), as Windows uses UI Automation's patterns.
  Rows get a real click when it lands on them: a web chat list opens a chat only then, and Finder's sidebar goes to the
  folder only then (an app's row only when the click lands on the row or its text, never on a checkbox or button in
  it). Anything whose action the app refuses gets one too, only where the click lands in the window, which
  Accessibility's system-wide hit test says (the window server's list can't tell which windows let clicks through:
  the Dock's spans the screen). Jarvis's own pill, reminder cards and balloons cover what's under them, as on Windows.
  An action the app doesn't answer in time isn't followed by a click: the app may be doing it still (AppKit runs a
  pop-up button's menu inside the press). When no control inside the window matches, the app's menu bar
  (`kAXMenuBarAttribute`, skipping the Apple and app menus) is checked and invoked with `AXPress`, and included in the
  front window's screen summary for the AI brain ("Take Photo" in Photo Booth). Chained requests ("open Photo Booth
  and then capture the photo") open the app or site first and plan the rest on the live window, or re-scan once after
  opening an app; follow-up requests within 10 s of a command also reach the AI brain without repeating "Hey Jarvis".
  Settings offers Qwen3 4B (Standard) and Qwen3 8B (Large). The numbers and the click outline are a borderless panel
  above other
  windows that clicks go through, that never takes the focus, and that stays when Jarvis hides (closing its window
  hides the app), as the pill and the reminder cards do.
- **Showing what Jarvis does:** before a click, a press, focusing a box to type, a menu item, a link or a tab, the
  controller sends the control's rectangle and a caption (`onPointer`, a `PointerCue`: "Click “Don't Save”", "Type in
  “Subject”") and waits at most 150 ms (`pointerLead`, 120 ms in the app) so the pointer is landing as it acts.
  Commands that act with keys or move the focus without a control to resolve ("go to the address bar", "new tab",
  "start typing", Tab, the brain's ⌘F) send the keys first; another task then reads the focused element's frame
  (`focusedFrame`) every 40 ms for at most 250 ms and flies the pointer there once the focus has moved, unless it
  didn't move (except "go to the address bar" with the cursor there already), has no frame or is most of the window
  (a page). A follow sends its cue only while it's the latest (a locked generation): a later pointer, a failed or
  cancelled command or plan, Esc and pausing end it. Keys with nowhere to point (scrolling, closing a tab, back) show
  nothing, and the self-test leaves follows out of its output. The
  app's pointer is the logo's gold beacon flying 300 ms (eased out) from the pill along a thin teal tether, then a
  glowing box on the control and a glass caption under it, for 1.2 s; Reduce Motion skips the flight. It's a
  borderless, non-activating panel on the control's display, above other windows, that clicks go through
  (`ClickThroughWindows`, so the desktop's own clicks land past it). Accessibility's rectangles are points from the main
  display's top left, so they turn into AppKit's by the main display's height, on any display, Retina or not
  (`PointerGeometry`). "Where is …", "how do I …", "show me how to / where …", "point to …" and "show me the … button"
  (`PointGrammar`) find the control as a click would, the AI brain's plan too when the name isn't on screen, and only
  point (3 s); "show me" on its own still switches apps, tabs and the board's lists. A plan of the brain's, or
  chained commands, sends its steps as they're planned and run (`onSteps`): a small glass checklist beside the front
  window's top right corner (inside it when there's no room) with a spinner, ✓ and ✕, gone 2 s after the task ends.
  The pill names the phase in a word (`AssistantStatus.phase`, else the status's kind) and shows what was said; hold to
  talk will show "Listening, release to send" (`StatusPill.holdToTalk`) and stream its words (`showHeardSoFar`).
- **The AI brain's windows** (`listWindows`, `activateWindow`): the standard windows of the apps in the Dock, and of
  the app in front, front-most first with the one taking the keys first of all, at most 12, as on Windows. Minimized
  windows count, and a hidden app's too, as minimized; so does a window without a title, which Windows skips (a Mac
  app's only window can have none). macOS calls a minimized window, and every window of a hidden app, a dialog, as it
  calls an alert, so in a hidden app only a window that can be minimized counts. The list waits on apps, which
  Windows' doesn't: it asks them for 1.5 s, the app in front first, then by their front-most window on screen, so time
  running out cuts the back of the list, as Windows cuts it; it describes the windows until 3 s, inside the 4-second
  limit, and lists any it didn't reach with what's known. An app that doesn't answer isn't asked again. Bringing a
  window to the front unhides its app and restores it first.
- **Where it never types:** password fields and secure input, as everywhere. The brain's no-go places become Terminal
  and other terminals, Spotlight and Finder; in a browser it types only inside the page (an `AXWebArea` ancestor),
  never into the address bar.
- **Back and forward** (⌘[ and ⌘]) are pressed only in browsers and Finder: elsewhere those keys change the indent or
  list level (Notes, Mail, Pages, Xcode, VS Code), so the pill says "Back works in browsers and Finder."
- **What the desktop layer must supply** (the core's `JarvisDesktop`, settled in the core's reviews):
  - the app with the **keyboard focus** (the Accessibility focused application), by **bundle ID**: Spotlight,
    launchers and a notification's reply take the keys while another app stays in front, and localized or
    executable names vary;
  - the app's display name (`NSRunningApplication.localizedName`), since Mac window titles don't end in the app's
    name;
  - the window's **default button** (`AXDefaultButton`), because Return presses it whatever has the focus;
  - a chord presser for the core's Mac chords: letters typed by the current keyboard layout, `[` and `]`, "Delete" as
    ⌦ and "Backspace" as ⌫ (ThumbFreeMac's chord reader handles only the new-line keys), and F1 to F20: the core never
    asks for F21 to F24, which Macs don't have;
  - **typing with line breaks** as one call (`typeText(_:newLineKeys:)`), which every typing and the "new line" command
    use: under secure input (a password being typed, Terminal's Secure Keyboard Entry) nothing of it goes out, its
    line breaks included, while keys asked for by name ("press enter", the brain's keys) still do, as on Windows;
  - a **zoom** for the window in front (`zoom`): the brain's plans maximize with Win+Up, which no Mac key does.
- **The core's threading contract:** the app awaits each controller call before making the next, drops speech while
  the brain is running, and acts on `ControllerBusy` (a call that overlapped did nothing and says so).

## The AI brain

- llama.cpp build **b12483**, as on Windows: `llama-b12483-bin-macos-arm64.tar.gz` (17.2 MB, SHA-256 `a7e77443…`),
  and the same model file, `Qwen3-4B-Instruct-2507-Q4_0.gguf` (2.4 GB, SHA-256 `e0ba675d…`). Each is downloaded once,
  on request, and checked. Q4_0 was chosen for the Snapdragon's graphics chip; on Metal, Q4_K_M is measured against it
  with the brain's test requests before the first stable release (v0.1.0 is a test build), on a real Apple silicon Mac.
- It runs on 127.0.0.1 with a random port and key, unloads after an hour unused, and keeps every safety limit from the
  core: it acts only after "Hey Jarvis", asks for a **yes** before sending, deleting, buying, closing, opening a program
  or typing more than 200 characters, stops after 8 steps or 30 seconds, and **Esc** stops it at once.
- **The Mac's guardrails** (the core's `BrainPlatform.mac`, required by the desktop, with no fallback to Windows'):
  - Apps are matched by bundle ID: terminals, launchers (Spotlight, Raycast, Alfred, LaunchBar), script runners
    (Script Editor, Automator, Shortcuts), System Settings, Activity Monitor, Disk Utility, Keychain Access, Passwords,
    Finder and the login and password prompts are no-go places.
  - The prompt and plans still name keys as on Windows (the prompt is Windows' byte for byte, as measured). Each
    chord is translated to its Mac chord and judged as pressed: ⌘Space, ⌥⌘⎋, ⌘Q, ⇧⌘Q, ⌃⌘Q, Trash and screenshot
    chords are refused, and ⌘W asks. The core presses only the chord it judged. Win+Up (maximize) zooms the window in
    front instead; the other Win chords have no Mac key, and a Mac keyboard has no F21 to F24, so those are refused.
  - A "yes" is needed for Backspace outside a text box, "Force Quit", "Open Anyway", Mac program files (`.app`,
    `.command`, `.pkg`, …), and for Return when the window's default button sends, deletes or runs something, or
    can't be read.
  - A Mac version of the prompt and the key rules is measured with the brain's test requests in phase 5.
- Apple silicon first. Whether 8 GB Macs and Intel Macs run it usefully is measured before it's offered there.
- **The prompt cache.** Every plan's prompt starts with exactly the same turns, the system prompt and the four
  examples (`BrainPrompt.messages`); the screen and the request come last, so llama-server's prompt cache (one slot,
  `cache_prompt`) reads only them. The warm-up sends that prefix with a one-token reply; the server is started with
  `--slot-save-path brain/prompt-cache`, the warm-up saves the slot there, and the next start restores it (about 10
  ms, rather than 0.7 to 4 s of reading the prefix while the app starts). The file is named for the model, its size,
  llama.cpp's build and the prompt, so any change makes a new one. The warm-up then puts Live Avatar's chat
  instructions in the cache too (llama-server keeps both in memory). Measured with `BrainLatencyRealModelTests`
  (`JARVIS_REAL_BRAIN=1`).
- **Fast mode** (Settings › Speed, `AssistantSpeed`): the standard model (Qwen3 4B) even when Large is chosen, decided
  when the brain is made at launch (settings apply at a restart, so a model is never swapped mid-use), unless only
  Large is on the Mac or a model file is chosen in settings.json; a shorter screen (`ScreenSummary.Limits.fast`: four
  windows, the front one's items, ten at most, the menu bar only when the request names a menu); plans of at most
  160 tokens, with thinking off as always, and no second plan after a window opens; a 20-second plan limit; window
  waits capped at 2 seconds (`MacDesktop.windowWaitLimit`); and no hand-off of a failed avatar action to Copilot CLI:
  it says it couldn't, with a hint to switch to Accurate. Accurate is unchanged.

## Permissions

Microphone; **Accessibility** (to read and control other apps, and for the Fn key's tap); **Input Monitoring** only if
the Fn tap has to fall back to listening; and **Automation** for Safari, only if you use Safari tabs. The first-run
guide explains each one, like ThumbFree's.

## Testing

- **GitHub's macOS runners:** the ported unit tests on every change (the core's with a fake desktop, as on Windows),
  the app build, the desktop's integration tests in other apps, and the self-test's labs through the app: TextEdit, and
  the navigation acceptance tests
  ([acceptance-tests.md](https://github.com/shivam098/windows-voice-assistant/blob/main/docs/specs/acceptance-tests.md)
  N1–N9) on the same `tests/NavigationLab` pages in Chrome and Safari ([self-test.md](self-test.md)). A daily build
  catches a change in thumbfree-mac that breaks this app.
- **A real Mac:** the same NavigationLab runs, plus a checklist for the microphone, the permissions, the wake word, Fn
  and the brain: [testing.md](testing.md), which also says how to install a test build.

## Phases

| Phase | Done when | Status (November 2026) |
|---|---|---|
| 1. Board in Swift | The ported board tests pass on macOS CI. It needs nothing else, so it starts now | Done |
| 2. Core in Swift | The ported core tests pass on macOS CI, on ThumbFree's Swift core (thumbfree-mac phase 1) | Done: every C# core test is ported, the brain's controller tests also run with the Mac's rules, and differential runs matched the C# |
| 3. Desktop layer | Apps, windows, Accessibility scans, clicks, tabs, focus and shortcuts work in the NavigationLab pages on a real Mac | Done on GitHub's Mac: part 1 (apps, windows, keys, typing and focus), part 2 (navigation: scans and clicks, browser tabs, the numbers) and part 3 (the AI brain's window list and switching, so the Mac implements all 18 of the core's desktop requirements; the NavigationLab's acceptance tests N1–N9, with N10 and N16, pass through the app's self-test in Chrome and Safari, 33 checks each). The integration tests pass in Chrome, Edge, Safari, Finder, TextEdit and System Settings. The real-Mac checklist ([testing.md](testing.md)) is pending |
| 4. App | Menu bar, wake word and commands, the pill, Fn dictation (thumbfree-mac phases 2 and 3), the window and the idea board, reminders | Built: the menu bar, the pill, the reminder cards and the window (Home with its permissions card, the idea board, Settings and What you can say), drawn on CI and wired to the assistant; the App workflow checks that the app starts into them, and the self-test drives TextEdit, and the NavigationLab in Chrome and Safari, through it. The real-Mac checklist ([testing.md](testing.md)) is pending |
| 5. AI brain | The brain's test requests come out right as often as on Windows, on an Apple silicon Mac | Built, with its download, its supervisor and the window list it plans with. On GitHub's runners the bench got 21 of the 25 requests right (Windows: 22), but their Apple silicon runner has no graphics chip llama.cpp can use: the bench on a real Apple silicon Mac is pending, and so is the comparison of Q4_K_M with Q4_0 there, planned above before the first stable release (HANDOFF-mac.md section 8) |
| 6. Test builds and release | As for ThumbFree for Mac: a `.dmg` from CI, the real-Mac checklist, then Developer ID and notarization (the hardened runtime then needs the `com.apple.security.automation.apple-events` entitlement for Safari's tabs through AppleScript) | Test builds: the v0.1.0 pre-release, from the Release workflow (thumbfree-mac pinned, Xcode 16.4). The real-Mac checklist is pending; Developer ID and notarization need a paid Apple Developer account |
