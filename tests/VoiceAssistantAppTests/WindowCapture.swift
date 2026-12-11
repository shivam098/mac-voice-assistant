import AppKit
import ScreenCaptureKit
import XCTest

/// What the compositor draws for one of this test's own windows: system materials such as the sidebar's (Liquid Glass
/// on macOS 26 and later), which `Renderer`'s cached drawing can't show. The window goes behind the other windows
/// without activating anything, and only that window is read, never the rest of the display. Saved into
/// UI_RENDER_DIR like `Renderer`'s pictures.
@MainActor
enum WindowCapture {
    @available(macOS 14.4, *)
    static func save(_ window: NSWindow, _ name: String, settle: TimeInterval = 0.4) async throws {
        guard let folder = Renderer.folder else { return }
        let screen = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        window.setFrameOrigin(CGPoint(x: screen.minX + 8, y: screen.minY + 8))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        try await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000))
        window.displayIfNeeded()
        CATransaction.flush()
        let content = try await SCShareableContent.currentProcess
        let own = try XCTUnwrap(content.windows.first { Int($0.windowID) == window.windowNumber }, name)
        let filter = SCContentFilter(desktopIndependentWindow: own)
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width * CGFloat(filter.pointPixelScale))
        config.height = Int(window.frame.height * CGFloat(filter.pointPixelScale))
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let bitmap = NSBitmapImageRep(cgImage: image)
        XCTAssertFalse(Renderer.isBlank(bitmap), "\(name) drew nothing")
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }
}
