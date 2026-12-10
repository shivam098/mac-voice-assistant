import AppKit
import VoiceAssistantCore
import XCTest
@testable import VoiceAssistantApp

/// The pointer's and the checklist's placement as pure functions: Accessibility's coordinates (y down from the main
/// display's top) in AppKit's (y up from its bottom), which display they go on, where the caption and the checklist
/// sit, and the pointer's timing with and without Reduce motion.
final class PointerOverlayTests: XCTestCase {
    /// A 1440 × 900 main display, a 1920 × 1080 one to its right (lower by 180 points) and one above it.
    private let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let right = CGRect(x: 1440, y: -180, width: 1920, height: 1080)
    private let above = CGRect(x: 0, y: 900, width: 1920, height: 1080)
    private var screens: [CGRect] { [main, right, above] }
    private var visible: [CGRect] {
        [CGRect(x: 0, y: 70, width: 1440, height: 800), CGRect(x: 1440, y: -180, width: 1920, height: 1055), above]
    }

    private let notch = CGPoint(x: 720, y: 868)
    /// The pill's lower edge, where the pointer starts.
    private let pill = CGPoint(x: 720, y: 820)

    func testAccessibilityRectanglesTurnIntoAppKitOnes() {
        XCTAssertEqual(
            PointerGeometry.appKitRect(ScreenRect(x: 100, y: 50, width: 80, height: 20), mainTop: 900),
            CGRect(x: 100, y: 830, width: 80, height: 20))
        // Above the main display, Accessibility's y is negative.
        XCTAssertEqual(
            PointerGeometry.appKitRect(ScreenRect(x: 100, y: -500, width: 80, height: 30), mainTop: 900),
            CGRect(x: 100, y: 1370, width: 80, height: 30))
    }

    func testThePointerGoesOnTheDisplayHoldingTheControl() {
        func index(_ x: Double, _ y: Double, _ width: Double = 100, _ height: Double = 30) -> Int? {
            PointerGeometry.screenIndex(
                for: PointerGeometry.appKitRect(ScreenRect(x: x, y: y, width: width, height: height), mainTop: 900),
                in: screens)
        }

        XCTAssertEqual(index(300, 400), 0)
        XCTAssertEqual(index(2000, 300), 1)
        XCTAssertEqual(index(100, -500), 2)
        XCTAssertEqual(index(1400, 400, 60), 0, "straddling two displays: where its centre is")
        XCTAssertEqual(index(1420, 400, 100), 1)
        XCTAssertNil(index(-5000, 400))
    }

    func testTheBoxIsOnTheControlAndThePointerStartsAtThePill() throws {
        let target = ScreenRect(x: 300, y: 400, width: 120, height: 30)
        let geometry = try XCTUnwrap(PointerGeometry(
            target: target, captionSize: CGSize(width: 140, height: 28), screens: screens, visibleFrames: visible,
            origin: pill))
        XCTAssertEqual(geometry.screen, main)

        // Back in AppKit's coordinates, the box is the control with 4 points around it.
        let panel = geometry.panelFrame
        let box = CGRect(x: panel.minX + geometry.box.minX, y: panel.maxY - geometry.box.maxY,
                         width: geometry.box.width, height: geometry.box.height)
        XCTAssertEqual(box, CGRect(x: 296, y: 466, width: 128, height: 38))
        XCTAssertEqual(CGPoint(x: panel.minX + geometry.start.x, y: panel.maxY - geometry.start.y), pill)
        XCTAssertTrue(main.contains(panel))
        XCTAssertGreaterThan(geometry.caption.minY, geometry.box.maxY, "the caption is below the box")
        XCTAssertLessThan(geometry.caption.minX, geometry.end.x, "under the pointer")
        XCTAssertEqual(geometry.point(at: 0), geometry.start)
        XCTAssertEqual(geometry.point(at: 1), geometry.end)
        XCTAssertTrue(geometry.box.insetBy(dx: -1, dy: -1).contains(geometry.end), "it lands on the box")
    }

    func testOnAnotherDisplayThePointerStartsAtItsTop() throws {
        let geometry = try XCTUnwrap(PointerGeometry(
            target: ScreenRect(x: 2000, y: 300, width: 100, height: 30), captionSize: CGSize(width: 120, height: 28),
            screens: screens, visibleFrames: visible, origin: pill))
        XCTAssertEqual(geometry.screen, right)
        let panel = geometry.panelFrame
        XCTAssertTrue(right.contains(panel))
        XCTAssertEqual(CGPoint(x: panel.minX + geometry.start.x, y: panel.maxY - geometry.start.y),
                       CGPoint(x: right.midX, y: visible[1].maxY - 8))
    }

    func testTheCaptionGoesUnderThePointerElseAboveOrBeside() {
        let area = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let size = CGSize(width: 150, height: 28)
        let button = CGRect(x: 300, y: 400, width: 120, height: 30)
        XCTAssertEqual(PointerGeometry.placeCaption(size, beside: button, within: area),
                       CGRect(x: 392, y: 362, width: 150, height: 28), "below, from just left of where it lands")
        let atTheBottom = PointerGeometry.placeCaption(size, beside: CGRect(x: 300, y: 10, width: 120, height: 30),
                                                       within: area)
        XCTAssertEqual(atTheBottom.minY, 50, "above")
        let nearRight = PointerGeometry.placeCaption(size, beside: CGRect(x: 900, y: 400, width: 80, height: 30),
                                                     within: area)
        XCTAssertEqual(nearRight.maxX, 890)
        let wide = PointerGeometry.placeCaption(size, beside: CGRect(x: 60, y: 400, width: 880, height: 30),
                                                within: area)
        XCTAssertEqual(wide.maxY, 390, "below the box")
        XCTAssertTrue(area.contains(wide))
    }

    func testNothingIsDrawnForAControlWithoutAPlace() {
        XCTAssertNil(PointerGeometry(
            target: ScreenRect(x: 10, y: 10, width: 0, height: 0), captionSize: .zero, screens: screens,
            visibleFrames: visible, origin: pill))
    }

    func testThePointerFliesThenTheBoxHoldsThenAllFades() {
        let timeline = PointerTimeline(hold: 1.2, reduceMotion: false)
        XCTAssertEqual(timeline.frame(at: 0).progress, 0)
        XCTAssertEqual(timeline.frame(at: 0).boxOpacity, 0)
        XCTAssertGreaterThan(timeline.frame(at: 0.15).progress, 0.8, "eased out: nearly there when the click goes")
        XCTAssertEqual(timeline.frame(at: PointerTimeline.flightTime).progress, 1)
        XCTAssertEqual(timeline.frame(at: 1).boxOpacity, 1)
        XCTAssertEqual(timeline.frame(at: 1).boxScale, 1)
        XCTAssertEqual(timeline.frame(at: 1).pointerOpacity, 1)
        XCTAssertEqual(timeline.duration, 0.3 + 1.2 + 0.3, accuracy: 0.001)
        XCTAssertEqual(timeline.frame(at: timeline.duration).boxOpacity, 0)
        XCTAssertEqual(timeline.frame(at: timeline.duration).pointerOpacity, 0)
        XCTAssertLessThanOrEqual(PointerTimeline.flightTime, 0.35)
    }

    func testWithReduceMotionTheBoxAndCaptionOnlyFadeIn() {
        let timeline = PointerTimeline(hold: 3, reduceMotion: true)
        XCTAssertEqual(timeline.frame(at: 0).pointerOpacity, 0)
        XCTAssertEqual(timeline.frame(at: 0.5).pointerOpacity, 0)
        XCTAssertEqual(timeline.frame(at: 0.5).boxOpacity, 1)
        XCTAssertEqual(timeline.frame(at: 0.05).boxScale, 1, "no growing either")
        XCTAssertLessThan(timeline.frame(at: 0.05).boxOpacity, 1)
        XCTAssertEqual(timeline.duration, 3.3, accuracy: 0.001)
    }

    func testTheSameControlIsKnownByItsBounds() {
        let shown = ScreenRect(x: 100, y: 100, width: 100, height: 30)
        XCTAssertTrue(PointerGeometry.sameControl(shown, ScreenRect(x: 102, y: 101, width: 100, height: 30)))
        XCTAssertFalse(PointerGeometry.sameControl(shown, ScreenRect(x: 180, y: 100, width: 100, height: 30)))
    }

    func testTheChecklistSitsBesideTheFrontWindow() throws {
        let size = CGSize(width: 220, height: 120)
        // Room to the right of the window: outside its top right corner.
        let beside = try XCTUnwrap(StepChecklistPlacement.frame(
            size, window: ScreenRect(x: 100, y: 100, width: 800, height: 500), screens: screens,
            visibleFrames: visible, notch: notch))
        XCTAssertEqual(beside, CGRect(x: 910, y: 680, width: 220, height: 120))

        // A window filling its display: inside, below the title bar.
        let inside = try XCTUnwrap(StepChecklistPlacement.frame(
            size, window: ScreenRect(x: 0, y: 30, width: 1440, height: 800), screens: screens,
            visibleFrames: visible, notch: notch))
        XCTAssertEqual(inside.maxX, 1430)
        XCTAssertEqual(inside.maxY, 870 - StepChecklistPlacement.titleBar)

        // No window: the top right of the notch's display.
        let corner = try XCTUnwrap(StepChecklistPlacement.frame(
            size, window: nil, screens: screens, visibleFrames: visible, notch: notch))
        XCTAssertEqual(corner, CGRect(x: 1210, y: 740, width: 220, height: 120))

        // On another display.
        let far = try XCTUnwrap(StepChecklistPlacement.frame(
            size, window: ScreenRect(x: 1500, y: 200, width: 600, height: 400), screens: screens,
            visibleFrames: visible, notch: notch))
        XCTAssertTrue(visible[1].contains(far))
    }
}
