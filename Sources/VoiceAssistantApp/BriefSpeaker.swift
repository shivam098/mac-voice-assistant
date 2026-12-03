import AVFoundation
import Foundation

/// Says the daily brief aloud with the Mac's own voice (on the Mac, nothing online). A new brief stops the one being
/// said. Main thread only.
@MainActor
final class BriefSpeaker: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = BriefSpeaker()

    private let synthesizer = AVSpeechSynthesizer()
    private var said: (@MainActor () -> Void)?
    /// The utterance `said` waits for.
    private var current: ObjectIdentifier?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Says `text`; `said` runs once it's said (or stopped).
    func speak(_ text: String, said: @escaping @MainActor () -> Void) {
        finish()
        self.said = said
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        let utterance = AVSpeechUtterance(string: text)
        current = ObjectIdentifier(utterance)
        synthesizer.speak(utterance)
    }

    /// Runs what waits for the utterance being said (`of`: only if it's that one).
    private func finish(_ of: ObjectIdentifier? = nil) {
        guard of == nil || of == current else { return }
        let said = self.said
        self.said = nil
        current = nil
        said?()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.finish(id) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.finish(id) }
    }
}
