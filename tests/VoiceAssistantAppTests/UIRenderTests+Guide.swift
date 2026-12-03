import AppKit
import SwiftUI
import ThumbFreeMac
import VoiceAssistantCore
import XCTest
@testable import VoiceAssistantApp

/// The first-run guide's steps (see `Renderer`), at the window's size, in Light and some in Dark: the permissions still
/// to give, the speech model downloading, and the practice boxes with what a dictation put in them.
extension UIRenderTests {
    @MainActor
    func testTheFirstRunGuide() {
        Self.withoutMotion {
            let system = PagePermissionSystem()
            system.accessibility = false
            system.postEvents = false
            system.listen = false
            let guide = GuideRig(ready: false, permissions: Permissions(system: system))
            let model: GuideModel = guide.model
            model.tryBox.simulate("Hello from my Mac. This is my first dictation.")
            model.emailBox.simulate(GuideModel.laidOut(GuideModel.Texts.emailHeard, email: true))
            model.listBox.simulate(GuideModel.laidOut(GuideModel.Texts.listToSay, email: false))
            model.showActivity(AssistantActivity(mode: .standby, label: "Downloading speech model… 42%"))
            model.chooseProfession("Developer")
            guide.assistant.answer(["GitHub", "GitHub Copilot", "pull request", "Kubernetes", "Docker", "API", "JSON"])
            for step in GuideModel.Step.allCases {
                model.go(step)
                if step == .heyJarvis {
                    model.woke()
                }

                Self.renderGuide(model, "guide-\(step.rawValue + 1)-\(step)", dark: false)
                if [.welcome, .email, .history].contains(step) {
                    Self.renderGuide(model, "guide-\(step.rawValue + 1)-\(step)-dark", dark: true)
                }
            }
        }
    }

    @MainActor
    private static func renderGuide(_ model: GuideModel, _ name: String, dark: Bool) {
        let view = NSHostingView(rootView: GuideView(model: model).background(Color(nsColor: .windowBackgroundColor)))
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        Renderer.render(view, size: GuideWindow.size, name)
    }
}
