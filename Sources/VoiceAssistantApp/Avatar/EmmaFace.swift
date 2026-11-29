import CoreGraphics
import Foundation
import ImageIO

/// The 16 LivePortrait-rendered states in Emma's viseme atlas (`avatar-emma-visemes.webp`, 4×4 tiles of 512×512).
/// Each tile is the same 576×576 face crop of `avatar-emma.png` (x 224…800, y 432…1008) in a different mouth or eye state.
public enum EmmaTile: Int, CaseIterable, Sendable {
    case neutral = 0
    case pp, ff, th, dd, kk, ss, chRR
    case i, e, aaMid, aaFull, o, u
    case blink, smileBrow
}

/// Everything Emma's shader needs for one frame: up to four speech tiles with weights (the implied neutral weight is
/// what's left of 1), independent blink / brow / smile layers, gaze, head motion and breathing.
public struct EmmaFaceState: Equatable, Sendable {
    public var tiles: [EmmaTile] = [.neutral, .neutral, .neutral, .neutral]
    public var weights: [Float] = [0, 0, 0, 0]
    public var speechActivity: Float = 0
    public var jawOpen: Float = 0
    public var blink: Float = 0
    public var browLift: Float = 0.04
    public var warmSmile: Float = 0.14
    public var gaze = SIMD2<Float>(0, 0)
    public var yaw: Float = 0
    public var pitch: Float = 0
    public var roll: Float = 0
    public var breath: Float = 0
    /// Rim light colour (rgb) and strength (w).
    public var aura = SIMD4<Float>(0.38, 0.48, 0.82, 0.2)

    public init() {}

    /// How much of the untouched portrait shows through the speech blend.
    public var neutralWeight: Float {
        max(0, 1 - weights.reduce(0, +))
    }

    /// The most visible speech tile (`.neutral` when the portrait dominates).
    public var dominantTile: EmmaTile {
        guard let best = zip(tiles, weights).max(by: { $0.1 < $1.1 }), best.1 > neutralWeight else { return .neutral }
        return best.0
    }
}

/// Maps the avatar's per-frame expression (from `VisemeProsodyAnalyzer` + `HumanMotionSynthesizer`) onto Emma's atlas,
/// following copilot-cli-avatar's articulatory model: the jaw opening drives how far the face departs from the neutral
/// portrait (AA mid/full), lip rounding and spreading steer the shape (O, U, I, E) as capped modifiers, sibilants
/// show teeth together (SS) and lip presses close the mouth (PP). The top four tiles are blended in the shader.
public enum EmmaVisemeMapper {
    public static let maxBlendTiles = 4

    /// Speech tile weights for tiles 1…13 (index = `EmmaTile.rawValue`); neutral, blink and smile/brow stay 0 here.
    public static func speechTileWeights(for frame: AvatarExpressionFrame) -> [Float] {
        articulate(frame).weights
    }

    public static func state(for frame: AvatarExpressionFrame, turnState: AvatarTurnState) -> EmmaFaceState {
        let articulation = articulate(frame)
        var state = EmmaFaceState()

        let order = (1...13).filter { articulation.weights[$0] > 0 }
            .sorted { articulation.weights[$0] > articulation.weights[$1] }
            .prefix(maxBlendTiles)
        var sum: Float = 0
        for (slot, index) in order.enumerated() {
            state.tiles[slot] = EmmaTile(rawValue: index) ?? .neutral
            state.weights[slot] = articulation.weights[index]
            sum += articulation.weights[index]
        }
        if sum > 1 {
            state.weights = state.weights.map { $0 / sum }
        }

        state.jawOpen = articulation.jawOpen
        let speaking = turnState == .speaking
        state.speechActivity = clamp(frame.voiceEnergy * 3 + (speaking ? 0.5 : 0), 0, 1)

        let rawBlink = clamp((frame.eyeBlinkLeft + frame.eyeBlinkRight) * 0.5, 0, 1)
        state.blink = 0.5 - 0.5 * cos(Float.pi * rawBlink)

        switch turnState {
        case .thinking, .acting:
            // Concentration: a slight furrow instead of raised brows.
            state.browLift = -0.24
        default:
            state.browLift = clamp(0.04 + frame.browInnerUp * 0.8 + frame.browOuterUp * 0.25, -0.45, 0.88)
        }
        state.warmSmile = clamp(frame.mouthSmile * 1.5, 0, 0.78)

        state.gaze = SIMD2(clamp(frame.gazeX * 0.02, -0.0036, 0.0036), clamp(frame.gazeY * 0.012, -0.0026, 0.0026))
        state.yaw = frame.headYaw * 0.8
        state.pitch = frame.headPitch * 0.8
        state.roll = frame.headRoll * 0.6
        state.breath = frame.breathingPhase * 2 - 1

        let boost = frame.voiceEnergy * 0.35 + frame.micEnergy * 0.25
        let rgb = auraColour(turnState)
        state.aura = SIMD4(rgb.x, rgb.y, rgb.z, 0.18 + boost * 0.55)
        return state
    }

    private struct Articulation {
        var weights: [Float]
        var jawOpen: Float
    }

    private static func articulate(_ frame: AvatarExpressionFrame) -> Articulation {
        var w = [Float](repeating: 0, count: EmmaTile.allCases.count)
        // The analyzer's jaw rarely exceeds ~0.75 on loud vowels; stretch it so AA_FULL is reachable.
        let open = clamp(frame.jawOpen * 1.3, 0, 1)
        let close = clamp(frame.lipPress * 1.4, 0, 1)
        let wide = clamp(frame.mouthWide, 0, 1)

        // The analyzer's funnel/pucker/wide carry most of the vowel colour, so shapes may take up to 70% of the blend
        // (the web app caps them at 55%, with phonetic visemes on top).
        let roundO = min(0.6, frame.mouthFunnel * (0.45 + open))
        let roundU = min(0.5, frame.mouthPucker * (1 - open) * 1.2)
        let spreadI = min(0.35, wide * 0.8 * (1 - open * 0.5))
        let spreadE = min(0.35, wide * 0.7 * open)
        let shapeSum = roundO + roundU + spreadI + spreadE
        let shapeScale: Float = shapeSum > 0.7 ? 0.7 / shapeSum : 1

        let depart = min(1, open * 1.1) * (1 - close)
        let jawShare = max(0, 1 - shapeSum * shapeScale)
        let full = smoothstep(0.7, 1.0, open) * 0.5
        w[EmmaTile.aaMid.rawValue] = depart * jawShare * (1 - full)
        w[EmmaTile.aaFull.rawValue] = depart * jawShare * full
        w[EmmaTile.o.rawValue] = depart * roundO * shapeScale
        w[EmmaTile.u.rawValue] = depart * roundU * shapeScale
        w[EmmaTile.i.rawValue] = depart * spreadI * shapeScale
        w[EmmaTile.e.rawValue] = depart * spreadE * shapeScale
        w[EmmaTile.pp.rawValue] = close
        // Sibilants: spread lips with teeth nearly together, only while the jaw is mostly closed.
        w[EmmaTile.ss.rawValue] = min(0.5, wide * (1 - smoothstep(0.12, 0.42, open))) * (1 - close)
        for index in 1...13 where w[index] < 0.002 {
            w[index] = 0
        }

        let jaw = depart * (jawShare * (0.7 + 0.3 * full / 0.5) + shapeSum * shapeScale * 0.6)
        return Articulation(weights: w, jawOpen: jaw)
    }

    private static func auraColour(_ turnState: AvatarTurnState) -> SIMD3<Float> {
        switch turnState {
        case .listening: return SIMD3(0.20, 0.83, 0.60)
        case .speaking: return SIMD3(0.22, 0.74, 0.97)
        case .thinking, .acting: return SIMD3(0.66, 0.55, 0.98)
        case .error: return SIMD3(0.98, 0.44, 0.52)
        default: return SIMD3(0.22, 0.74, 0.97)
        }
    }

    private static func clamp(_ value: Float, _ low: Float, _ high: Float) -> Float {
        min(high, max(low, value))
    }

    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = clamp((x - edge0) / (edge1 - edge0), 0, 1)
        return t * t * (3 - 2 * t)
    }
}

/// Emma's three bundled images. The app carries them in `Contents/Resources` (scripts/make-app.sh); `swift run` and
/// `swift test` read them from the repository's `assets/avatar` folder.
public enum EmmaFaceAssets {
    public static let portraitName = "avatar-emma.png"
    public static let visemeAtlasName = "avatar-emma-visemes.webp"
    public static let flowAtlasName = "avatar-emma-flow.png"

    public static func url(for name: String) -> URL? {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        if let bundled = Bundle.main.url(forResource: base, withExtension: ext) {
            return bundled
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("assets/avatar/\(name)")
        if FileManager.default.fileExists(atPath: cwd.path) {
            return cwd
        }
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Avatar
            .deletingLastPathComponent() // VoiceAssistantApp
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent()
            .appendingPathComponent("assets/avatar/\(name)")
        return FileManager.default.fileExists(atPath: source.path) ? source : nil
    }

    public static func image(named name: String) -> CGImage? {
        guard let url = url(for: name),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Decodes `image` into tightly packed RGBA8 rows (top row first) without colour matching, so the flow atlas's
    /// encoded vectors and mask survive exactly.
    static func rawRGBA(_ image: CGImage) -> [UInt8]? {
        let width = image.width
        let height = image.height
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else {
                return false
            }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? bytes : nil
    }
}
