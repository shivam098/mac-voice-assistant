import AppKit
import SwiftUI

/// Non-activating floating desktop companion window (`FloatingPanel`) so Jarvis's live 3D Human or Photorealistic Face
/// stays visible across Spaces and full-screen apps without stealing keyboard focus.
@MainActor
public final class AvatarCompanionPanel {
    public static let panelSize = CGSize(width: 268, height: 332)

    public var onExpandWindow: (@MainActor () -> Void)?

    private let model: AvatarModel
    private var panel: FloatingPanel?
    private var visible = false

    public init(model: AvatarModel, onExpandWindow: (@MainActor () -> Void)? = nil) {
        self.model = model
        self.onExpandWindow = onExpandWindow
    }

    public var isVisible: Bool { visible }

    public func setVisible(_ show: Bool) {
        guard show != visible else { return }
        visible = show
        if show {
            let activePanel = ensurePanel()
            positionBottomRightIfNeeded(activePanel)
            activePanel.orderFrontRegardless()
            activePanel.fadeIn(milliseconds: 180)
        } else if let activePanel = panel {
            activePanel.fadeOut(milliseconds: 140) { [weak activePanel] in
                activePanel?.orderOut(nil)
            }
        }
    }

    public func close() {
        visible = false
        panel?.orderOut(nil)
    }

    private func ensurePanel() -> FloatingPanel {
        if let existing = panel {
            return existing
        }
        let root = AvatarCompanionView(
            model: model,
            onExpand: { [weak self] in self?.onExpandWindow?() },
            onClose: { [weak model] in model?.setFloatingCompanion(false) })
        let host = FirstClickHostingView(rootView: root)
        let created = FloatingPanel.make(host)
        created.isMovableByWindowBackground = true
        self.panel = created
        return created
    }

    private func positionBottomRightIfNeeded(_ activePanel: FloatingPanel) {
        let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(
            x: visibleFrame.maxX - Self.panelSize.width - 20,
            y: visibleFrame.minY + 20)
        activePanel.setFrame(NSRect(origin: origin, size: Self.panelSize), display: true)
    }
}

struct AvatarCompanionView: View {
    @ObservedObject var model: AvatarModel
    let onExpand: @MainActor () -> Void
    let onClose: @MainActor () -> Void

    var body: some View {
        VStack(spacing: 8) {
            AvatarStageCard(model: model, compact: true)
                .frame(width: 248, height: 268)

            HStack(spacing: 6) {
                Button {
                    model.toggleSession()
                } label: {
                    Image(systemName: model.isSessionActive ? "phone.down.fill" : "waveform.and.mic")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .frame(width: 30, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color(model.isSessionActive ? Theme.danger : Theme.accent)))
                }
                .buttonStyle(.plain)
                .help(model.isSessionActive ? "End live session" : "Start live session")

                Button {
                    let next: AvatarEngineStyle = model.settings.engineStyle == .human3D ? .photorealisticFace : .human3D
                    model.setEngineStyle(next)
                } label: {
                    Text(verbatim: model.settings.engineStyle == .human3D ? "3D" : "Photo")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(Theme.text))
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(Theme.sidebar)))
                }
                .buttonStyle(.plain)
                .help("Switch 3D Human / Photorealistic Face")

                Spacer(minLength: 4)

                Button {
                    onExpand()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(Theme.text))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .help("Open Live avatar in main window")

                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(Theme.muted))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .help("Close floating companion")
            }
            .padding(.horizontal, 4)
        }
        .padding(10)
        .frame(width: AvatarCompanionPanel.panelSize.width, height: AvatarCompanionPanel.panelSize.height)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(Theme.card).opacity(0.96)))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color(Theme.border), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.24), radius: 16, x: 0, y: 8)
    }
}
