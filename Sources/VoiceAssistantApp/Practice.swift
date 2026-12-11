import Foundation
import VoiceAssistantCore

/// A practice box in the first-run guide that takes dictation itself (thumbfree-mac `PracticeTarget`): Voice Assistant
/// never types into its own windows.
public protocol PracticeTarget: AnyObject, Sendable {
    /// The box as smart formatting sees it: it takes line breaks, whether it's an email's body, and the text before
    /// the cursor. Any thread.
    var target: DictationTarget { get }

    /// The words so far while speaking; nil clears them. Any thread.
    func showLive(_ text: String?)

    /// The finished dictation, formatted and laid out for the box as `target` described it, with the space it needs
    /// before it. Any thread.
    func insert(_ text: String)
}

/// How a dictation reaches the guide's practice boxes (thumbfree-mac `PracticeHost`): when a dictation starts, the
/// host reads `active`, and if a practice box has the keyboard focus in the key window, the dictation goes to it and
/// to nothing else, even if the focus moves meanwhile. The box is held weakly, so a closed guide takes none.
public final class PracticeHost: @unchecked Sendable {
    private let lock = NSLock()
    private weak var target: PracticeTarget?

    public init() {}

    /// The practice box with the keyboard focus in the guide, or nil. Any thread.
    public var active: PracticeTarget? { lock.withLock { target } }

    public func setActive(_ box: PracticeTarget) {
        lock.withLock { target = box }
    }

    /// `box` stops taking dictation, if it was the one taking it.
    public func release(_ box: PracticeTarget) {
        lock.withLock {
            if target === box {
                target = nil
            }
        }
    }
}
