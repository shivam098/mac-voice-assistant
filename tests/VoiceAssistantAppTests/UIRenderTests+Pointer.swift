import AppKit
import SwiftUI
import VoiceAssistantCore
import XCTest
@testable import VoiceAssistantApp

/// What Jarvis shows of what it does (see `Renderer`): the pointer flying from the notch to a dialog's button, landing
/// with its box and caption (Light and Dark, and with Reduce motion), "show me" pointing at a text box; the notch's
/// state words with the "you said" line; and the checklist of a task's steps.
final class PointerRenderTests: XCTestCase {
    /// A 900 × 560 display with a notch at the top centre and a menu bar 24 points tall.
    private static let screen = CGRect(x: 0, y: 0, width: 900, height: 560)

    /// The dialog and its buttons, in Accessibility's coordinates.
    private static let dialog = ScreenRect(x: 220, y: 190, width: 460, height: 176)
    private static let dontSave = ScreenRect(x: 240, y: 318, width: 104, height: 28)
    private static let cancel = ScreenRect(x: 486, y: 318, width: 84, height: 28)
    private static let save = ScreenRect(x: 580, y: 318, width: 84, height: 28)
    private static let subject = ScreenRect(x: 300, y: 250, width: 360, height: 24)

    @MainActor
    private func render<V: View>(_ view: V, _ name: String, _ scheme: ColorScheme) async throws {
        let scene = view.environment(\.colorScheme, scheme)
        if #available(macOS 26, *) {
            // Screen capture now and then fails to start for a window just shown: once more.
            do {
                try await Renderer.renderGlassFixture(scene, name, scheme: scheme)
            } catch {
                try await Task.sleep(nanoseconds: 300_000_000)
                try await Renderer.renderGlassFixture(scene, name, scheme: scheme)
            }
        } else {
            Renderer.render(scene, name, dark: scheme == .dark)
        }
    }

    @MainActor
    func testThePointerFliesToTheButtonThenHoldsItsBoxAndCaption() async throws {
        let reduceMotion = Motion.reduceMotion
        Motion.reduceMotion = { true }
        defer { Motion.reduceMotion = reduceMotion }
        let flying = PointerTimeline(hold: 1.2, reduceMotion: false)
        let still = PointerTimeline(hold: 1.2, reduceMotion: true)
        let shows: [(String, ScreenRect, String, PointerTimeline, TimeInterval, ColorScheme)] = [
            ("pointer-1-leaving-the-notch", Self.dontSave, "Click “Don't Save”", flying, 0.04, .light),
            ("pointer-2-in-flight", Self.dontSave, "Click “Don't Save”", flying, 0.1, .light),
            ("pointer-3-landing", Self.dontSave, "Click “Don't Save”", flying, 0.3, .light),
            ("pointer-4-landed-box-and-caption", Self.dontSave, "Click “Don't Save”", flying, 0.8, .light),
            ("pointer-5-in-flight-dark", Self.dontSave, "Click “Don't Save”", flying, 0.12, .dark),
            ("pointer-6-landed-dark", Self.dontSave, "Click “Don't Save”", flying, 0.8, .dark),
            ("pointer-7-reduce-motion-box-and-caption-only", Self.dontSave, "Click “Don't Save”", still, 0.6, .light),
            ("pointer-8-show-me-a-text-box-dark", Self.subject, "Type in “Subject”",
             PointerTimeline(hold: 3, reduceMotion: false), 1.5, .dark),
        ]
        for (name, target, caption, timeline, time, scheme) in shows {
            try await render(Self.desktop(target, caption, timeline.frame(at: time), scheme: scheme), name, scheme)
        }
    }

    @MainActor
    func testTheNotchSaysWhatJarvisIsDoing() async throws {
        let reduceMotion = Motion.reduceMotion
        Motion.reduceMotion = { true }
        defer { Motion.reduceMotion = reduceMotion }
        func woke() -> StatusPill.Model {
            var model = StatusPill.Model(keyName: "Right Option", minimized: true)
            model.showMode(.standby)
            model.woke()
            return model
        }

        var hearing = woke()
        hearing.showMode(.command, activity: StatusPill.hearing)
        hearing.showHeardSoFar("where is the don't")
        var held = woke()
        held.showMode(.command, activity: StatusPill.holdToTalk)
        held.showInputLevel(0.7) { 0.5 }
        var thinking = woke()
        thinking.showStatus(AssistantStatus(
            mode: .command, kind: .info, message: "Thinking…", heard: "archive this and reply to Sam",
            phase: .thinking))
        var pointing = woke()
        pointing.showStatus(AssistantStatus(
            mode: .command, kind: .success, message: "Click “Don't Save” — I'm pointing at it.",
            heard: "where is don't save", phase: .pointing))
        var acting = woke()
        acting.showStatus(AssistantStatus(mode: .command, kind: .info, message: "Thinking…",
                                          heard: "close this without saving", phase: .thinking))
        acting.showPhase(.acting)
        var speaking = woke()
        speaking.showStatus(AssistantStatus(mode: .command, kind: .success, message: "Today: 2 reminders, 1 idea.",
                                            heard: "what's on today"))
        speaking.showPhase(.speaking)
        var done = woke()
        done.showStatus(AssistantStatus(mode: .command, kind: .success, message: "Clicked “Don't Save”.",
                                        heard: "close this without saving", place: "TextEdit"))
        var failed = woke()
        failed.showStatus(AssistantStatus(mode: .command, kind: .warning,
                                          message: "I couldn't find “publish” on this screen.",
                                          heard: "where is the publish button"))
        var confirming = woke()
        confirming.showPhase(.pointing)
        confirming.showStatus(AssistantStatus(
            mode: .command, kind: .warning, message: "“Delete draft” can't be undone. Say “yes” to click it, or “no”.",
            heard: "click delete draft", phase: .confirming))
        let states: [(String, StatusPill.Model, ColorScheme)] = [
            ("notch-state-1-listening-words-so-far", hearing, .light),
            ("notch-state-2-listening-release-to-send", held, .dark),
            ("notch-state-3-thinking", thinking, .light),
            ("notch-state-4-pointing", pointing, .dark),
            ("notch-state-5-acting", acting, .light),
            ("notch-state-6-speaking", speaking, .dark),
            ("notch-state-7-done", done, .light),
            ("notch-state-8-couldnt", failed, .dark),
            ("notch-state-9-say-yes", confirming, .light),
            ("notch-state-9-say-yes-dark", confirming, .dark),
        ]
        for (name, model, scheme) in states {
            try await render(Self.notchScene(model), name, scheme)
        }
    }

    @MainActor
    func testTheChecklistOfATasksSteps() async throws {
        let reduceMotion = Motion.reduceMotion
        Motion.reduceMotion = { true }
        defer { Motion.reduceMotion = reduceMotion }
        let titles = ["Switch to “Mail”", "Click “Archive”", "Click “Reply”", "Type “Thanks, see you Friday!”"]
        func checklist(_ states: [TaskStep.State], finished: Bool = false) -> StepChecklist {
            StepChecklist(steps: zip(titles, states).map { TaskStep($0.0, $0.1) }, finished: finished)
        }

        let lists: [(String, StepChecklist, ColorScheme)] = [
            ("steps-1-planned", checklist([.pending, .pending, .pending, .pending]), .light),
            ("steps-2-running", checklist([.done, .running, .pending, .pending]), .light),
            ("steps-3-running-dark", checklist([.done, .done, .running, .pending]), .dark),
            ("steps-4-failed", checklist([.done, .done, .failed, .pending], finished: true), .light),
            ("steps-5-waiting-for-yes-dark", checklist([.done, .done, .done, .waiting], finished: true), .dark),
            ("steps-6-done", checklist([.done, .done, .done, .done], finished: true), .light),
        ]
        for (name, list, scheme) in lists {
            let scene = StepChecklistView(checklist: list)
                .padding(28)
                .background(Self.wallpaper)
            try await render(scene, name, scheme)
        }
    }

    // MARK: Scenes

    private static var wallpaper: some View {
        LinearGradient(colors: [Color(red: 0.18, green: 0.28, blue: 0.48), Color(red: 0.69, green: 0.53, blue: 0.57)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    /// The glass notch as the app shows it under a camera cutout.
    @MainActor
    private static func notchScene(_ model: StatusPill.Model) -> some View {
        let layout = WakeNotchLayout(screen: CGRect(x: 0, y: 0, width: 520, height: 200), visibleTop: 168,
                                     topInset: 32, left: CGRect(x: 0, y: 168, width: 167.5, height: 32),
                                     right: CGRect(x: 352.5, y: 168, width: 167.5, height: 32))
        return VStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 8).fill(.black).frame(width: layout.neckWidth, height: 40)
                .frame(height: 32, alignment: .bottom).clipped()
            StatusPill.Content(model: model, surface: model.surface(glassEnabled: true, canWake: true),
                               neckWidth: layout.neckWidth, widthLimit: layout.widthLimit,
                               languageHelp: "", wake: {}, minimize: {}, pause: {})
        }
        .frame(width: 520, height: 160, alignment: .top)
        .background(wallpaper)
    }

    /// The display: a TextEdit-like window asking to save, the notch's pill acting, and the pointer's panel where the
    /// app puts it.
    @MainActor
    private static func desktop(
        _ target: ScreenRect, _ caption: String, _ frame: PointerTimeline.Frame, scheme: ColorScheme
    ) -> some View {
        let captionSize = NSHostingController(rootView: PointerCaption(text: caption).environment(\.colorScheme, scheme))
            .sizeThatFits(in: CGSize(width: 10_000, height: 10_000))
        let visible = CGRect(x: 0, y: 0, width: screen.width, height: screen.height - 24)
        var pill = StatusPill.Model(keyName: "Right Option", minimized: true)
        pill.showMode(.standby)
        pill.woke()
        pill.showStatus(AssistantStatus(mode: .command, kind: .info, message: "",
                                        heard: target == subject ? "where do I type the subject" : "close this without saving"))
        pill.showPhase(target == subject ? .pointing : .acting)
        let layout = WakeNotchLayout(screen: screen, visibleTop: screen.maxY - 24, topInset: 32,
                                     left: CGRect(x: 0, y: 528, width: 357.5, height: 32),
                                     right: CGRect(x: 542.5, y: 528, width: 357.5, height: 32))
        let content = StatusPill.Content(model: pill, surface: .glass, neckWidth: layout.neckWidth,
                                         widthLimit: layout.widthLimit, languageHelp: "", wake: {}, minimize: {},
                                         pause: {})
        let pillHeight = NSHostingController(rootView: content).sizeThatFits(in: CGSize(width: 900, height: 900)).height
        // As the app: from the middle of the pill's lower edge.
        let origin = CGPoint(x: layout.anchor.x, y: screen.maxY - 32 - pillHeight + 6)
        let geometry = PointerGeometry(
            target: target, captionSize: captionSize, screens: [screen], visibleFrames: [visible], origin: origin)!
        let panel = geometry.panelFrame
        return ZStack(alignment: .topLeading) {
            wallpaper
            Rectangle().fill(.black.opacity(0.25)).frame(width: screen.width, height: 32)
            MockDialog(withSubject: target == subject)
                .frame(width: dialog.width, height: dialog.height)
                .offset(x: dialog.x, y: dialog.y)
            VStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 8).fill(.black).frame(width: layout.neckWidth, height: 40)
                    .frame(height: 32, alignment: .bottom).clipped()
                content
            }
            .frame(width: screen.width)
            PointerScene(geometry: geometry, caption: caption, frame: frame)
                .offset(x: panel.minX, y: screen.maxY - panel.maxY)
        }
        .frame(width: screen.width, height: screen.height, alignment: .topLeading)
        .clipped()
    }

    /// A save sheet, its buttons where `dontSave`, `cancel` and `save` say; with `withSubject`, a mail form's Subject.
    private struct MockDialog: View {
        let withSubject: Bool

        var body: some View {
            let origin = dialog
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .windowBackgroundColor))
                    .shadow(color: .black.opacity(0.3), radius: 18, y: 8)
                VStack(alignment: .leading, spacing: 6) {
                    Text(withSubject ? "New Message" : "Do you want to keep the changes you made to “Notes”?")
                        .font(.system(size: 13, weight: .semibold))
                    Text(withSubject ? "To: Sam" : "Your changes will be lost if you don't save them.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .padding(20)
                if withSubject {
                    field("Subject", subject, origin)
                } else {
                    button("Don't Save", dontSave, origin, prominent: false)
                    button("Cancel", cancel, origin, prominent: false)
                    button("Save", save, origin, prominent: true)
                }
            }
        }

        private func button(_ title: String, _ rect: ScreenRect, _ origin: ScreenRect, prominent: Bool) -> some View {
            Text(title)
                .font(.system(size: 13, weight: prominent ? .semibold : .regular))
                .foregroundStyle(prominent ? Color.white : .primary)
                .frame(width: rect.width, height: rect.height)
                .background {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(prominent ? Color.accentColor : Color.primary.opacity(0.08))
                }
                .offset(x: rect.x - origin.x, y: rect.y - origin.y)
        }

        private func field(_ label: String, _ rect: ScreenRect, _ origin: ScreenRect) -> some View {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.2))
                Text(label).font(.system(size: 12)).foregroundStyle(.tertiary).padding(.leading, 8)
            }
            .frame(width: rect.width, height: rect.height)
            .offset(x: rect.x - origin.x, y: rect.y - origin.y)
        }
    }
}
