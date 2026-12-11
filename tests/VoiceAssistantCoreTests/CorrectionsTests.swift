import XCTest
@testable import VoiceAssistantCore

/// Learning from corrections: which word of a dictation was fixed by hand (`Corrections.find`).
final class CorrectionsTests: XCTestCase {
    private func found(_ typed: String, _ before: String, _ now: String) -> String? {
        Corrections.find(typed: typed, before: before, now: now).map { "\($0.from) → \($0.to)" }
    }

    func testAWordWrittenAnotherWayWhereItWasTypedIsFound() {
        XCTAssertEqual(
            found("Deploy it on kubernetis today.", "", "Deploy it on Kubernetes today."), "kubernetis → Kubernetes")
        XCTAssertEqual(
            found(" push it to github.", "Then", "Then push it to GitHub. And more typed after."), "github → GitHub",
            "only its case, with text after it")
        XCTAssertEqual(found("Ask shivum.", "Notes:\r\n", "Notes:\nAsk Shivam."), "shivum → Shivam", "line ends")
        XCTAssertEqual(found("Ask shivam today.", "", "Ask Shivam today."), "shivam → Shivam", "a name's capital")
    }

    func testOtherChangesArentCorrections() {
        XCTAssertNil(found("Deploy it on kubernetis.", "", "Deploy it on kubernetis."), "nothing changed")
        XCTAssertNil(found("Meet on Monday at noon.", "", "Meet on Tuesday at noon."), "another word")
        XCTAssertNil(found("Deploy kubernetis to docker.", "", "Deploy Kubernetes to Docker."), "two words")
        XCTAssertNil(found("I want to go.", "", "I want too go."), "an ordinary word, not a name or jargon")
        XCTAssertNil(found("Ask shivum.", "Notes: ", "Draft: Ask Shivam."), "the text before changed")
        XCTAssertNil(found("Use kuber netes.", "", "Use Kubernetes."), "words joined")
        XCTAssertNil(
            found(" the meeting is at 5", "Sounds good", "Sounds good. The meeting is at 5"),
            "a capital for a sentence's first word")
        XCTAssertNil(found("Send the meeting notes.", "", "Send the meetings notes."), "an ending")
        XCTAssertNil(
            found(" the meeting is at 5", "Hi Tim", "Hi Tim\nThe meeting is at 5"), "a new line starts a sentence")
        XCTAssertNil(
            found("Ship it today the plan is set.", "", "Ship it today\nThe plan is set."), "a sentence split in two")
    }
}
