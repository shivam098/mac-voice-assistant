import AppKit
import SwiftUI
import VoiceAssistantCore

/// The first-run guide's window (thumbfree-windows `GuideWindow`): one size, centred, in the Mac's appearance, with the
/// content reaching up under its title bar as the main window's does. Closing it counts as done. Back in front (from
/// System Settings, say), it reads again what macOS allows.
@MainActor
public final class GuideWindow: NSObject, NSWindowDelegate {
    public static let size = CGSize(width: 760, height: 680)

    public let model: GuideModel
    private let window: NSWindow
    private let closed: @MainActor () -> Void

    /// - Parameter closed: The window closed, after Finish or Skip or by its close button.
    public init(model: GuideModel, closed: @escaping @MainActor () -> Void) {
        self.model = model
        self.closed = closed
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: true)
        window.title = "Welcome to Voice Assistant"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.backgroundColor = .windowBackgroundColor
        window.contentView = NSHostingView(rootView: GuideView(model: model))
        self.window = window
        super.init()
        window.delegate = self
        window.center()
    }

    public var isVisible: Bool { window.isVisible }

    /// Shows it and brings it forward, as `MainWindow.bring` does.
    public func bring() {
        model.refreshPermissions()
        if NSApp.isHidden {
            NSApp.unhide(nil)
        }

        if window.isMiniaturized {
            window.deminiaturize(nil)
        }

        if #available(macOS 14, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }

        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    /// Takes it off the screen (Finish, Skip).
    public func close() {
        window.close()
    }

    public func windowWillClose(_ notification: Notification) {
        model.closed()
        closed()
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        model.refreshPermissions()
    }
}

/// The guide as the app's UI uses it: `GuideWindow` in the app, a fake in tests. The host's events reach it as they
/// reach the window.
@MainActor
protocol GuideShowing: AnyObject {
    var isVisible: Bool { get }
    func bring()
    func close()
    func showActivity(_ activity: AssistantActivity)
    func showStatus(_ update: AssistantStatus)
    func woke()
    func setDictationLanguage(hinglish: Bool, accurate: Bool)
    func refreshPermissions()
}

extension GuideWindow: GuideShowing {
    func showActivity(_ activity: AssistantActivity) {
        model.showActivity(activity)
    }

    func showStatus(_ update: AssistantStatus) {
        model.showStatus(update)
    }

    func woke() {
        model.woke()
    }

    func setDictationLanguage(hinglish: Bool, accurate: Bool) {
        model.setDictationLanguage(hinglish: hinglish, accurate: accurate)
    }

    func refreshPermissions() {
        model.refreshPermissions()
    }
}
