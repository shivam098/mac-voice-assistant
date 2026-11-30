import AppKit
import SwiftUI
import Vision

/// Normalized facial landmark anchors (0..1 in portrait image coordinates, origin top-left) detected via Apple Vision
/// (`VNDetectFaceLandmarksRequest`) on custom photos or calibrated for the built-in studio portrait.
public struct PortraitFaceRig: Equatable, Sendable {
    public var leftEye: CGPoint
    public var rightEye: CGPoint
    public var leftBrow: CGPoint
    public var rightBrow: CGPoint
    public var mouthCenter: CGPoint
    public var mouthWidth: CGFloat
    public var chinY: CGFloat
    public var skinTone: NSColor

    public static let builtIn = PortraitFaceRig(
        leftEye: CGPoint(x: 0.395, y: 0.415),
        rightEye: CGPoint(x: 0.605, y: 0.415),
        leftBrow: CGPoint(x: 0.390, y: 0.358),
        rightBrow: CGPoint(x: 0.610, y: 0.358),
        mouthCenter: CGPoint(x: 0.500, y: 0.612),
        mouthWidth: 0.168,
        chinY: 0.745,
        skinTone: NSColor(calibratedRed: 0.86, green: 0.67, blue: 0.56, alpha: 1))

    /// Detects real human facial landmarks on any user portrait photo using Apple's `Vision` framework.
    public static func calibrate(image: NSImage) -> PortraitFaceRig {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return .builtIn
        }
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        let request = VNDetectFaceLandmarksRequest()
        do {
            try handler.perform([request])
            guard let face = request.results?.first as? VNFaceObservation,
                  let landmarks = face.landmarks
            else {
                return .builtIn
            }
            let box = face.boundingBox // Vision normalized bottom-left

            func mapRegionCenter(_ region: VNFaceLandmarkRegion2D?) -> CGPoint? {
                guard let region, region.pointCount > 0 else { return nil }
                let pts = region.normalizedPoints
                var sx: CGFloat = 0
                var sy: CGFloat = 0
                for pt in pts {
                    sx += pt.x
                    sy += pt.y
                }
                let avgX = sx / CGFloat(region.pointCount)
                let avgY = sy / CGFloat(region.pointCount)
                let imgX = box.origin.x + avgX * box.width
                let imgYBottom = box.origin.y + avgY * box.height
                return CGPoint(x: imgX, y: 1.0 - imgYBottom)
            }

            var rig = PortraitFaceRig.builtIn
            if let le = mapRegionCenter(landmarks.leftEye) { rig.leftEye = le }
            if let re = mapRegionCenter(landmarks.rightEye) { rig.rightEye = re }
            if let lb = mapRegionCenter(landmarks.leftEyebrow) { rig.leftBrow = lb }
            if let rb = mapRegionCenter(landmarks.rightEyebrow) { rig.rightBrow = rb }
            if let lips = landmarks.outerLips, lips.pointCount >= 4 {
                let pts = lips.normalizedPoints
                let xs = pts.map { box.origin.x + $0.x * box.width }
                let ys = pts.map { 1.0 - (box.origin.y + $0.y * box.height) }
                if let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() {
                    rig.mouthCenter = CGPoint(x: (minX + maxX) * 0.5, y: (minY + maxY) * 0.5)
                    rig.mouthWidth = max(0.08, maxX - minX)
                }
            }
            rig.chinY = min(0.92, (1.0 - box.origin.y) + 0.02)
            rig.skinTone = sampleSkinColor(cgImage: cgImage, near: CGPoint(x: rig.mouthCenter.x, y: rig.mouthCenter.y - 0.08))
            return rig
        } catch {
            return .builtIn
        }
    }

    private static func sampleSkinColor(cgImage: CGImage, near norm: CGPoint) -> NSColor {
        let px = max(0, min(cgImage.width - 1, Int(norm.x * CGFloat(cgImage.width))))
        let py = max(0, min(cgImage.height - 1, Int(norm.y * CGFloat(cgImage.height))))
        var pixel: [UInt8] = [219, 171, 143, 255]
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        if let ctx = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        {
            ctx.draw(cgImage, in: CGRect(x: -px, y: -(cgImage.height - 1 - py), width: cgImage.width, height: cgImage.height))
        }
        return NSColor(
            calibratedRed: CGFloat(pixel[0]) / 255.0,
            green: CGFloat(pixel[1]) / 255.0,
            blue: CGFloat(pixel[2]) / 255.0,
            alpha: 1.0)
    }
}

/// Photorealistic Human Face Renderer: Emma by default (the bundled portrait animated with its LivePortrait viseme atlas,
/// `EmmaFaceRenderer`), any custom user portrait calibrated with Apple `Vision` landmarks, or a live neural frame stream
/// (`LiteAvatar` / `LivePortrait` WebSocket). The drawn studio portrait is the last resort when Emma can't load.
public struct PhotorealisticFaceView: View {
    public var expression: AvatarExpressionFrame
    public var turnState: AvatarTurnState
    public var customPortraitPath: String?
    public var liveNeuralFrame: NSImage?
    public var compact: Bool

    @State private var cachedCustomPath: String?
    @State private var cachedCustomImage: NSImage?
    @State private var cachedRig: PortraitFaceRig = .builtIn
    @ObservedObject private var emma = EmmaFaceLoader.shared

    private static let studioBasePortrait: NSImage = StudioPortraitGenerator.renderBasePortrait()

    public init(
        expression: AvatarExpressionFrame,
        turnState: AvatarTurnState,
        customPortraitPath: String? = nil,
        liveNeuralFrame: NSImage? = nil,
        compact: Bool = false
    ) {
        self.expression = expression
        self.turnState = turnState
        self.customPortraitPath = customPortraitPath
        self.liveNeuralFrame = liveNeuralFrame
        self.compact = compact
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack {
                if let neural = liveNeuralFrame {
                    Image(nsImage: neural)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else if !hasCustomPortrait, let renderer = emma.renderer {
                    emmaStage(renderer, in: geo.size)
                } else {
                    animatedPortraitStage(in: geo.size)
                }
            }
        }
        .onAppear {
            reloadCustomPortraitIfNeeded()
            if !hasCustomPortrait {
                emma.loadIfNeeded()
            }
        }
        .onChange(of: customPortraitPath) { _ in
            reloadCustomPortraitIfNeeded()
            if !hasCustomPortrait {
                emma.loadIfNeeded()
            }
        }
    }

    /// A portrait of the user's own is chosen (and readable): Emma isn't loaded or shown for it.
    private var hasCustomPortrait: Bool {
        guard let path = customPortraitPath, !path.isEmpty else { return false }
        return FileManager.default.isReadableFile(atPath: path)
    }

    private func emmaStage(_ renderer: EmmaFaceRenderer, in size: CGSize) -> some View {
        let glow = min(size.width, size.height)
        return EmmaFaceView(
            renderer: renderer,
            state: EmmaVisemeMapper.state(for: expression, turnState: turnState),
            compact: compact)
            .frame(width: size.width, height: size.height)
            .background(
                // Behind Emma, without taking part in the layout.
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [haloColor.opacity(0.22), Color.clear],
                            center: .center,
                            startRadius: 8,
                            endRadius: glow * 0.55))
                    .frame(width: glow * 1.1, height: glow * 1.1)
                    .scaleEffect(1.0 + CGFloat(expression.voiceEnergy + expression.micEnergy) * 0.06)
                    .offset(y: -glow * 0.06))
    }

    @ViewBuilder
    private func animatedPortraitStage(in size: CGSize) -> some View {
        let portrait = cachedCustomImage ?? Self.studioBasePortrait
        let rig = cachedCustomImage != nil ? cachedRig : PortraitFaceRig.builtIn
        let isBuiltIn = cachedCustomImage == nil

        let cardSide = min(size.width * (compact ? 0.92 : 0.78), size.height * (compact ? 0.92 : 0.88))
        let portraitSize = CGSize(width: cardSide * 0.86, height: cardSide * 1.04)
        let breathOffset = CGFloat(expression.breathingPhase - 0.5) * 4.5
        let pitchDeg = Double(-expression.headPitch) * 32.0
        let yawDeg = Double(expression.headYaw) * 34.0
        let rollDeg = Double(expression.headRoll) * 20.0

        ZStack {
            // Subtle studio halo reactive to speech/listening energy
            Circle()
                .fill(
                    RadialGradient(
                        colors: [haloColor.opacity(0.32), Color.clear],
                        center: .center,
                        startRadius: 10,
                        endRadius: cardSide * 0.62))
                .frame(width: cardSide * 1.15, height: cardSide * 1.15)
                .scaleEffect(1.0 + CGFloat(expression.voiceEnergy + expression.micEnergy) * 0.08)

            // 2.5D Animated Portrait Frame
            Canvas { context, canvasSize in
                let fullRect = CGRect(origin: .zero, size: canvasSize)
                context.draw(Image(nsImage: portrait), in: fullRect)

                // Lower-jaw / chin subtle downward displacement during open speech
                let jawOpen = CGFloat(expression.jawOpen)
                let smile = CGFloat(expression.mouthSmile)
                let wide = CGFloat(expression.mouthWide)
                let funnel = CGFloat(expression.mouthFunnel)
                let lipPress = CGFloat(expression.lipPress)

                let mx = rig.mouthCenter.x * canvasSize.width
                let my = rig.mouthCenter.y * canvasSize.height
                let baseW = rig.mouthWidth * canvasSize.width
                let activeW = baseW * (1.0 + 0.18 * wide + 0.10 * smile - 0.22 * funnel)
                let openH = max(1.2, (jawOpen * 0.072 + funnel * 0.018 - lipPress * 0.02) * canvasSize.height)

                // Eyelid blink overlays at calibrated eye positions
                drawBlinkOverlay(
                    in: &context,
                    center: CGPoint(x: rig.leftEye.x * canvasSize.width, y: rig.leftEye.y * canvasSize.height),
                    eyeWidth: baseW * 0.44,
                    blink: CGFloat(expression.eyeBlinkLeft),
                    gaze: CGPoint(x: CGFloat(expression.gazeX), y: CGFloat(expression.gazeY)),
                    skin: rig.skinTone,
                    drawIris: isBuiltIn)

                drawBlinkOverlay(
                    in: &context,
                    center: CGPoint(x: rig.rightEye.x * canvasSize.width, y: rig.rightEye.y * canvasSize.height),
                    eyeWidth: baseW * 0.44,
                    blink: CGFloat(expression.eyeBlinkRight),
                    gaze: CGPoint(x: CGFloat(expression.gazeX), y: CGFloat(expression.gazeY)),
                    skin: rig.skinTone,
                    drawIris: isBuiltIn)

                // Eyebrow expression accents on built-in studio portrait
                if isBuiltIn {
                    let browLift = CGFloat(expression.browInnerUp) * canvasSize.height * 0.018
                    drawBrow(
                        in: &context,
                        center: CGPoint(
                            x: rig.leftBrow.x * canvasSize.width,
                            y: rig.leftBrow.y * canvasSize.height - browLift),
                        width: baseW * 0.50,
                        isLeft: true)
                    drawBrow(
                        in: &context,
                        center: CGPoint(
                            x: rig.rightBrow.x * canvasSize.width,
                            y: rig.rightBrow.y * canvasSize.height - browLift),
                        width: baseW * 0.50,
                        isLeft: false)
                }

                // Lifelike articulated mouth + inner oral cavity + upper/lower teeth + tongue + vermilion lips
                drawArticulatedMouth(
                    in: &context,
                    center: CGPoint(x: mx, y: my + jawOpen * canvasSize.height * 0.008),
                    width: activeW,
                    openHeight: openH,
                    smile: smile,
                    jawOpen: jawOpen,
                    skin: rig.skinTone)
            }
            .frame(width: portraitSize.width, height: portraitSize.height)
            .clipShape(RoundedRectangle(cornerRadius: compact ? 22 : 28, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: compact ? 22 : 28, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 1.2))
            .shadow(color: Color.black.opacity(0.36), radius: 22, x: 0, y: 12)
            .offset(y: breathOffset)
            .rotation3DEffect(.degrees(pitchDeg), axis: (x: 1, y: 0, z: 0), perspective: 0.45)
            .rotation3DEffect(.degrees(yawDeg), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
            .rotationEffect(.degrees(rollDeg))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var haloColor: Color {
        switch turnState {
        case .listening: return Color(red: 0.22, green: 0.82, blue: 0.52)
        case .speaking: return Color(red: 0.42, green: 0.46, blue: 0.98)
        case .thinking, .acting: return Color(red: 0.95, green: 0.66, blue: 0.25)
        case .error: return Color(red: 0.92, green: 0.30, blue: 0.28)
        default: return Color(red: 0.38, green: 0.48, blue: 0.82)
        }
    }

    private func reloadCustomPortraitIfNeeded() {
        guard customPortraitPath != cachedCustomPath else { return }
        cachedCustomPath = customPortraitPath
        guard let path = customPortraitPath, !path.isEmpty,
              let img = NSImage(contentsOfFile: path)
        else {
            cachedCustomImage = nil
            cachedRig = .builtIn
            return
        }
        cachedCustomImage = img
        cachedRig = PortraitFaceRig.calibrate(image: img)
    }

    // MARK: - Facial Feature Drawing

    private func drawBlinkOverlay(
        in context: inout GraphicsContext,
        center: CGPoint,
        eyeWidth: CGFloat,
        blink: CGFloat,
        gaze: CGPoint,
        skin: NSColor,
        drawIris: Bool
    ) {
        let eyeHeight = eyeWidth * 0.46
        let eyeRect = CGRect(
            x: center.x - eyeWidth * 0.5,
            y: center.y - eyeHeight * 0.5,
            width: eyeWidth,
            height: eyeHeight)

        if drawIris && blink < 0.88 {
            var eyeClip = Path()
            eyeClip.addEllipse(in: eyeRect)
            context.drawLayer { layer in
                layer.clip(to: eyeClip)
                layer.fill(eyeClip, with: .color(Color(red: 0.97, green: 0.96, blue: 0.95)))

                let irisR = eyeHeight * 0.48
                let gx = center.x + gaze.x * eyeWidth * 0.16
                let gy = center.y - gaze.y * eyeHeight * 0.18
                let irisRect = CGRect(x: gx - irisR, y: gy - irisR, width: irisR * 2, height: irisR * 2)
                layer.fill(
                    Path(ellipseIn: irisRect),
                    with: .radialGradient(
                        Gradient(colors: [
                            Color(red: 0.36, green: 0.46, blue: 0.54),
                            Color(red: 0.16, green: 0.24, blue: 0.32),
                        ]),
                        center: CGPoint(x: gx, y: gy),
                        startRadius: 1,
                        endRadius: irisR))

                let pupilR = irisR * 0.45
                layer.fill(
                    Path(ellipseIn: CGRect(x: gx - pupilR, y: gy - pupilR, width: pupilR * 2, height: pupilR * 2)),
                    with: .color(Color(red: 0.05, green: 0.05, blue: 0.07)))

                // Wet corneal catchlight
                let catchR = irisR * 0.20
                layer.fill(
                    Path(ellipseIn: CGRect(
                        x: gx + irisR * 0.24, y: gy - irisR * 0.38, width: catchR * 2, height: catchR * 2)),
                    with: .color(.white.opacity(0.92)))

                // Upper lash shadow crease
                var lash = Path()
                lash.move(to: CGPoint(x: eyeRect.minX, y: center.y))
                lash.addQuadCurve(
                    to: CGPoint(x: eyeRect.maxX, y: center.y),
                    control: CGPoint(x: center.x, y: eyeRect.minY - eyeHeight * 0.38))
                layer.stroke(lash, with: .color(Color(red: 0.14, green: 0.10, blue: 0.09)), lineWidth: 2.1)
            }
        }

        if blink > 0.04 {
            let coverH = eyeHeight * min(1.12, blink * 1.15)
            let lidRect = CGRect(
                x: eyeRect.minX - 2,
                y: eyeRect.minY - 1,
                width: eyeRect.width + 4,
                height: coverH)
            context.fill(Path(ellipseIn: lidRect), with: .color(Color(nsColor: skin)))
            if blink > 0.65 {
                var closedLine = Path()
                closedLine.move(to: CGPoint(x: eyeRect.minX, y: center.y + 1))
                closedLine.addQuadCurve(
                    to: CGPoint(x: eyeRect.maxX, y: center.y + 1),
                    control: CGPoint(x: center.x, y: center.y + eyeHeight * 0.25))
                context.stroke(closedLine, with: .color(Color(red: 0.22, green: 0.14, blue: 0.12).opacity(0.75)), lineWidth: 1.5)
            }
        }
    }

    private func drawBrow(
        in context: inout GraphicsContext,
        center: CGPoint,
        width: CGFloat,
        isLeft: Bool
    ) {
        let sign: CGFloat = isLeft ? -1 : 1
        var path = Path()
        path.move(to: CGPoint(x: center.x - sign * width * 0.48, y: center.y + 2))
        path.addQuadCurve(
            to: CGPoint(x: center.x + sign * width * 0.50, y: center.y + 3),
            control: CGPoint(x: center.x + sign * width * 0.08, y: center.y - 6))
        context.stroke(
            path,
            with: .color(Color(red: 0.16, green: 0.12, blue: 0.10).opacity(0.88)),
            style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
    }

    private func drawArticulatedMouth(
        in context: inout GraphicsContext,
        center: CGPoint,
        width: CGFloat,
        openHeight: CGFloat,
        smile: CGFloat,
        jawOpen: CGFloat,
        skin: NSColor
    ) {
        let halfW = width * 0.5
        let cornerLift = smile * width * 0.085
        let leftCorner = CGPoint(x: center.x - halfW, y: center.y - cornerLift)
        let rightCorner = CGPoint(x: center.x + halfW, y: center.y - cornerLift)
        let topMid = CGPoint(x: center.x, y: center.y - openHeight * 0.46)
        let botMid = CGPoint(x: center.x, y: center.y + openHeight * 0.64)

        // Subtle skin mask behind articulated lips so custom photos deform cleanly without double-lip ghosting
        let maskRect = CGRect(
            x: center.x - halfW * 1.12,
            y: center.y - openHeight * 0.85 - width * 0.10,
            width: width * 1.12,
            height: openHeight * 1.65 + width * 0.24)
        context.fill(Path(ellipseIn: maskRect), with: .color(Color(nsColor: skin).opacity(0.92)))

        // Oral cavity
        var cavity = Path()
        cavity.move(to: leftCorner)
        cavity.addQuadCurve(to: rightCorner, control: topMid)
        cavity.addQuadCurve(to: leftCorner, control: botMid)
        cavity.closeSubpath()

        context.drawLayer { layer in
            layer.clip(to: cavity)
            layer.fill(cavity, with: .color(Color(red: 0.16, green: 0.05, blue: 0.06)))

            if jawOpen > 0.06 {
                // Upper teeth arch
                let teethW = width * 0.68
                let teethH = min(openHeight * 0.34, width * 0.11)
                let teethRect = CGRect(
                    x: center.x - teethW * 0.5,
                    y: center.y - openHeight * 0.44,
                    width: teethW,
                    height: teethH)
                layer.fill(
                    Path(roundedRect: teethRect, cornerRadius: 3),
                    with: .color(Color(red: 0.96, green: 0.95, blue: 0.93)))

                // Soft tongue contour
                let tongueRect = CGRect(
                    x: center.x - width * 0.28,
                    y: center.y + openHeight * 0.08,
                    width: width * 0.56,
                    height: openHeight * 0.55)
                layer.fill(
                    Path(ellipseIn: tongueRect),
                    with: .color(Color(red: 0.74, green: 0.34, blue: 0.37)))
            }
        }

        // Upper vermilion lip with Cupid's bow
        let lipColor = Color(red: 0.71, green: 0.37, blue: 0.39)
        let lowerLipColor = Color(red: 0.76, green: 0.41, blue: 0.43)
        let lipThickness = max(3.5, width * 0.105)

        var upperLip = Path()
        upperLip.move(to: leftCorner)
        upperLip.addCurve(
            to: rightCorner,
            control1: CGPoint(x: center.x - halfW * 0.28, y: topMid.y - lipThickness * 1.15),
            control2: CGPoint(x: center.x + halfW * 0.28, y: topMid.y - lipThickness * 1.15))
        upperLip.addQuadCurve(to: leftCorner, control: topMid)
        context.fill(upperLip, with: .color(lipColor))

        // Lower vermilion lip + subtle specular highlight
        var lowerLip = Path()
        lowerLip.move(to: leftCorner)
        lowerLip.addQuadCurve(to: rightCorner, control: botMid)
        lowerLip.addCurve(
            to: leftCorner,
            control1: CGPoint(x: center.x + halfW * 0.38, y: botMid.y + lipThickness * 1.35),
            control2: CGPoint(x: center.x - halfW * 0.38, y: botMid.y + lipThickness * 1.35))
        context.fill(lowerLip, with: .color(lowerLipColor))
    }
}

// MARK: - High-Resolution Studio Portrait Generator

enum StudioPortraitGenerator {
    static func renderBasePortrait() -> NSImage {
        let size = NSSize(width: 560, height: 680)
        let image = NSImage(size: size)
        image.lockFocus()
        if let ctx = NSGraphicsContext.current?.cgContext {
            // Studio bokeh backdrop
            let bgColors = [
                NSColor(calibratedRed: 0.17, green: 0.20, blue: 0.29, alpha: 1).cgColor,
                NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.14, alpha: 1).cgColor,
            ] as CFArray
            if let bgGrad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: bgColors, locations: [0, 1]) {
                ctx.drawRadialGradient(
                    bgGrad,
                    startCenter: CGPoint(x: 270, y: 430), startRadius: 0,
                    endCenter: CGPoint(x: 280, y: 340), endRadius: 440,
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }

            // Subtle cool studio rim glow behind right shoulder/temple
            softEllipse(
                ctx: ctx, rect: CGRect(x: 300, y: 260, width: 240, height: 320),
                color: NSColor(calibratedRed: 0.36, green: 0.48, blue: 0.88, alpha: 0.18))

            // Shoulders & smart blazer silhouette (CoreGraphics origin bottom-left: y=0 is bottom)
            ctx.setFillColor(NSColor(calibratedRed: 0.13, green: 0.15, blue: 0.22, alpha: 1).cgColor)
            let shoulders = NSBezierPath()
            shoulders.move(to: CGPoint(x: 35, y: 0))
            shoulders.curve(to: CGPoint(x: 280, y: 175), controlPoint1: CGPoint(x: 65, y: 135), controlPoint2: CGPoint(x: 175, y: 175))
            shoulders.curve(to: CGPoint(x: 525, y: 0), controlPoint1: CGPoint(x: 385, y: 175), controlPoint2: CGPoint(x: 495, y: 135))
            shoulders.close()
            shoulders.fill()

            // Crisp crew collar
            ctx.setFillColor(NSColor(calibratedRed: 0.92, green: 0.93, blue: 0.96, alpha: 1).cgColor)
            ctx.fillEllipse(in: CGRect(x: 215, y: 112, width: 130, height: 64))

            // Neck with natural jaw shadow
            ctx.setFillColor(NSColor(calibratedRed: 0.80, green: 0.61, blue: 0.50, alpha: 1).cgColor)
            ctx.fill(CGRect(x: 226, y: 138, width: 108, height: 115))
            softEllipse(
                ctx: ctx, rect: CGRect(x: 216, y: 162, width: 128, height: 55),
                color: NSColor(calibratedRed: 0.42, green: 0.26, blue: 0.20, alpha: 0.36))

            // Ears + inner concha shadow
            let earColor = NSColor(calibratedRed: 0.83, green: 0.64, blue: 0.53, alpha: 1)
            ctx.setFillColor(earColor.cgColor)
            ctx.fillEllipse(in: CGRect(x: 136, y: 344, width: 34, height: 74))
            ctx.fillEllipse(in: CGRect(x: 390, y: 344, width: 34, height: 74))
            softEllipse(
                ctx: ctx, rect: CGRect(x: 145, y: 358, width: 16, height: 42),
                color: NSColor(calibratedRed: 0.54, green: 0.34, blue: 0.27, alpha: 0.38))
            softEllipse(
                ctx: ctx, rect: CGRect(x: 399, y: 358, width: 16, height: 42),
                color: NSColor(calibratedRed: 0.54, green: 0.34, blue: 0.27, alpha: 0.38))

            // Back hair silhouette
            ctx.setFillColor(NSColor(calibratedRed: 0.12, green: 0.09, blue: 0.08, alpha: 1).cgColor)
            ctx.fillEllipse(in: CGRect(x: 138, y: 345, width: 284, height: 255))

            ctx.saveGState()
            let cgFace = CGMutablePath()
            cgFace.move(to: CGPoint(x: 154, y: 425))
            cgFace.addCurve(to: CGPoint(x: 280, y: 555), control1: CGPoint(x: 154, y: 518), control2: CGPoint(x: 205, y: 555))
            cgFace.addCurve(to: CGPoint(x: 406, y: 425), control1: CGPoint(x: 355, y: 555), control2: CGPoint(x: 406, y: 518))
            cgFace.addCurve(to: CGPoint(x: 280, y: 175), control1: CGPoint(x: 402, y: 270), control2: CGPoint(x: 340, y: 175))
            cgFace.addCurve(to: CGPoint(x: 154, y: 425), control1: CGPoint(x: 220, y: 175), control2: CGPoint(x: 158, y: 270))
            cgFace.closeSubpath()
            ctx.addPath(cgFace)
            ctx.clip()

            let skinGradColors = [
                NSColor(calibratedRed: 0.93, green: 0.76, blue: 0.65, alpha: 1).cgColor,
                NSColor(calibratedRed: 0.85, green: 0.66, blue: 0.55, alpha: 1).cgColor,
                NSColor(calibratedRed: 0.77, green: 0.57, blue: 0.46, alpha: 1).cgColor,
            ] as CFArray
            if let skinGrad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: skinGradColors, locations: [0, 0.68, 1]) {
                ctx.drawRadialGradient(
                    skinGrad,
                    startCenter: CGPoint(x: 264, y: 412), startRadius: 0,
                    endCenter: CGPoint(x: 280, y: 360), endRadius: 218,
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }

            // Soft orbital socket depth around eyes
            softEllipse(
                ctx: ctx, rect: CGRect(x: 184, y: 374, width: 74, height: 44),
                color: NSColor(calibratedRed: 0.60, green: 0.40, blue: 0.33, alpha: 0.24))
            softEllipse(
                ctx: ctx, rect: CGRect(x: 302, y: 374, width: 74, height: 44),
                color: NSColor(calibratedRed: 0.60, green: 0.40, blue: 0.33, alpha: 0.24))

            // Forehead studio key highlight & cheekbone warmth
            softEllipse(
                ctx: ctx, rect: CGRect(x: 205, y: 432, width: 136, height: 68),
                color: NSColor(calibratedRed: 0.99, green: 0.89, blue: 0.82, alpha: 0.28))
            softEllipse(
                ctx: ctx, rect: CGRect(x: 168, y: 308, width: 78, height: 60),
                color: NSColor(calibratedRed: 0.84, green: 0.47, blue: 0.44, alpha: 0.22))
            softEllipse(
                ctx: ctx, rect: CGRect(x: 314, y: 308, width: 78, height: 60),
                color: NSColor(calibratedRed: 0.84, green: 0.47, blue: 0.44, alpha: 0.22))

            // Sculpted nose bridge, subtle side shadows, nose tip & philtrum
            softEllipse(
                ctx: ctx, rect: CGRect(x: 256, y: 320, width: 16, height: 82),
                color: NSColor(calibratedRed: 0.62, green: 0.42, blue: 0.34, alpha: 0.20))
            softEllipse(
                ctx: ctx, rect: CGRect(x: 288, y: 320, width: 16, height: 82),
                color: NSColor(calibratedRed: 0.62, green: 0.42, blue: 0.34, alpha: 0.20))
            softEllipse(
                ctx: ctx, rect: CGRect(x: 270, y: 324, width: 20, height: 88),
                color: NSColor(calibratedRed: 0.99, green: 0.88, blue: 0.80, alpha: 0.42))
            softEllipse(
                ctx: ctx, rect: CGRect(x: 254, y: 304, width: 52, height: 22),
                color: NSColor(calibratedRed: 0.58, green: 0.38, blue: 0.31, alpha: 0.30))
            softEllipse(
                ctx: ctx, rect: CGRect(x: 268, y: 278, width: 24, height: 26),
                color: NSColor(calibratedRed: 0.64, green: 0.44, blue: 0.36, alpha: 0.18))
            softEllipse(
                ctx: ctx, rect: CGRect(x: 244, y: 208, width: 72, height: 28),
                color: NSColor(calibratedRed: 0.58, green: 0.39, blue: 0.32, alpha: 0.20))

            ctx.restoreGState()

            // Swept espresso hairline across crown & temples with studio sheen
            ctx.setFillColor(NSColor(calibratedRed: 0.13, green: 0.10, blue: 0.09, alpha: 1).cgColor)
            let topHair = NSBezierPath()
            topHair.move(to: CGPoint(x: 146, y: 422))
            topHair.curve(to: CGPoint(x: 282, y: 598), controlPoint1: CGPoint(x: 140, y: 556), controlPoint2: CGPoint(x: 205, y: 602))
            topHair.curve(to: CGPoint(x: 414, y: 422), controlPoint1: CGPoint(x: 362, y: 596), controlPoint2: CGPoint(x: 420, y: 552))
            topHair.curve(to: CGPoint(x: 292, y: 512), controlPoint1: CGPoint(x: 392, y: 496), controlPoint2: CGPoint(x: 344, y: 518))
            topHair.curve(to: CGPoint(x: 146, y: 422), controlPoint1: CGPoint(x: 215, y: 508), controlPoint2: CGPoint(x: 168, y: 482))
            topHair.close()
            topHair.fill()
            softEllipse(
                ctx: ctx, rect: CGRect(x: 204, y: 525, width: 145, height: 42),
                color: NSColor(calibratedRed: 0.34, green: 0.26, blue: 0.23, alpha: 0.28))
        }
        image.unlockFocus()
        return image
    }

    private static func softEllipse(ctx: CGContext, rect: CGRect, color: NSColor) {
        ctx.saveGState()
        ctx.translateBy(x: rect.midX, y: rect.midY)
        ctx.scaleBy(x: rect.width * 0.5, y: rect.height * 0.5)
        let colors = [color.cgColor, color.withAlphaComponent(0).cgColor] as CFArray
        if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
            ctx.drawRadialGradient(
                grad, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1.0,
                options: .drawsAfterEndLocation)
        }
        ctx.restoreGState()
    }
}
