import AppKit
import Metal
import MetalKit
import SwiftUI

/// Emma's 60 fps renderer: the portrait on a 2.5D depth-relief mesh, its face patch replaced by a flow-warped blend of
/// LivePortrait atlas tiles (a Metal port of copilot-cli-avatar's `REAL_FACE` shaders). It draws live in an `MTKView`
/// only when the expression changes, and into an offscreen texture for snapshots (an offscreen window can't capture a
/// `CAMetalLayer`).
/// Immutable once made (its Metal objects are only read), so it's made in the background and drawn on the main thread.
final class EmmaFaceRenderer: @unchecked Sendable {
    /// A renderer, or nil when there's no Metal device, the shader doesn't compile or the images are missing. It
    /// decodes three large images and compiles the shader, so `EmmaFaceLoader` calls it off the main thread.
    static func make() -> EmmaFaceRenderer? { EmmaFaceRenderer() }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let portrait: MTLTexture
    private let visemeAtlas: MTLTexture
    private let flowAtlas: MTLTexture
    private let vertices: MTLBuffer
    private let indices: MTLBuffer
    private let indexCount: Int

    static let pixelFormat = MTLPixelFormat.bgra8Unorm
    private static let gridColumns = 96
    private static let gridRows = 128

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let portraitImage = EmmaFaceAssets.image(named: EmmaFaceAssets.portraitName),
              let visemeImage = EmmaFaceAssets.image(named: EmmaFaceAssets.visemeAtlasName),
              let flowImage = EmmaFaceAssets.image(named: EmmaFaceAssets.flowAtlasName),
              let portrait = Self.texture(device: device, queue: queue, image: portraitImage, mipmapped: true),
              let visemeAtlas = Self.texture(device: device, queue: queue, image: visemeImage, mipmapped: true),
              let flowAtlas = Self.texture(device: device, queue: queue, image: flowImage, mipmapped: false)
        else {
            return nil
        }
        do {
            let library = try device.makeLibrary(source: EmmaShaderSource.metal, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "emma_vertex")
            descriptor.fragmentFunction = library.makeFunction(name: "emma_fragment")
            descriptor.colorAttachments[0].pixelFormat = Self.pixelFormat
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            Log.warn("avatar: Emma shader failed: \(Log.kind(of: error))")
            return nil
        }

        var uvs: [SIMD2<Float>] = []
        uvs.reserveCapacity((Self.gridColumns + 1) * (Self.gridRows + 1))
        for row in 0...Self.gridRows {
            for column in 0...Self.gridColumns {
                uvs.append(SIMD2(Float(column) / Float(Self.gridColumns), Float(row) / Float(Self.gridRows)))
            }
        }
        var triangles: [UInt16] = []
        let stride = Self.gridColumns + 1
        for row in 0..<Self.gridRows {
            for column in 0..<Self.gridColumns {
                let a = UInt16(row * stride + column)
                let b = a + 1
                let c = a + UInt16(stride)
                let d = c + 1
                triangles += [a, c, b, b, c, d]
            }
        }
        guard let vertexBuffer = device.makeBuffer(
                bytes: uvs, length: uvs.count * MemoryLayout<SIMD2<Float>>.stride, options: .storageModeShared),
              let indexBuffer = device.makeBuffer(
                bytes: triangles, length: triangles.count * MemoryLayout<UInt16>.stride, options: .storageModeShared)
        else {
            return nil
        }

        self.device = device
        self.queue = queue
        self.portrait = portrait
        self.visemeAtlas = visemeAtlas
        self.flowAtlas = flowAtlas
        self.vertices = vertexBuffer
        self.indices = indexBuffer
        self.indexCount = triangles.count
    }

    /// Draws one frame into `view`'s next drawable.
    @MainActor
    func draw(in view: MTKView, state: EmmaFaceState, compact: Bool) {
        guard let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commands = queue.makeCommandBuffer()
        else {
            return
        }
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        encode(commands, pass: pass, size: view.drawableSize, state: state, compact: compact)
        commands.present(drawable)
        commands.commit()
    }

    /// Renders one frame offscreen at `size` points × `scale` and returns it as an sRGB image.
    func snapshot(size: CGSize, scale: CGFloat, state: EmmaFaceState, compact: Bool) -> CGImage? {
        let width = max(1, Int((size.width * scale).rounded()))
        let height = max(1, Int((size.height * scale).rounded()))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Self.pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard let target = device.makeTexture(descriptor: descriptor),
              let commands = queue.makeCommandBuffer()
        else {
            return nil
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        encode(commands, pass: pass, size: CGSize(width: width, height: height), state: state, compact: compact)
        if target.storageMode == .managed, let blit = commands.makeBlitCommandEncoder() {
            blit.synchronize(resource: target)
            blit.endEncoding()
        }
        commands.commit()
        commands.waitUntilCompleted()

        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        target.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else {
            return nil
        }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private func encode(
        _ commands: MTLCommandBuffer, pass: MTLRenderPassDescriptor, size: CGSize, state: EmmaFaceState, compact: Bool
    ) {
        guard size.width >= 1, size.height >= 1, let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else {
            return
        }
        var uniforms = EmmaShaderUniforms(state: state, framing: Self.framing(size: size, compact: compact))
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(vertices, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<EmmaShaderUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<EmmaShaderUniforms>.stride, index: 0)
        encoder.setFragmentTexture(portrait, index: 0)
        encoder.setFragmentTexture(visemeAtlas, index: 1)
        encoder.setFragmentTexture(flowAtlas, index: 2)
        encoder.drawIndexedPrimitives(
            type: .triangle, indexCount: indexCount, indexType: .uint16, indexBuffer: indices, indexBufferOffset: 0)
        encoder.endEncoding()
    }

    /// Head-and-shoulders framing in portrait pixels (1024×1536, top-down): the centre to keep in view and NDC units per
    /// portrait pixel. The portrait fills the height; a narrow view keeps at least the face's width.
    static func framing(size: CGSize, compact: Bool) -> SIMD4<Float> {
        let visibleHeight: CGFloat = compact ? 1280 : 1300
        let minimumWidth: CGFloat = compact ? 760 : 820
        let centre = CGPoint(x: 512, y: compact ? 690 : 720)
        var scale = size.height / visibleHeight
        if size.width / scale < minimumWidth {
            scale = size.width / minimumWidth
        }
        return SIMD4(
            Float(centre.x), Float(centre.y), Float(2 * scale / size.width), Float(2 * scale / size.height))
    }

    private static func texture(
        device: MTLDevice, queue: MTLCommandQueue, image: CGImage, mipmapped: Bool
    ) -> MTLTexture? {
        guard let bytes = EmmaFaceAssets.rawRGBA(image) else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: image.width, height: image.height, mipmapped: mipmapped)
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(
            region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0, withBytes: bytes,
            bytesPerRow: image.width * 4)
        if mipmapped, let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            commands.commit()
            commands.waitUntilCompleted()
        }
        return texture
    }
}

/// Mirrors `EmmaUniforms` in the shader: seven float4s.
struct EmmaShaderUniforms {
    var visemeIndex: SIMD4<Float>
    var visemeWeights: SIMD4<Float>
    var aura: SIMD4<Float>
    /// speech activity, blink, brow lift, warm smile
    var face: SIMD4<Float>
    /// yaw, pitch, roll, breath
    var motion: SIMD4<Float>
    /// gaze x, gaze y, jaw open, unused
    var misc: SIMD4<Float>
    /// centre x, centre y (portrait px), NDC per px x, y
    var framing: SIMD4<Float>

    init(state: EmmaFaceState, framing: SIMD4<Float>) {
        func slot(_ index: Int) -> (Float, Float) {
            guard index < state.tiles.count, index < state.weights.count else { return (0, 0) }
            return (Float(state.tiles[index].rawValue), state.weights[index])
        }
        let (t0, w0) = slot(0)
        let (t1, w1) = slot(1)
        let (t2, w2) = slot(2)
        let (t3, w3) = slot(3)
        visemeIndex = SIMD4(t0, t1, t2, t3)
        visemeWeights = SIMD4(w0, w1, w2, w3)
        aura = state.aura
        face = SIMD4(state.speechActivity, state.blink, state.browLift, state.warmSmile)
        motion = SIMD4(state.yaw, state.pitch, state.roll, state.breath)
        misc = SIMD4(state.gaze.x, state.gaze.y, state.jawOpen, 0)
        self.framing = framing
    }
}

/// SwiftUI host for Emma: a live `MTKView`, or a Metal snapshot when the view is drawn in an offscreen window.
struct EmmaFaceView: NSViewRepresentable {
    let renderer: EmmaFaceRenderer
    var state: EmmaFaceState
    var compact: Bool

    func makeNSView(context: Context) -> EmmaFaceStageView {
        EmmaFaceStageView(renderer: renderer, state: state, compact: compact)
    }

    func updateNSView(_ view: EmmaFaceStageView, context: Context) {
        view.update(state: state, compact: compact)
    }
}

final class EmmaFaceStageView: NSView, MTKViewDelegate {
    private let renderer: EmmaFaceRenderer
    private let metalView: MTKView
    private var state: EmmaFaceState
    private var compact: Bool

    init(renderer: EmmaFaceRenderer, state: EmmaFaceState, compact: Bool) {
        self.renderer = renderer
        self.state = state
        self.compact = compact
        metalView = MTKView(frame: .zero, device: renderer.device)
        super.init(frame: .zero)
        metalView.colorPixelFormat = EmmaFaceRenderer.pixelFormat
        metalView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        metalView.framebufferOnly = true
        // Draw on demand: the avatar model publishes a new expression every frame (60 Hz) while it animates.
        metalView.isPaused = true
        metalView.enableSetNeedsDisplay = true
        metalView.autoResizeDrawable = true
        metalView.layer?.isOpaque = false
        (metalView.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalView.delegate = self
        metalView.autoresizingMask = [.width, .height]
        addSubview(metalView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    /// The UI render tests draw windows far offscreen, where only `draw(_:)` is captured.
    private var isOffscreen: Bool {
        (window?.frame.origin.x ?? 0) < -10_000
    }

    func update(state: EmmaFaceState, compact: Bool) {
        guard state != self.state || compact != self.compact else { return }
        self.state = state
        self.compact = compact
        refresh()
    }

    private func refresh() {
        metalView.isHidden = isOffscreen
        if isOffscreen {
            needsDisplay = true
        } else {
            metalView.needsDisplay = true
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refresh()
    }

    override func layout() {
        super.layout()
        metalView.frame = bounds
        refresh()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isOffscreen, bounds.width > 4, bounds.height > 4,
              let context = NSGraphicsContext.current?.cgContext,
              let image = renderer.snapshot(
                size: bounds.size, scale: window?.backingScaleFactor ?? 2, state: state, compact: compact)
        else {
            return
        }
        context.saveGState()
        if isFlipped {
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
        }
        context.draw(image, in: bounds)
        context.restoreGState()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        view.needsDisplay = true
    }

    func draw(in view: MTKView) {
        renderer.draw(in: view, state: state, compact: compact)
    }
}

/// The Metal port of copilot-cli-avatar's `REAL_FACE_VERTEX_SHADER` / `REAL_FACE_FRAGMENT_SHADER`. UVs follow its GL
/// convention (v up) for the portrait; the atlases are addressed top-down.
/// Emma's renderer, made in the background the first time she's shown so the window never waits for it (the drawn
/// portrait shows meanwhile). Snapshots, which can't wait, load it at once with `loadNow`.
@MainActor
final class EmmaFaceLoader: ObservableObject {
    static let shared = EmmaFaceLoader()

    @Published private(set) var renderer: EmmaFaceRenderer?
    private var started = false
    private var finished = false

    func loadIfNeeded() {
        guard !started else { return }
        started = true
        Task.detached(priority: .userInitiated) { [self] in
            let made = EmmaFaceRenderer.make()
            await finish(made)
        }
    }

    func loadNow() {
        guard !finished else { return }
        started = true
        finish(EmmaFaceRenderer.make())
    }

    private func finish(_ made: EmmaFaceRenderer?) {
        guard !finished else { return }
        finished = true
        renderer = made
    }
}

enum EmmaShaderSource {
    static let metal = """
    #include <metal_stdlib>
    using namespace metal;

    struct EmmaUniforms {
        float4 visemeIdx;
        float4 visemeWeights;
        float4 aura;
        float4 face;     // speechActivity, blink, browLift, warmSmile
        float4 motion;   // yaw, pitch, roll, breath
        float4 misc;     // gaze.xy, jawOpen
        float4 framing;  // centre px (top-down), ndc per px
    };

    struct VOut {
        float4 position [[position]];
        float2 uv;
    };

    constant float kUnitPx = 1024.0 / 2.26;     // the web mesh is 2.26 units wide
    constant float2 kPivotPx = float2(512.0, 750.0);
    constant float kCameraPx = 5.2 * 453.1;

    inline float sq(float x) { return x * x; }

    vertex VOut emma_vertex(uint vid [[vertex_id]],
                            const device float2 *uvs [[buffer(0)]],
                            constant EmmaUniforms &U [[buffer(1)]]) {
        float2 uv = uvs[vid];
        float jawOpen = U.misc.z;
        float breath = U.motion.w;

        // 2.5D anatomical depth relief calibrated to avatar-emma.png
        float2 faceDelta = (uv - float2(0.502, 0.562)) / float2(0.235, 0.195);
        float faceDome = max(0.0, 1.0 - dot(faceDelta, faceDelta));
        float z = pow(faceDome, 0.72) * 0.25;
        float noseX = exp(-sq((uv.x - 0.5055) / 0.034));
        float noseY = smoothstep(0.505, 0.535, uv.y) * (1.0 - smoothstep(0.615, 0.655, uv.y));
        float noseTip = exp(-sq((uv.x - 0.506) / 0.028) - sq((uv.y - 0.532) / 0.024));
        z += noseX * noseY * 0.045 + noseTip * 0.027;
        float cheekL = exp(-sq((uv.x - 0.395) / 0.065) - sq((uv.y - 0.575) / 0.048));
        float cheekR = exp(-sq((uv.x - 0.608) / 0.065) - sq((uv.y - 0.575) / 0.048));
        z += (cheekL + cheekR) * 0.022;
        float torsoX = max(0.0, 1.0 - sq((uv.x - 0.502) / 0.45));
        float torsoY = 1.0 - smoothstep(0.28, 0.42, uv.y);
        z += torsoX * torsoY * (0.11 + breath * 0.012);
        float lift = torsoX * torsoY * breath * 0.014 + breath * 0.010;
        float jawMask = exp(-sq((uv.x - 0.502) / 0.11) - sq((uv.y - 0.425) / 0.060));
        z -= jawMask * jawOpen * 0.020;
        lift -= jawMask * jawOpen * 0.008;

        // Rotate about the neck pivot (y up), like the web's realFacePivot (Euler XYZ).
        float restZ = z * kUnitPx;
        float3 q = float3(uv.x * 1024.0 - kPivotPx.x, uv.y * 1536.0 + lift * kUnitPx - (1536.0 - kPivotPx.y), restZ);
        float yaw = U.motion.x;
        float pitch = U.motion.y;
        float roll = U.motion.z;
        float c = cos(roll), s = sin(roll);
        q = float3(q.x * c - q.y * s, q.x * s + q.y * c, q.z);
        c = cos(yaw); s = sin(yaw);
        q = float3(q.x * c + q.z * s, q.y, -q.x * s + q.z * c);
        c = cos(pitch); s = sin(pitch);
        q = float3(q.x, q.y * c - q.z * s, q.y * s + q.z * c);
        // Perspective only from the motion, so the resting portrait keeps its proportions.
        float persp = kCameraPx / (kCameraPx - (q.z - restZ));
        float sx = q.x * persp + kPivotPx.x;
        float sy = 1536.0 - (q.y * persp + (1536.0 - kPivotPx.y));

        VOut out;
        out.position = float4((sx - U.framing.x) * U.framing.z, -(sy - U.framing.y) * U.framing.w, 0.0, 1.0);
        out.uv = uv;
        return out;
    }

    constexpr sampler portraitSampler(filter::linear, mip_filter::linear, address::clamp_to_edge, max_anisotropy(8));
    constexpr sampler atlasSampler(filter::linear, mip_filter::linear, address::clamp_to_edge, lod_clamp(0.0, 2.0));
    constexpr sampler flowSampler(filter::linear, address::clamp_to_edge);

    // Derivatives are taken once at the top of the fragment so sampling inside branches keeps a valid LOD.
    struct Grad {
        float2 gx;   // d(gl uv)/dx
        float2 gy;
        float2 pgx;  // d(patch)/dx
        float2 pgy;
    };

    // smoothstep that also accepts edge0 > edge1, as GLSL drivers do
    inline float sstep(float e0, float e1, float x) {
        float t = clamp((x - e0) / (e1 - e0), 0.0, 1.0);
        return t * t * (3.0 - 2.0 * t);
    }

    // GL uv (v up) -> portrait texel
    inline float3 portraitRgb(texture2d<float> tex, Grad G, float2 glUv) {
        return tex.sample(portraitSampler, float2(glUv.x, 1.0 - glUv.y),
                          gradient2d(float2(G.gx.x, -G.gx.y), float2(G.gy.x, -G.gy.y))).rgb;
    }

    inline float2 patchToPortraitUv(float2 p) {
        return float2(0.21875 + p.x * 0.5625, 0.71875 - p.y * 0.375);
    }

    inline float2 tileAtlasUv(float tileIdx, float2 localP) {
        float idx = floor(tileIdx + 0.5);
        float row = floor(idx * 0.25 + 0.001);
        float col = idx - row * 4.0;
        float2 cp = clamp(localP, float2(1.5 / 512.0), float2(1.0 - 1.5 / 512.0));
        return (float2(col, row) + cp) * 0.25;
    }

    // (flow.x, flow.y in tile units, region mask)
    inline float3 sampleFlowMask(texture2d<float> flow, float tileIdx, float2 localP) {
        if (tileIdx < 0.5) return float3(0.0);
        float3 raw = flow.sample(flowSampler, tileAtlasUv(tileIdx, localP), level(0.0)).rgb;
        float2 f = (raw.rg * 255.0 - 128.0) * (48.0 / 127.0) / 512.0;
        return float3(f * raw.b, raw.b);
    }

    inline float3 sampleTileRgb(texture2d<float> atlas, Grad G, float tileIdx, float2 localP) {
        return atlas.sample(atlasSampler, tileAtlasUv(tileIdx, localP),
                            gradient2d(G.pgx * 0.25, G.pgy * 0.25)).rgb;
    }

    inline float2 irisGazeOffset(float2 uv, float2 centre, float halfW, float upperV, float lowerV,
                                        float openFactor, float2 gaze) {
        float edx = (uv.x - centre.x) / halfW;
        if (abs(edx) > 0.92 || openFactor <= 0.01) return float2(0.0);
        float almond = max(0.0, 1.0 - edx * edx);
        float topV = mix(centre.y - 0.003, upperV, almond);
        float botV = mix(centre.y - 0.004, lowerV, almond);
        if (uv.y <= botV || uv.y >= topV) return float2(0.0);
        float m = smoothstep(botV, botV + 0.0035, uv.y)
                * sstep(topV, topV - 0.0035, uv.y)
                * sstep(0.92, 0.42, abs(edx));
        return gaze * (m * openFactor);
    }

    fragment float4 emma_fragment(VOut in [[stage_in]],
                                  constant EmmaUniforms &U [[buffer(0)]],
                                  texture2d<float> portrait [[texture(0)]],
                                  texture2d<float> atlas [[texture(1)]],
                                  texture2d<float> flow [[texture(2)]]) {
        float2 uv = in.uv;
        Grad G;
        G.gx = dfdx(uv);
        G.gy = dfdy(uv);
        G.pgx = float2(G.gx.x / 0.5625, -G.gx.y / 0.375);
        G.pgy = float2(G.gy.x / 0.5625, -G.gy.y / 0.375);

        float speechActivity = U.face.x;
        float blink = U.face.y;
        float browLift = U.face.z;
        float warmSmile = U.face.w;
        float2 gaze = U.misc.xy;

        // Soft portrait edge vignette into the dark stage
        float edgeLeft = smoothstep(0.015, 0.11, uv.x);
        float edgeRight = 1.0 - smoothstep(0.89, 0.985, uv.x);
        float edgeTop = 1.0 - smoothstep(0.89, 0.985, uv.y);
        float edgeBottom = smoothstep(0.0, 0.085, uv.y);
        float frameAlpha = edgeLeft * edgeRight * edgeTop * edgeBottom;
        if (frameAlpha <= 0.002) return float4(0.0);

        float openEye = 1.0 - smoothstep(0.08, 0.45, blink);
        float2 gazeShift = irisGazeOffset(uv, float2(0.4020, 0.6345), 0.0485, 0.6462, 0.6242, openEye, gaze)
                         + irisGazeOffset(uv, float2(0.6005, 0.6345), 0.0475, 0.6465, 0.6244, openEye, gaze);

        float furrow = max(0.0, -browLift);
        float browMaskL = exp(-sq((uv.x - 0.392) / 0.070) - sq((uv.y - 0.674) / 0.022));
        float browMaskR = exp(-sq((uv.x - 0.610) / 0.070) - sq((uv.y - 0.674) / 0.022));
        float2 furrowShift = float2((browMaskL - browMaskR) * furrow * 0.0022,
                                    (browMaskL + browMaskR) * furrow * 0.0032);

        float2 baseUv = clamp(uv - gazeShift + furrowShift, float2(0.001), float2(0.999));
        float3 finalRgb = portraitRgb(portrait, G, baseUv);

        // Face patch x 224..800, y 432..1008: LivePortrait visemes blended along the optical flow
        bool inPatch = (uv.x > 0.219 && uv.x < 0.781 && uv.y > 0.344 && uv.y < 0.718);
        if (inPatch) {
            float2 p = float2((baseUv.x - 0.21875) / 0.5625, (0.71875 - baseUv.y) / 0.375);
            float2 pRaw = float2((uv.x - 0.21875) / 0.5625, (0.71875 - uv.y) / 0.375);

            float wA = U.visemeWeights.x;
            float wB = U.visemeWeights.y;
            float wC = U.visemeWeights.z;
            float wD = U.visemeWeights.w;
            float wSpeech = wA + wB + wC + wD;

            float lowerFaceGate = smoothstep(0.35, 0.43, p.y);
            float wSmile = clamp(warmSmile, 0.0, 1.0) * (1.0 - 0.7 * clamp(speechActivity, 0.0, 1.0)) * lowerFaceGate;

            if (wSpeech > 0.0015 || wSmile > 0.0015) {
                float3 fmA = wA > 0.001 ? sampleFlowMask(flow, U.visemeIdx.x, p) : float3(0.0);
                float3 fmB = wB > 0.001 ? sampleFlowMask(flow, U.visemeIdx.y, p) : float3(0.0);
                float3 fmC = wC > 0.001 ? sampleFlowMask(flow, U.visemeIdx.z, p) : float3(0.0);
                float3 fmD = wD > 0.001 ? sampleFlowMask(flow, U.visemeIdx.w, p) : float3(0.0);
                float3 fmS = wSmile > 0.001 ? sampleFlowMask(flow, 15.0, p) : float3(0.0);

                float totalW = wSpeech + wSmile;
                float normScale = totalW > 1.0 ? (1.0 / totalW) : 1.0;
                float nwA = wA * normScale;
                float nwB = wB * normScale;
                float nwC = wC * normScale;
                float nwD = wD * normScale;
                float nwS = wSmile * normScale;
                float nw0 = max(0.0, 1.0 - (nwA + nwB + nwC + nwD + nwS));

                float2 fBar = nwA * fmA.xy + nwB * fmB.xy + nwC * fmC.xy + nwD * fmD.xy + nwS * fmS.xy;
                float activeRegion = max(max(max(fmA.z * step(0.001, nwA), fmB.z * step(0.001, nwB)),
                                             max(fmC.z * step(0.001, nwC), fmD.z * step(0.001, nwD))),
                                         fmS.z * step(0.001, nwS));

                if (activeRegion > 0.002) {
                    float3 morphCol = nw0 * portraitRgb(portrait, G, patchToPortraitUv(p - fBar));
                    if (nwA > 0.001) morphCol += nwA * sampleTileRgb(atlas, G, U.visemeIdx.x, p + fmA.xy - fBar);
                    if (nwB > 0.001) morphCol += nwB * sampleTileRgb(atlas, G, U.visemeIdx.y, p + fmB.xy - fBar);
                    if (nwC > 0.001) morphCol += nwC * sampleTileRgb(atlas, G, U.visemeIdx.z, p + fmC.xy - fBar);
                    if (nwD > 0.001) morphCol += nwD * sampleTileRgb(atlas, G, U.visemeIdx.w, p + fmD.xy - fBar);
                    if (nwS > 0.001) morphCol += nwS * sampleTileRgb(atlas, G, 15.0, p + fmS.xy - fBar);
                    finalRgb = mix(finalRgb, morphCol, activeRegion);
                }
            }

            // Upper-face brow lift and Duchenne eye warmth (tile 15)
            float posBrow = clamp(browLift, 0.0, 1.0);
            if (posBrow > 0.002 && p.y < 0.44) {
                float3 fm15 = sampleFlowMask(flow, 15.0, p);
                float upperGate = (1.0 - smoothstep(0.34, 0.43, p.y)) * fm15.z;
                if (upperGate > 0.002) {
                    float3 bBase = portraitRgb(portrait, G, patchToPortraitUv(p - posBrow * fm15.xy));
                    float3 bTile = sampleTileRgb(atlas, G, 15.0, p + (1.0 - posBrow) * fm15.xy);
                    finalRgb = mix(finalRgb, mix(bBase, bTile, posBrow), upperGate);
                }
            }

            // Eyelid blink (tile 14)
            float bw = clamp(blink, 0.0, 1.0);
            if (bw > 0.002 && pRaw.y > 0.08 && pRaw.y < 0.36) {
                float3 fm14 = sampleFlowMask(flow, 14.0, pRaw);
                if (fm14.z > 0.002) {
                    float3 eOpen = portraitRgb(portrait, G, patchToPortraitUv(p - bw * fm14.xy));
                    float3 eShut = sampleTileRgb(atlas, G, 14.0, pRaw + (1.0 - bw) * fm14.xy);
                    finalRgb = mix(finalRgb, mix(eOpen, eShut, bw), fm14.z);
                }
            }
        }

        // State-coloured rim light along the hair and shoulders
        float rimDist = length((uv - float2(0.502, 0.52)) / float2(0.39, 0.44));
        float luma = dot(finalRgb, float3(0.299, 0.587, 0.114));
        float silhouetteRim = smoothstep(0.68, 1.02, rimDist) * smoothstep(0.02, 0.18, luma)
                            * (1.0 - smoothstep(0.35, 0.65, luma));
        finalRgb += U.aura.rgb * silhouetteRim * (0.09 + U.aura.w * 0.18);

        // Feather the dark studio backdrop into the stage. The web app keys this on each pixel's luma, which dissolves
        // the knit sweater into speckles; a blurred luma (a coarse mip) fades it smoothly instead.
        float3 coarse = portrait.sample(portraitSampler, float2(uv.x, 1.0 - uv.y), level(4.0)).rgb;
        float softLuma = dot(coarse, float3(0.299, 0.587, 0.114));
        float outerRadial = sstep(1.18, 0.72, length((uv - float2(0.5, 0.48)) / float2(0.49, 0.52)));
        float bgBlend = mix(outerRadial, 1.0, smoothstep(0.04, 0.13, max(softLuma, luma * 0.5)));
        float alpha = clamp(frameAlpha * bgBlend, 0.0, 1.0);
        return float4(finalRgb * alpha, alpha);
    }
    """
}
