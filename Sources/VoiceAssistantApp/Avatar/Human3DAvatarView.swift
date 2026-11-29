import AppKit
import Metal
import SceneKit
import SwiftUI

/// Native 60 fps 3D Human Avatar View (`SceneKit`) featuring a sculpted organic head with `SCNMorpher` facial
/// blendshapes (`jawOpen`, `mouthWide`, `mouthFunnel`, `mouthPucker`, `mouthSmile`, `lipPress`, `browInnerUp`,
/// `browOuterUp`), textured radial irises with gaze saccades & natural blinks, inner oral cavity/teeth, breathing
/// torso, and articulated two-arm + five-finger hand gestures.
public struct Human3DAvatarView: NSViewRepresentable {
    public var expression: AvatarExpressionFrame
    public var turnState: AvatarTurnState
    public var compact: Bool
    public var isAnimating: Bool

    public init(
        expression: AvatarExpressionFrame,
        turnState: AvatarTurnState,
        compact: Bool = false,
        isAnimating: Bool = true
    ) {
        self.expression = expression
        self.turnState = turnState
        self.compact = compact
        self.isAnimating = isAnimating
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(compact: compact)
    }

    public func makeNSView(context: Context) -> Human3DStageNSView {
        let stage = Human3DStageNSView(coordinator: context.coordinator, isAnimating: isAnimating)
        context.coordinator.apply(expression: expression, turnState: turnState)
        return stage
    }

    public func updateNSView(_ nsView: Human3DStageNSView, context: Context) {
        context.coordinator.updateCompactFraming(compact)
        context.coordinator.apply(expression: expression, turnState: turnState)
        nsView.setAnimating(isAnimating)
        nsView.refreshForOffscreenSnapshotIfNeeded()
    }

    // MARK: - Stage Host View (60 fps Metal live + offscreen Metal snapshot support)

    public final class Human3DStageNSView: NSView {
        private let scnView = SCNView(frame: .zero)
        private unowned let coordinator: Coordinator

        init(coordinator: Coordinator, isAnimating: Bool) {
            self.coordinator = coordinator
            super.init(frame: .zero)
            scnView.scene = coordinator.scene
            scnView.pointOfView = coordinator.cameraNode
            scnView.backgroundColor = .clear
            scnView.antialiasingMode = .multisampling4X
            scnView.allowsCameraControl = false
            scnView.autoenablesDefaultLighting = false
            scnView.rendersContinuously = false
            scnView.isPlaying = isAnimating
            scnView.preferredFramesPerSecond = 60
            scnView.autoresizingMask = [.width, .height]
            addSubview(scnView)
        }

        func setAnimating(_ animating: Bool) {
            let offscreen = (window?.frame.origin.x ?? 0) < -10_000
            let shouldPlay = animating && !offscreen
            if scnView.isPlaying != shouldPlay {
                scnView.isPlaying = shouldPlay
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError()
        }

        public override func layout() {
            super.layout()
            let offscreen = (window?.frame.origin.x ?? 0) < -10_000
            scnView.isHidden = offscreen
            scnView.frame = bounds
        }

        func refreshForOffscreenSnapshotIfNeeded() {
            if (window?.frame.origin.x ?? 0) < -10_000 {
                scnView.isHidden = true
                needsDisplay = true
            } else if scnView.isHidden {
                scnView.isHidden = false
            }
        }

        public override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard (window?.frame.origin.x ?? 0) < -10_000,
                  bounds.width > 4, bounds.height > 4,
                  let snapshot = coordinator.renderSnapshot(size: bounds.size)
            else {
                return
            }
            snapshot.draw(in: bounds)
        }
    }

    // MARK: - Scene Rig Coordinator

    public final class Coordinator {
        public let scene = SCNScene()
        public let cameraNode = SCNNode()

        private let rootCharacter = SCNNode()
        private let torsoNode = SCNNode()
        private let neckNode = SCNNode()
        private let headPivot = SCNNode()
        private let headMeshNode = SCNNode()
        private let morpher: SCNMorpher

        private let leftEyePivot = SCNNode()
        private let rightEyePivot = SCNNode()
        private let leftUpperLid = SCNNode()
        private let rightUpperLid = SCNNode()
        private let lowerTeethNode = SCNNode()
        private let tongueNode = SCNNode()

        // Articulated left & right arms + hands
        private let leftShoulder = SCNNode()
        private let leftElbow = SCNNode()
        private let leftWrist = SCNNode()
        private var leftFingers: [SCNNode] = []

        private let rightShoulder = SCNNode()
        private let rightElbow = SCNNode()
        private let rightWrist = SCNNode()
        private var rightFingers: [SCNNode] = []

        private let rimLight = SCNLight()

        init(compact: Bool) {
            let builtHead = HumanSculptedMesh.buildHeadWithMorphTargets()
            self.morpher = builtHead.morpher
            headMeshNode.geometry = builtHead.baseGeometry
            headMeshNode.morpher = builtHead.morpher

            setupCamera(compact: compact)
            setupLighting()
            setupCharacterRig()
        }

        func updateCompactFraming(_ compact: Bool) {
            cameraNode.position = compact
                ? SCNVector3(0, 0.02, 1.12)
                : SCNVector3(0, -0.09, 1.62)
            cameraNode.eulerAngles = compact
                ? SCNVector3(-0.02, 0, 0)
                : SCNVector3(-0.01, 0, 0)
        }

        public func renderSnapshot(size: CGSize) -> NSImage? {
            guard let device = MTLCreateSystemDefaultDevice() else { return nil }
            let renderer = SCNRenderer(device: device, options: nil)
            renderer.scene = scene
            renderer.pointOfView = cameraNode
            renderer.autoenablesDefaultLighting = false
            return renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
        }

        func apply(expression: AvatarExpressionFrame, turnState: AvatarTurnState) {
            SCNTransaction.begin()
            SCNTransaction.disableActions = true

            // 1. Facial Blendshapes via SCNMorpher
            morpher.setWeight(CGFloat(expression.jawOpen), forTargetAt: 0)
            morpher.setWeight(CGFloat(expression.mouthWide), forTargetAt: 1)
            morpher.setWeight(CGFloat(expression.mouthFunnel), forTargetAt: 2)
            morpher.setWeight(CGFloat(expression.mouthPucker), forTargetAt: 3)
            morpher.setWeight(CGFloat(expression.mouthSmile), forTargetAt: 4)
            morpher.setWeight(CGFloat(expression.lipPress), forTargetAt: 5)
            morpher.setWeight(CGFloat(expression.browInnerUp), forTargetAt: 6)
            morpher.setWeight(CGFloat(expression.browOuterUp), forTargetAt: 7)

            // Inner lower jaw teeth & tongue track jaw opening cleanly inside the oral cavity
            let jawDrop = CGFloat(expression.jawOpen) * 0.028
            lowerTeethNode.position.y = -0.086 - jawDrop
            tongueNode.position.y = -0.090 - jawDrop * 0.85

            // 2. Eye Gaze & Natural Eyelid Blinks
            let yawEye = CGFloat(expression.gazeX) * 0.24
            let pitchEye = CGFloat(-expression.gazeY) * 0.18
            leftEyePivot.eulerAngles = SCNVector3(pitchEye, yawEye, 0)
            rightEyePivot.eulerAngles = SCNVector3(pitchEye, yawEye, 0)

            let lidScaleL = CGFloat(0.28 + expression.eyeBlinkLeft * 0.78)
            let lidScaleR = CGFloat(0.28 + expression.eyeBlinkRight * 0.78)
            leftUpperLid.scale = SCNVector3(1.06, lidScaleL, 1.02)
            rightUpperLid.scale = SCNVector3(1.06, lidScaleR, 1.02)
            leftUpperLid.position.y = 0.015 - CGFloat(expression.eyeBlinkLeft) * 0.015
            rightUpperLid.position.y = 0.015 - CGFloat(expression.eyeBlinkRight) * 0.015

            // 3. Head, Neck & Breathing Torso
            let breath = CGFloat(expression.breathingPhase)
            torsoNode.position.y = -0.34 + breath * 0.008
            torsoNode.scale = SCNVector3(1.0 + breath * 0.012, 1.0 + breath * 0.008, 1.0 + breath * 0.015)

            headPivot.eulerAngles = SCNVector3(
                CGFloat(expression.headPitch),
                CGFloat(expression.headYaw),
                CGFloat(expression.headRoll))
            neckNode.eulerAngles = SCNVector3(
                CGFloat(expression.headPitch) * 0.35,
                CGFloat(expression.headYaw) * 0.35,
                CGFloat(expression.headRoll) * 0.25)

            // 4. Expressive Two-Arm & Five-Finger Human Gestures
            let openPalm = CGFloat(expression.gestureOpenPalm)
            let beat = CGFloat(expression.gestureBeat)
            let think = CGFloat(expression.gestureThinkHand)

            // Left arm: relaxed rest -> conversational open-palm & prosodic beat visible at chest level
            let leftShoulderPitch = -0.24 - openPalm * 0.62 - beat * 0.24
            let leftShoulderRoll = 0.14 + openPalm * 0.12
            let leftShoulderYaw = 0.14 + openPalm * 0.24
            leftShoulder.eulerAngles = SCNVector3(leftShoulderPitch, leftShoulderYaw, leftShoulderRoll)
            leftElbow.eulerAngles = SCNVector3(-0.55 - openPalm * 0.92 - beat * 0.28, 0, -0.18)
            leftWrist.eulerAngles = SCNVector3(0.12 + beat * 0.18, 0.30 + openPalm * 0.55, 0.12)

            // Right arm: relaxed rest -> either conversational beat OR contemplative hand-to-chin/chest pose!
            let rightSpeechPitch = -0.26 - openPalm * 0.66 - beat * 0.26
            let rightThinkPitch: CGFloat = -0.98
            let rightPitch = rightSpeechPitch * (1.0 - think) + rightThinkPitch * think
            let rightYaw = (-0.14 - openPalm * 0.24) * (1.0 - think) + (-0.42) * think
            let rightRoll = (-0.14 - openPalm * 0.12) * (1.0 - think) + (-0.08) * think
            rightShoulder.eulerAngles = SCNVector3(rightPitch, rightYaw, rightRoll)

            let rightElbowBend = (-0.58 - openPalm * 0.95 - beat * 0.30) * (1.0 - think) + (-1.62) * think
            rightElbow.eulerAngles = SCNVector3(rightElbowBend, 0, 0.12)
            rightWrist.eulerAngles = SCNVector3(
                (0.10 + beat * 0.20) * (1.0 - think) + 0.22 * think,
                (-0.25 - openPalm * 0.55) * (1.0 - think) - 0.15 * think,
                -0.08)

            // Subtle finger curl relaxation during open-palm emphasis
            let fingerCurl = 0.28 - openPalm * 0.16 + beat * 0.06
            for (idx, finger) in leftFingers.enumerated() {
                finger.eulerAngles.x = -(fingerCurl + CGFloat(idx) * 0.03)
            }
            for (idx, finger) in rightFingers.enumerated() {
                let thinkCurl = idx == 0 ? 0.10 : 0.42
                finger.eulerAngles.x = -((fingerCurl + CGFloat(idx) * 0.03) * (1.0 - think) + thinkCurl * think)
            }

            // 5. Studio Rim Light Accent Tracks Turn State
            switch turnState {
            case .listening:
                rimLight.color = NSColor(calibratedRed: 0.24, green: 0.82, blue: 0.54, alpha: 1)
            case .speaking:
                rimLight.color = NSColor(calibratedRed: 0.44, green: 0.48, blue: 0.98, alpha: 1)
            case .thinking, .acting:
                rimLight.color = NSColor(calibratedRed: 0.94, green: 0.66, blue: 0.26, alpha: 1)
            case .error:
                rimLight.color = NSColor(calibratedRed: 0.92, green: 0.32, blue: 0.30, alpha: 1)
            default:
                rimLight.color = NSColor(calibratedRed: 0.48, green: 0.56, blue: 0.88, alpha: 1)
            }

            SCNTransaction.commit()
        }

        // MARK: Setup Helpers

        private func setupCamera(compact: Bool) {
            let camera = SCNCamera()
            camera.fieldOfView = 34
            camera.zNear = 0.1
            camera.zFar = 20
            camera.wantsHDR = true
            camera.bloomIntensity = 0.12
            cameraNode.camera = camera
            updateCompactFraming(compact)
            scene.rootNode.addChildNode(cameraNode)
        }

        private func setupLighting() {
            // Warm studio key light (front-right-above)
            let keyNode = SCNNode()
            let key = SCNLight()
            key.type = .directional
            key.intensity = 1050
            key.color = NSColor(calibratedRed: 1.0, green: 0.96, blue: 0.92, alpha: 1)
            key.castsShadow = true
            key.shadowRadius = 6
            key.shadowColor = NSColor(white: 0, alpha: 0.22)
            keyNode.light = key
            keyNode.eulerAngles = SCNVector3(-0.48, 0.46, 0)
            scene.rootNode.addChildNode(keyNode)

            // Soft cool fill light (front-left)
            let fillNode = SCNNode()
            let fill = SCNLight()
            fill.type = .directional
            fill.intensity = 460
            fill.color = NSColor(calibratedRed: 0.86, green: 0.92, blue: 1.0, alpha: 1)
            fillNode.light = fill
            fillNode.eulerAngles = SCNVector3(-0.18, -0.68, 0)
            scene.rootNode.addChildNode(fillNode)

            // Subtle ambient bounce
            let ambientNode = SCNNode()
            let ambient = SCNLight()
            ambient.type = .ambient
            ambient.intensity = 310
            ambient.color = NSColor(calibratedRed: 0.95, green: 0.93, blue: 0.96, alpha: 1)
            ambientNode.light = ambient
            scene.rootNode.addChildNode(ambientNode)

            // Dynamic back-shoulder rim light
            let rimNode = SCNNode()
            rimLight.type = .omni
            rimLight.intensity = 720
            rimLight.color = NSColor(calibratedRed: 0.48, green: 0.56, blue: 0.88, alpha: 1)
            rimNode.light = rimLight
            rimNode.position = SCNVector3(-0.65, 0.75, -0.85)
            scene.rootNode.addChildNode(rimNode)
        }

        private func setupCharacterRig() {
            scene.rootNode.addChildNode(rootCharacter)
            let skinMaterial = HumanSculptedMesh.makeSkinMaterial(texturedFace: false)

            // Torso (smart tailored charcoal-indigo blazer + crew undershirt)
            torsoNode.position = SCNVector3(0, -0.34, -0.02)
            rootCharacter.addChildNode(torsoNode)

            let blazerMaterial = SCNMaterial()
            blazerMaterial.lightingModel = .physicallyBased
            blazerMaterial.diffuse.contents = NSColor(calibratedRed: 0.14, green: 0.16, blue: 0.23, alpha: 1)
            blazerMaterial.roughness.contents = 0.72
            blazerMaterial.metalness.contents = 0.04

            let shirtMaterial = SCNMaterial()
            shirtMaterial.lightingModel = .physicallyBased
            shirtMaterial.diffuse.contents = NSColor(calibratedRed: 0.92, green: 0.93, blue: 0.96, alpha: 1)
            shirtMaterial.roughness.contents = 0.65

            let chest = SCNCapsule(capRadius: 0.185, height: 0.64)
            chest.materials = [blazerMaterial]
            let chestNode = SCNNode(geometry: chest)
            chestNode.eulerAngles.z = .pi / 2
            chestNode.scale = SCNVector3(0.95, 1.05, 0.68)
            chestNode.position = SCNVector3(0, -0.02, 0)
            torsoNode.addChildNode(chestNode)

            let abdomen = SCNCylinder(radius: 0.21, height: 0.44)
            abdomen.materials = [blazerMaterial]
            let abdomenNode = SCNNode(geometry: abdomen)
            abdomenNode.scale = SCNVector3(1.18, 1.0, 0.66)
            abdomenNode.position = SCNVector3(0, -0.22, 0)
            torsoNode.addChildNode(abdomenNode)

            let shirtV = SCNBox(width: 0.12, height: 0.22, length: 0.15, chamferRadius: 0.04)
            shirtV.materials = [shirtMaterial]
            let shirtNode = SCNNode(geometry: shirtV)
            shirtNode.position = SCNVector3(0, 0.03, 0.058)
            torsoNode.addChildNode(shirtNode)

            let collarRing = SCNTorus(ringRadius: 0.078, pipeRadius: 0.018)
            collarRing.materials = [shirtMaterial]
            let collarNode = SCNNode(geometry: collarRing)
            collarNode.position = SCNVector3(0, 0.145, 0.012)
            collarNode.scale = SCNVector3(1.05, 0.85, 1.05)
            torsoNode.addChildNode(collarNode)

            // Neck & Head Pivot (seamless collar-to-jaw connection)
            neckNode.position = SCNVector3(0, 0.17, 0.01)
            torsoNode.addChildNode(neckNode)

            let neckCylinder = SCNCylinder(radius: 0.066, height: 0.22)
            neckCylinder.materials = [skinMaterial]
            let neckMesh = SCNNode(geometry: neckCylinder)
            neckMesh.position = SCNVector3(0, 0.03, 0)
            neckNode.addChildNode(neckMesh)

            headPivot.position = SCNVector3(0, 0.155, 0.01)
            neckNode.addChildNode(headPivot)
            headPivot.addChildNode(headMeshNode)

            // Inner oral cavity + upper/lower teeth + tongue (recessed cleanly behind vermilion lips)
            let cavityMat = SCNMaterial()
            cavityMat.lightingModel = .constant
            cavityMat.diffuse.contents = NSColor(calibratedRed: 0.15, green: 0.05, blue: 0.06, alpha: 1)
            let cavity = SCNSphere(radius: 0.064)
            cavity.materials = [cavityMat]
            let cavityNode = SCNNode(geometry: cavity)
            cavityNode.scale = SCNVector3(0.95, 0.72, 0.62)
            cavityNode.position = SCNVector3(0, -0.078, 0.102)
            headPivot.addChildNode(cavityNode)

            let teethMat = SCNMaterial()
            teethMat.lightingModel = .physicallyBased
            teethMat.diffuse.contents = NSColor(calibratedRed: 0.96, green: 0.95, blue: 0.92, alpha: 1)
            teethMat.roughness.contents = 0.22

            let upperTeeth = SCNBox(width: 0.054, height: 0.011, length: 0.024, chamferRadius: 0.004)
            upperTeeth.materials = [teethMat]
            let upperTeethNode = SCNNode(geometry: upperTeeth)
            upperTeethNode.position = SCNVector3(0, -0.073, 0.126)
            headPivot.addChildNode(upperTeethNode)

            let lowerTeeth = SCNBox(width: 0.050, height: 0.010, length: 0.022, chamferRadius: 0.004)
            lowerTeeth.materials = [teethMat]
            lowerTeethNode.geometry = lowerTeeth
            lowerTeethNode.position = SCNVector3(0, -0.086, 0.124)
            headPivot.addChildNode(lowerTeethNode)

            let tongueMat = SCNMaterial()
            tongueMat.lightingModel = .physicallyBased
            tongueMat.diffuse.contents = NSColor(calibratedRed: 0.76, green: 0.36, blue: 0.38, alpha: 1)
            tongueMat.roughness.contents = 0.45
            let tongue = SCNSphere(radius: 0.024)
            tongue.materials = [tongueMat]
            tongueNode.geometry = tongue
            tongueNode.scale = SCNVector3(1.0, 0.42, 1.05)
            tongueNode.position = SCNVector3(0, -0.090, 0.118)
            headPivot.addChildNode(tongueNode)

            // Eyes & Eyelids
            setupEye(pivot: leftEyePivot, lid: leftUpperLid, x: -0.056, skinMaterial: skinMaterial)
            setupEye(pivot: rightEyePivot, lid: rightUpperLid, x: 0.056, skinMaterial: skinMaterial)

            // Sculpted Hair Volume & Ears
            setupHairAndEars(skinMaterial: skinMaterial)

            // Articulated Arms & 5-Finger Hands
            leftShoulder.position = SCNVector3(-0.27, 0.10, 0)
            torsoNode.addChildNode(leftShoulder)
            leftFingers = buildArmRig(
                shoulder: leftShoulder,
                elbow: leftElbow,
                wrist: leftWrist,
                isLeft: true,
                sleeveMaterial: blazerMaterial,
                skinMaterial: skinMaterial)

            rightShoulder.position = SCNVector3(0.27, 0.10, 0)
            torsoNode.addChildNode(rightShoulder)
            rightFingers = buildArmRig(
                shoulder: rightShoulder,
                elbow: rightElbow,
                wrist: rightWrist,
                isLeft: false,
                sleeveMaterial: blazerMaterial,
                skinMaterial: skinMaterial)
        }

        private func setupEye(pivot: SCNNode, lid: SCNNode, x: CGFloat, skinMaterial: SCNMaterial) {
            let eyeContainer = SCNNode()
            eyeContainer.position = SCNVector3(x, 0.036, 0.152)
            headPivot.addChildNode(eyeContainer)
            eyeContainer.addChildNode(pivot)

            let eyeball = SCNSphere(radius: 0.024)
            eyeball.segmentCount = 32
            let eyeMat = SCNMaterial()
            eyeMat.lightingModel = .physicallyBased
            eyeMat.diffuse.contents = HumanSculptedMesh.makeEyeTexture()
            eyeMat.roughness.contents = 0.08
            eyeMat.specular.contents = NSColor.white
            eyeball.materials = [eyeMat]
            let ballNode = SCNNode(geometry: eyeball)
            // Orient UV pole forward along +Z
            ballNode.eulerAngles = SCNVector3(CGFloat.pi / 2, 0, 0)
            pivot.addChildNode(ballNode)

            let lidGeo = SCNSphere(radius: 0.0258)
            lidGeo.segmentCount = 24
            lidGeo.materials = [skinMaterial]
            lid.geometry = lidGeo
            lid.position = SCNVector3(0, 0.022, 0.003)
            lid.scale = SCNVector3(1.05, 0.14, 1.02)
            eyeContainer.addChildNode(lid)
        }

        private func setupHairAndEars(skinMaterial: SCNMaterial) {
            let hairMat = SCNMaterial()
            hairMat.lightingModel = .physicallyBased
            hairMat.diffuse.contents = NSColor(calibratedRed: 0.13, green: 0.10, blue: 0.09, alpha: 1)
            hairMat.roughness.contents = 0.58

            // Crown & swept top hair volume
            let crown = SCNSphere(radius: 0.174)
            crown.segmentCount = 36
            crown.materials = [hairMat]
            let crownNode = SCNNode(geometry: crown)
            crownNode.position = SCNVector3(0, 0.055, -0.018)
            crownNode.scale = SCNVector3(0.96, 1.04, 1.04)
            headPivot.addChildNode(crownNode)

            let quiff = SCNCapsule(capRadius: 0.055, height: 0.23)
            quiff.materials = [hairMat]
            let quiffNode = SCNNode(geometry: quiff)
            quiffNode.eulerAngles = SCNVector3(0.18, 0.08, CGFloat.pi / 2 - 0.12)
            quiffNode.position = SCNVector3(0.01, 0.168, 0.095)
            quiffNode.scale = SCNVector3(0.85, 1.0, 0.92)
            headPivot.addChildNode(quiffNode)

            // Left & right side hair fades + sculpted ears
            for side in [-1.0 as CGFloat, 1.0 as CGFloat] {
                let temple = SCNCapsule(capRadius: 0.032, height: 0.15)
                temple.materials = [hairMat]
                let templeNode = SCNNode(geometry: temple)
                templeNode.position = SCNVector3(side * 0.145, 0.065, 0.02)
                templeNode.eulerAngles = SCNVector3(0.12, 0, side * -0.08)
                headPivot.addChildNode(templeNode)

                let ear = SCNSphere(radius: 0.034)
                ear.materials = [skinMaterial]
                let earNode = SCNNode(geometry: ear)
                earNode.scale = SCNVector3(0.42, 0.95, 0.65)
                earNode.position = SCNVector3(side * 0.156, 0.005, -0.005)
                earNode.eulerAngles = SCNVector3(0, side * -0.18, side * -0.08)
                headPivot.addChildNode(earNode)
            }
        }

        private func buildArmRig(
            shoulder: SCNNode,
            elbow: SCNNode,
            wrist: SCNNode,
            isLeft: Bool,
            sleeveMaterial: SCNMaterial,
            skinMaterial: SCNMaterial
        ) -> [SCNNode] {
            let side: CGFloat = isLeft ? -1 : 1
            let upperArm = SCNCapsule(capRadius: 0.052, height: 0.30)
            upperArm.materials = [sleeveMaterial]
            let upperMesh = SCNNode(geometry: upperArm)
            upperMesh.position = SCNVector3(0, -0.12, 0)
            shoulder.addChildNode(upperMesh)

            elbow.position = SCNVector3(0, -0.25, 0)
            shoulder.addChildNode(elbow)

            let forearm = SCNCapsule(capRadius: 0.044, height: 0.27)
            forearm.materials = [sleeveMaterial]
            let forearmMesh = SCNNode(geometry: forearm)
            forearmMesh.position = SCNVector3(0, -0.11, 0)
            elbow.addChildNode(forearmMesh)

            wrist.position = SCNVector3(0, -0.23, 0)
            elbow.addChildNode(wrist)

            // Sculpted palm
            let palm = SCNBox(width: 0.068, height: 0.078, length: 0.026, chamferRadius: 0.014)
            palm.materials = [skinMaterial]
            let palmNode = SCNNode(geometry: palm)
            palmNode.position = SCNVector3(0, -0.036, 0)
            wrist.addChildNode(palmNode)

            // Opposable thumb
            let thumbPivot = SCNNode()
            thumbPivot.position = SCNVector3(side * -0.032, -0.024, 0.010)
            thumbPivot.eulerAngles = SCNVector3(0, 0, side * 0.48)
            wrist.addChildNode(thumbPivot)
            let thumbGeo = SCNCapsule(capRadius: 0.0095, height: 0.046)
            thumbGeo.materials = [skinMaterial]
            let thumbMesh = SCNNode(geometry: thumbGeo)
            thumbMesh.position = SCNVector3(0, -0.020, 0)
            thumbPivot.addChildNode(thumbMesh)

            // Four articulated fingers
            let lengths: [CGFloat] = [0.052, 0.058, 0.054, 0.044]
            let offsets: [CGFloat] = [-0.022, -0.007, 0.008, 0.022]
            var fingers: [SCNNode] = [thumbPivot]
            for idx in 0..<4 {
                let fingerPivot = SCNNode()
                let xPos = isLeft ? -offsets[idx] : offsets[idx]
                fingerPivot.position = SCNVector3(xPos, -0.072, 0)
                wrist.addChildNode(fingerPivot)

                let len = lengths[idx]
                let fingerGeo = SCNCapsule(capRadius: 0.0082, height: len)
                fingerGeo.materials = [skinMaterial]
                let fingerMesh = SCNNode(geometry: fingerGeo)
                fingerMesh.position = SCNVector3(0, -len * 0.45, 0)
                fingerPivot.addChildNode(fingerMesh)
                fingers.append(fingerPivot)
            }
            return fingers
        }
    }
}

// MARK: - Organic Parametric Human Head Mesh + SCNMorpher Facial Blendshapes

enum HumanSculptedMesh {
    struct HeadPackage {
        let baseGeometry: SCNGeometry
        let morpher: SCNMorpher
    }

    static func buildHeadWithMorphTargets() -> HeadPackage {
        let cols = 56
        let rows = 44
        var basePositions: [SIMD3<Float>] = []
        var uvs: [SIMD2<Float>] = []
        basePositions.reserveCapacity((cols + 1) * (rows + 1))
        uvs.reserveCapacity((cols + 1) * (rows + 1))

        for r in 0...rows {
            let v = Float(r) / Float(rows) // 0 = chin/neck base, 1 = crown
            let phi = (v - 0.5) * Float.pi
            for c in 0...cols {
                let u = Float(c) / Float(cols)
                // theta = 0 at front center (+Z), +/- pi at back of head (-Z)
                let theta = (u - 0.5) * 2.0 * Float.pi
                let p = sculptedVertex(theta: theta, phi: phi)
                basePositions.append(p)
                uvs.append(SIMD2<Float>(u, 1.0 - v))
            }
        }

        var indices: [UInt32] = []
        indices.reserveCapacity(cols * rows * 6)
        let stride = cols + 1
        for r in 0..<rows {
            for c in 0..<cols {
                let i0 = UInt32(r * stride + c)
                let i1 = i0 + 1
                let i2 = UInt32((r + 1) * stride + c)
                let i3 = i2 + 1
                indices.append(contentsOf: [i0, i1, i2, i1, i3, i2])
            }
        }

        let baseGeo = makeGeometry(positions: basePositions, uvs: uvs, indices: indices)
        baseGeo.materials = [makeSkinMaterial(texturedFace: true)]

        // Build 8 blendshape morph targets on the exact same vertex topology.
        // In SceneKit, `.normalized` computes Base + sum_i w_i * (Target_i - Base), allowing all 8 weights
        // to combine simultaneously without scaling Base.
        let morpher = SCNMorpher()
        morpher.calculationMode = .normalized
        let targetKinds: [MorphKind] = [
            .jawOpen, .mouthWide, .mouthFunnel, .mouthPucker,
            .mouthSmile, .lipPress, .browInnerUp, .browOuterUp,
        ]
        morpher.targets = targetKinds.map { kind in
            let morphed = basePositions.map { pos in
                pos + morphDelta(for: pos, kind: kind)
            }
            return makeGeometry(positions: morphed, uvs: uvs, indices: indices)
        }

        return HeadPackage(baseGeometry: baseGeo, morpher: morpher)
    }

    private enum MorphKind {
        case jawOpen
        case mouthWide
        case mouthFunnel
        case mouthPucker
        case mouthSmile
        case lipPress
        case browInnerUp
        case browOuterUp
    }

    /// Anatomically proportioned human head surface with orbital sockets, nose bridge/tip, cheekbones, philtrum,
    /// parted upper/lower lips, chin prominence, and jawline.
    static func sculptedVertex(theta: Float, phi: Float) -> SIMD3<Float> {
        let cosPhi = cos(phi)
        let sinPhi = sin(phi)
        let sinTheta = sin(theta)
        let cosTheta = cos(theta)

        // Base cranial-mandibular proportions
        let jawTaper: Float = phi < 0 ? (1.0 - 0.24 * pow(abs(sinPhi), 1.35)) : (1.0 - 0.04 * sinPhi)
        let rx: Float = 0.154 * jawTaper
        let ry: Float = 0.205
        let rz: Float = 0.176 * (phi < -0.25 ? 0.92 : 1.0)

        var x = rx * cosPhi * sinTheta
        var y = ry * sinPhi
        var z = rz * cosPhi * cosTheta

        // Facial features apply smoothly on the front hemisphere (cosTheta > 0)
        if cosTheta > 0.05 {
            let frontMask = pow(max(0, cosTheta), 1.4)

            // Orbital eye sockets (x = +/-0.056, y = 0.036)
            let eyeDistL = hypot((x + 0.056) / 0.038, (y - 0.036) / 0.028)
            let eyeDistR = hypot((x - 0.056) / 0.038, (y - 0.036) / 0.028)
            let socketL = exp(-eyeDistL * eyeDistL)
            let socketR = exp(-eyeDistR * eyeDistR)
            z -= 0.018 * (socketL + socketR) * frontMask

            // Supraorbital brow ridge (y ~ 0.072)
            let browRidge = exp(-pow((y - 0.072) / 0.020, 2)) * exp(-pow(abs(x) / 0.105, 4))
            z += 0.011 * browRidge * frontMask

            // Malar cheekbones (x = +/-0.088, y = -0.005)
            let cheekL = exp(-pow((x + 0.086) / 0.045, 2) - pow((y + 0.004) / 0.038, 2))
            let cheekR = exp(-pow((x - 0.086) / 0.045, 2) - pow((y + 0.004) / 0.038, 2))
            z += 0.012 * (cheekL + cheekR) * frontMask
            x += 0.006 * (cheekR - cheekL) * frontMask

            // Nose bridge + nasal tip + alar wings
            let noseBridgeY = exp(-pow((y - 0.010) / 0.046, 2)) * exp(-pow(abs(x) / 0.019, 2))
            let noseTip = exp(-pow((y + 0.024) / 0.022, 2)) * exp(-pow(abs(x) / 0.021, 2))
            let nostrilL = exp(-pow((x + 0.018) / 0.012, 2) - pow((y + 0.030) / 0.012, 2))
            let nostrilR = exp(-pow((x - 0.018) / 0.012, 2) - pow((y + 0.030) / 0.012, 2))
            z += (0.022 * noseBridgeY + 0.030 * noseTip + 0.010 * (nostrilL + nostrilR)) * frontMask

            // Upper & lower vermilion lips + oral slit at y = -0.078
            let mouthWidthMask = exp(-pow(abs(x) / 0.044, 2.4))
            let upperLip = exp(-pow((y + 0.068) / 0.010, 2)) * mouthWidthMask
            let lowerLip = exp(-pow((y + 0.089) / 0.011, 2)) * mouthWidthMask
            let oralSlit = exp(-pow((y + 0.0785) / 0.0048, 2)) * exp(-pow(abs(x) / 0.038, 2.4))
            z += (0.014 * upperLip + 0.013 * lowerLip - 0.024 * oralSlit) * frontMask

            // Chin prominence & mentolabial fold
            let fold = exp(-pow((y + 0.112) / 0.012, 2)) * exp(-pow(x / 0.042, 2))
            let chin = exp(-pow((y + 0.145) / 0.028, 2)) * exp(-pow(x / 0.048, 2))
            z += (-0.006 * fold + 0.013 * chin) * frontMask
        }

        // Flatten bottom neck seam slightly
        if y < -0.175 {
            y = -0.175 + (y + 0.175) * 0.35
        }
        return SIMD3<Float>(x, y, z)
    }

    private static func morphDelta(for p: SIMD3<Float>, kind: MorphKind) -> SIMD3<Float> {
        guard p.z > 0.02 else { return .zero }
        let x = p.x
        let y = p.y

        // Mouth & jaw region weights
        let mouthSpan = exp(-pow(x / 0.052, 2))
        let isLowerMouth = y < -0.0785
        let lowerJawWeight = max(0, min(1, (-0.074 - y) / 0.090)) * exp(-pow(x / 0.11, 2))
        let lowerLipBand = exp(-pow((y + 0.089) / 0.018, 2)) * mouthSpan
        let upperLipBand = exp(-pow((y + 0.068) / 0.016, 2)) * mouthSpan
        let cornerL = exp(-pow((x + 0.040) / 0.020, 2) - pow((y + 0.078) / 0.022, 2))
        let cornerR = exp(-pow((x - 0.040) / 0.020, 2) - pow((y + 0.078) / 0.022, 2))
        let corners = cornerL + cornerR

        switch kind {
        case .jawOpen:
            let drop = (0.040 * lowerLipBand + 0.034 * lowerJawWeight) * (isLowerMouth ? 1.0 : 0.0)
            let liftUpper = 0.006 * upperLipBand
            return SIMD3<Float>(0, -drop + liftUpper, -drop * 0.25)

        case .mouthWide:
            let signX: Float = x >= 0 ? 1 : -1
            let widen = 0.016 * (upperLipBand + lowerLipBand + corners)
            return SIMD3<Float>(signX * widen, 0.004 * corners, -0.004 * (upperLipBand + lowerLipBand))

        case .mouthFunnel:
            let signX: Float = x >= 0 ? 1 : -1
            let lipWeight = upperLipBand + lowerLipBand
            let separateY: Float = isLowerMouth ? -0.010 * lowerLipBand : 0.009 * upperLipBand
            return SIMD3<Float>(-signX * 0.011 * lipWeight, separateY, 0.015 * lipWeight)

        case .mouthPucker:
            let signX: Float = x >= 0 ? 1 : -1
            let lipWeight = upperLipBand + lowerLipBand
            return SIMD3<Float>(-signX * 0.015 * lipWeight, 0, 0.016 * lipWeight)

        case .mouthSmile:
            let signX: Float = x >= 0 ? 1 : -1
            let cheekLift = exp(-pow((abs(x) - 0.075) / 0.038, 2) - pow((y + 0.015) / 0.038, 2))
            return SIMD3<Float>(
                signX * 0.011 * corners,
                0.013 * corners + 0.007 * cheekLift,
                0.005 * cheekLift)

        case .lipPress:
            let pullToCenter = (-0.0785 - y) * 0.55 * (upperLipBand + lowerLipBand)
            return SIMD3<Float>(0, pullToCenter, -0.005 * (upperLipBand + lowerLipBand))

        case .browInnerUp:
            let innerBrow = exp(-pow((abs(x) - 0.032) / 0.026, 2) - pow((y - 0.074) / 0.022, 2))
            return SIMD3<Float>(0, 0.014 * innerBrow, 0.003 * innerBrow)

        case .browOuterUp:
            let outerBrow = exp(-pow((abs(x) - 0.074) / 0.028, 2) - pow((y - 0.072) / 0.022, 2))
            return SIMD3<Float>(0, 0.012 * outerBrow, 0.002 * outerBrow)
        }
    }

    private static func makeGeometry(
        positions: [SIMD3<Float>],
        uvs: [SIMD2<Float>],
        indices: [UInt32]
    ) -> SCNGeometry {
        var normals = [SIMD3<Float>](repeating: .zero, count: positions.count)
        var t = 0
        while t + 2 < indices.count {
            let i0 = Int(indices[t])
            let i1 = Int(indices[t + 1])
            let i2 = Int(indices[t + 2])
            let e1 = positions[i1] - positions[i0]
            let e2 = positions[i2] - positions[i0]
            let n = simd_cross(e1, e2)
            normals[i0] += n
            normals[i1] += n
            normals[i2] += n
            t += 3
        }
        for i in 0..<normals.count {
            let len = simd_length(normals[i])
            normals[i] = len > 1e-6 ? (normals[i] / len) : SIMD3<Float>(0, 0, 1)
        }

        let posData = positions.withUnsafeBufferPointer { Data(buffer: $0) }
        let normData = normals.withUnsafeBufferPointer { Data(buffer: $0) }
        let uvData = uvs.withUnsafeBufferPointer { Data(buffer: $0) }
        let idxData = indices.withUnsafeBufferPointer { Data(buffer: $0) }

        let posSource = SCNGeometrySource(
            data: posData,
            semantic: .vertex,
            vectorCount: positions.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<SIMD3<Float>>.stride)

        let normSource = SCNGeometrySource(
            data: normData,
            semantic: .normal,
            vectorCount: normals.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<SIMD3<Float>>.stride)

        let uvSource = SCNGeometrySource(
            data: uvData,
            semantic: .texcoord,
            vectorCount: uvs.count,
            usesFloatComponents: true,
            componentsPerVector: 2,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<SIMD2<Float>>.stride)

        let element = SCNGeometryElement(
            data: idxData,
            primitiveType: .triangles,
            primitiveCount: indices.count / 3,
            bytesPerIndex: MemoryLayout<UInt32>.size)

        return SCNGeometry(sources: [posSource, normSource, uvSource], elements: [element])
    }

    static func makeSkinMaterial(texturedFace: Bool) -> SCNMaterial {
        let mat = SCNMaterial()
        mat.lightingModel = .physicallyBased
        if texturedFace {
            mat.diffuse.contents = makeFaceSkinTexture()
            mat.transparencyMode = .aOne
            mat.writesToDepthBuffer = true
        } else {
            mat.diffuse.contents = NSColor(calibratedRed: 0.87, green: 0.69, blue: 0.58, alpha: 1)
        }
        mat.roughness.contents = 0.48
        mat.metalness.contents = 0.02
        // Warm dermal subsurface scattering glow
        mat.emission.contents = NSColor(calibratedRed: 0.10, green: 0.035, blue: 0.025, alpha: 1)
        return mat
    }

    /// Generates a 512x512 natural facial complexion map with almond eye apertures & parted oral aperture so the 3D
    /// eyeballs, eyelids, teeth, and tongue render anatomically inside the sockets and lips.
    private static func makeFaceSkinTexture() -> NSImage {
        let size = NSSize(width: 512, height: 512)
        let image = NSImage(size: size)
        image.lockFocus()
        if let ctx = NSGraphicsContext.current?.cgContext {
            // Base warm human skin tone
            ctx.setFillColor(NSColor(calibratedRed: 0.88, green: 0.70, blue: 0.59, alpha: 1).cgColor)
            ctx.fill(CGRect(origin: .zero, size: size))

            // Subtle forehead & chin tonal variation
            drawSoftSpot(
                ctx: ctx, center: CGPoint(x: 256, y: 340), rx: 140, ry: 75,
                color: NSColor(calibratedRed: 0.92, green: 0.76, blue: 0.65, alpha: 0.35))

            // Natural cheek blush (left & right around u=0.41 / 0.59, y=245)
            for cx in [205.0, 307.0] {
                drawSoftSpot(
                    ctx: ctx, center: CGPoint(x: cx, y: 245), rx: 38, ry: 28,
                    color: NSColor(calibratedRed: 0.84, green: 0.45, blue: 0.42, alpha: 0.28))
            }

            // Soft feathered eyebrows (u around 0.43 & 0.57, y around 312)
            ctx.setFillColor(NSColor(calibratedRed: 0.16, green: 0.12, blue: 0.10, alpha: 0.88).cgColor)
            let leftBrow = NSBezierPath()
            leftBrow.move(to: CGPoint(x: 204, y: 308))
            leftBrow.curve(to: CGPoint(x: 242, y: 312), controlPoint1: CGPoint(x: 216, y: 318), controlPoint2: CGPoint(x: 233, y: 317))
            leftBrow.curve(to: CGPoint(x: 204, y: 304), controlPoint1: CGPoint(x: 232, y: 307), controlPoint2: CGPoint(x: 216, y: 307))
            leftBrow.close()
            leftBrow.fill()

            let rightBrow = NSBezierPath()
            rightBrow.move(to: CGPoint(x: 308, y: 308))
            rightBrow.curve(to: CGPoint(x: 270, y: 312), controlPoint1: CGPoint(x: 296, y: 318), controlPoint2: CGPoint(x: 279, y: 317))
            rightBrow.curve(to: CGPoint(x: 308, y: 304), controlPoint1: CGPoint(x: 280, y: 307), controlPoint2: CGPoint(x: 296, y: 307))
            rightBrow.close()
            rightBrow.fill()

            // Natural vermilion lips & parted oral aperture (around x=256, y=192)
            drawSoftSpot(
                ctx: ctx, center: CGPoint(x: 256, y: 192), rx: 28, ry: 12,
                color: NSColor(calibratedRed: 0.72, green: 0.36, blue: 0.38, alpha: 0.88))

            // Sleek almond eye lash rims + transparent socket cutouts so 3D eyes/lids look relaxed & human
            for eyeX in [225.2, 286.8] {
                let lashRect = CGRect(x: eyeX - 12.2, y: 284.8 - 5.6, width: 24.4, height: 11.2)
                ctx.setFillColor(NSColor(calibratedRed: 0.16, green: 0.11, blue: 0.10, alpha: 0.90).cgColor)
                ctx.fillEllipse(in: lashRect.insetBy(dx: -1.3, dy: -1.5))

                ctx.saveGState()
                ctx.setBlendMode(.clear)
                ctx.fillEllipse(in: lashRect)
                ctx.restoreGState()
            }

            // Subtle oral parting slit so morphing jawOpen reveals 3D upper/lower teeth & tongue naturally
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            ctx.fillEllipse(in: CGRect(x: 256 - 12.5, y: 192 - 1.5, width: 25.0, height: 3.0))
            ctx.restoreGState()
        }
        image.unlockFocus()
        return image
    }

    /// Generates an eyeball texture with sclera, limbal ring, warm hazel-blue iris fibers, pupil, and catchlight.
    static func makeEyeTexture() -> NSImage {
        let size = NSSize(width: 256, height: 256)
        let image = NSImage(size: size)
        image.lockFocus()
        if let ctx = NSGraphicsContext.current?.cgContext {
            // Sclera
            ctx.setFillColor(NSColor(calibratedRed: 0.97, green: 0.96, blue: 0.95, alpha: 1).cgColor)
            ctx.fill(CGRect(origin: .zero, size: size))

            // SCNSphere pole at top of UV (v -> 1) maps to +Y (rotated to +Z forward)
            // Paint iris band near top pole (y: 212..256 across all u)
            ctx.setFillColor(NSColor(calibratedRed: 0.18, green: 0.28, blue: 0.36, alpha: 1).cgColor)
            ctx.fill(CGRect(x: 0, y: 210, width: 256, height: 46))

            ctx.setFillColor(NSColor(calibratedRed: 0.34, green: 0.48, blue: 0.56, alpha: 1).cgColor)
            ctx.fill(CGRect(x: 0, y: 216, width: 256, height: 24))

            // Pupil at pole (y: 236..256)
            ctx.setFillColor(NSColor(calibratedRed: 0.05, green: 0.05, blue: 0.07, alpha: 1).cgColor)
            ctx.fill(CGRect(x: 0, y: 236, width: 256, height: 20))
        }
        image.unlockFocus()
        return image
    }

    private static func drawSoftSpot(ctx: CGContext, center: CGPoint, rx: CGFloat, ry: CGFloat, color: NSColor) {
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.scaleBy(x: rx, y: ry)
        let colors = [color.cgColor, color.withAlphaComponent(0).cgColor] as CFArray
        if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
            ctx.drawRadialGradient(
                grad, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1.0,
                options: .drawsAfterEndLocation)
        }
        ctx.restoreGState()
    }
}
