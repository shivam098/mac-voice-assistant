import AppKit
import SwiftUI
import ThumbFreeCore
import VoiceAssistantCore

/// A text box in the first-run guide that takes dictation directly (thumbfree-windows `PracticeBox`): while it has the
/// keyboard focus in the key window it's `PracticeHost.active`, and the host gives it the words as they're heard and
/// the finished text, laid out as a real box of its kind would get it. Typing in it works as in any text box.
@MainActor
public final class PracticeBox: ObservableObject, PracticeTarget {
    /// The box's text, as dictated and edited.
    @Published public private(set) var text = ""

    /// The words heard so far while a dictation into the box records; nil when there are none.
    @Published public private(set) var live: String?

    /// An email's body: a greeting or a sign-off alone is enough for email layout.
    public let email: Bool

    private let practice: PracticeHost
    private let shape: Locked<DictationTarget>
    fileprivate weak var editor: PracticeTextView?

    public init(email: Bool, practice: PracticeHost) {
        self.email = email
        self.practice = practice
        shape = Locked(DictationTarget(multiLine: true, textBefore: "", email: email))
    }

    // MARK: PracticeTarget (any thread)

    public nonisolated var target: DictationTarget { shape.value }

    public nonisolated func showLive(_ text: String?) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.live = text.flatMap { DotNet.isNullOrWhiteSpace($0) ? nil : $0 }
            }
        }
    }

    public nonisolated func insert(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.insertNow(text) }
        }
    }

    // MARK: The box

    /// Puts `text` where the cursor is, replacing a selection, as typing would (it can be undone); at the end when the
    /// box isn't on the screen.
    func insertNow(_ text: String) {
        live = nil
        guard !text.isEmpty else { return }
        if let editor {
            editor.insertText(text, replacementRange: editor.selectedRange())
            return
        }

        let all = self.text + text
        edited(all, caret: all.utf16.count)
    }

    /// The text changed or the cursor moved (`caret` in UTF-16): the text before the cursor is what the next
    /// dictation is laid out after.
    func edited(_ text: String, caret: Int) {
        if self.text != text {
            self.text = text
        }

        let utf16 = text.utf16
        let end = utf16.index(utf16.startIndex, offsetBy: min(max(caret, 0), utf16.count))
        let before = String(utf16[..<end]) ?? text
        shape.value = DictationTarget(multiLine: true, textBefore: before, email: email)
    }

    /// The box has the keyboard focus in the key window (dictation goes to it), or not.
    func takesDictation(_ on: Bool) {
        if on {
            practice.setActive(self)
        } else {
            practice.release(self)
        }
    }

    /// Stops taking dictation and forgets what was said: the guide moved to another step, or closed.
    func reset() {
        practice.release(self)
        live = nil
        if let editor {
            editor.string = ""
        }

        edited("", caret: 0)
    }

    /// Shows a finished result without dictating (the guide's renders).
    func simulate(_ result: String) {
        if let editor {
            editor.string = result
        }

        edited(result, caret: result.utf16.count)
    }
}

/// The practice box on the screen: an AppKit text view (SwiftUI's has no cursor to insert at on macOS 13), plain text,
/// with what's heard so far under it.
struct PracticeEditor: View {
    @ObservedObject var box: PracticeBox
    let placeholder: String
    let lines: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PracticeTextArea(box: box, placeholder: placeholder)
                .frame(height: CGFloat(lines) * 19 + 18)
                .overlay(alignment: .topLeading) {
                    if box.text.isEmpty {
                        Text(verbatim: placeholder)
                            .font(.system(size: 14))
                            .foregroundStyle(.tertiary)
                            .padding(EdgeInsets(top: 8, leading: 11, bottom: 0, trailing: 0))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor)))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor)))
            if let live = box.live {
                Text(verbatim: "Hearing: " + live)
                    .font(.callout.italic())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }
}

/// `PracticeTextView` in a scroll view.
private struct PracticeTextArea: NSViewRepresentable {
    let box: PracticeBox
    let placeholder: String

    func makeCoordinator() -> Coordinator { Coordinator(box: box) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let text = PracticeTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 80))
        text.box = box
        text.isRichText = false
        text.importsGraphics = false
        text.allowsUndo = true
        text.drawsBackground = false
        text.font = .systemFont(ofSize: 14)
        text.textColor = .textColor
        text.textContainerInset = NSSize(width: 6, height: 8)
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.string = box.text
        text.setAccessibilityLabel(placeholder)
        text.delegate = context.coordinator
        scroll.documentView = text
        box.editor = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        (scroll.documentView as? PracticeTextView)?.detach()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        let box: PracticeBox

        init(box: PracticeBox) {
            self.box = box
        }

        func textDidChange(_ notification: Notification) {
            guard let text = notification.object as? NSTextView else { return }
            box.edited(text.string, caret: text.selectedRange().location)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let text = notification.object as? NSTextView else { return }
            box.edited(text.string, caret: text.selectedRange().location)
        }
    }
}

/// The practice box's text view: it tells the box when it has the keyboard focus in the key window, which is when a
/// dictation goes to it.
final class PracticeTextView: NSTextView {
    weak var box: PracticeBox?
    private var observers: [NSObjectProtocol] = []

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        // The window makes it the first responder only once this returns.
        if became {
            box?.takesDictation(window?.isKeyWindow == true)
        }

        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            box?.takesDictation(false)
        }

        return resigned
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopObserving()
        if let window {
            let center = NotificationCenter.default
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                observers.append(
                    center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.update() }
                    })
            }
        }

        update()
    }

    /// The view is going: it takes no more dictation.
    func detach() {
        stopObserving()
        box?.takesDictation(false)
    }

    private func update() {
        box?.takesDictation(window?.isKeyWindow == true && window?.firstResponder === self)
    }

    private func stopObserving() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }

        observers = []
    }
}
