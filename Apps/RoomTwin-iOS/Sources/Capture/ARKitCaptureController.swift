import ARKit
import AVFoundation
import CoreImage
import Foundation
import ImageIO
import Metal
import RoomTwinCore
import UIKit
import UniformTypeIdentifiers
import simd

private struct UncheckedPixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

private struct UncheckedARFrameBox: @unchecked Sendable {
    let frame: ARFrame?
}

/// Non-isolated helper to invoke ARKit's Obj-C high-res capture callback outside `@MainActor`,
/// preventing Swift 6 runtime executor crashes when ARKit delivers on a background queue.
private enum ARSessionAsyncHelper {
    static func captureHighResolutionFrame(sessionBox: UncheckedARSessionBox) async -> (frame: UncheckedARFrameBox, errorMessage: String?) {
        await withCheckedContinuation { continuation in
            sessionBox.session.captureHighResolutionFrame { frame, error in
                continuation.resume(returning: (UncheckedARFrameBox(frame: frame), error?.localizedDescription))
            }
        }
    }
}

private struct UncheckedARSessionBox: @unchecked Sendable {
    let session: ARSession
}

public enum CameraAuthorizationState: String, Sendable {
    case unknown
    case authorized
    case denied
    case unavailable
}

@MainActor
public final class ARKitCaptureController: NSObject, ObservableObject, ARSessionDelegate {
    @Published public private(set) var cameraAuthState: CameraAuthorizationState = .unknown
    @Published public private(set) var isRunning = false
    @Published public private(set) var isSimulatorDemoMode = false
    @Published public private(set) var fps: Double = 0
    @Published public private(set) var roiSharpness: Double = 0
    @Published public private(set) var capturedCount: Int = 0
    @Published public private(set) var currentEpochIndex: Int = 1
    @Published public private(set) var lastStatusMessage: String = "Checking camera permission..."
    @Published public private(set) var convergenceBanner: String?
    @Published public private(set) var activeBundleURL: URL?
    @Published public private(set) var latestVerificationSummary: String?

    // --- S1 Live Geometry, Auto-Capture & Personal Asset Library ---
    @Published public var autoCaptureEnabled: Bool = true
    @Published public private(set) var autoCapturePhase: AutoCapturePhase = .searching
    @Published public private(set) var autoCaptureProgress: Double = 0.0
    @Published public private(set) var autoCaptureGuidance: String = "Aim ROI box at target object"
    @Published public private(set) var activePrimitive: PrimitiveBoxState?
    @Published public private(set) var libraryAssets: [PersonalObjectAsset] = []
    @Published public var selectedAssetForFitId: String?

    // --- S1 Ruler & Stationery Calibration, 2D Cut, 4-DoF Relocalize, Side-Profile Check ---
    @Published public private(set) var calibrationTools: [CalibrationTargetRecord] = []
    @Published public var selectedToolId: String = "preset-steel-ruler-300"
    @Published public var isRulerTapMode: Bool = false
    @Published public private(set) var rulerTapScreenPoints: [CGPoint] = []
    @Published public private(set) var rulerEndpointsWorld: (SIMD3<Double>, SIMD3<Double>)?
    @Published public private(set) var latestRulerSolution: RulerScaleSolution?

    @Published public var is2DCutMode: Bool = false
    @Published public private(set) var cutLineNormalized: (CGPoint, CGPoint)?

    @Published public var is4DoFAlignMode: Bool = false
    @Published public var sideProfileCheckFace: PrimitiveFace?
    @Published public private(set) var latestFlatnessResult: FlatnessAssessmentResult?

    // Virtual Slot Fit interactive controls (in millimeters for UX clarity)
    @Published public var showVirtualSlotOverlay: Bool = false
    @Published public var slotWidthMM: Double = 620.0
    @Published public var slotStdMM: Double = 4.0
    @Published public var requiredMarginMM: Double = 3.0
    @Published public var sharedScaleCorrelation: Bool = false

    // Gravity 4-DoF lock & independent manual gravity correction switch
    @Published public var gravityCorrectionMode: Bool = false {
        didSet {
            geometryEngine.setGravityCorrectionMode(gravityCorrectionMode)
            syncGravityRecordToWriter()
        }
    }
    @Published public var manualPitchDegrees: Double = 0 {
        didSet { applyManualGravityOffsets() }
    }
    @Published public var manualRollDegrees: Double = 0 {
        didSet { applyManualGravityOffsets() }
    }

    public let session = ARSession()
    public let geometryEngine = GeometryEngineBridge()
    private let autoCaptureSM = AutoCaptureStateMachine()
    private let imuRecorder = IMURecorder(maxSamples: 400)
    private let ciContext = CIContext()
    private let assetStore: PersonalAssetStore
    private let toolkitStore: CalibrationToolkitStore
    private var writer: ObservationBundleWriter?
    private var sessionId = UUID().uuidString
    private var hasStartedARSessionOnce = false

    private var fpsWindowStart: Double = 0
    private var fpsWindowFrames: Int = 0
    private var frameCounter: Int = 0
    private var currentPixelBuffer: CVPixelBuffer?
    private var latestCameraTransform: simd_float4x4 = matrix_identity_float4x4
    private var latestPortraitViewMatrix: simd_float4x4 = matrix_identity_float4x4
    private var latestProjectionMatrix: simd_float4x4 = matrix_identity_float4x4
    private var latestUVCorners: (SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>) = (
        SIMD2<Float>(0, 1), SIMD2<Float>(1, 1), SIMD2<Float>(0, 0), SIMD2<Float>(1, 0)
    )
    private var latestSensorROIRect: SIMD4<Float> = SIMD4<Float>(0.2, 0.2, 0.8, 0.8)
    private var lastViewportSize: CGSize = CGSize(width: 1179, height: 2556)
    private var liveSampledWorldPoints: [SIMD3<Float>] = []
    private var latestROIPointsDouble: [SIMD3<Double>] = []
    private var simOrbitPhase: Float = 0.35
    private var simViewStepIndex: Int = 0

    public override init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let assetsDir = docs.appendingPathComponent("RoomTwinAssets", isDirectory: true)
        self.assetStore = PersonalAssetStore(fileURL: assetsDir.appendingPathComponent("personal_assets.cbor"))
        self.toolkitStore = CalibrationToolkitStore(fileURL: assetsDir.appendingPathComponent("calibration_toolkit.cbor"))
        super.init()
        session.delegate = self
        self.libraryAssets = (try? assetStore.loadAll()) ?? []
        self.calibrationTools = (try? toolkitStore.loadAll()) ?? CalibrationTargetRecord.defaultEverydayPresets()
        if let first = calibrationTools.first {
            self.selectedToolId = first.id
        }
    }

    /// Requests camera authorization cleanly before starting ARKit or hardware probes.
    public func requestCameraPermissionAndStart() async -> DeviceCapabilityProfile {
        guard ARWorldTrackingConfiguration.isSupported else {
            cameraAuthState = .unavailable
            isSimulatorDemoMode = true
            lastStatusMessage = "Simulator S1 Interactive Demo active"
            let profile = HardwareCapabilityProbe.runProbe(probeRAWFormats: false)
            prepareNewBundleIfNeeded(capabilityProfile: profile)
            setupSimulatorDemoScene()
            return profile
        }

        let currentStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let granted: Bool
        switch currentStatus {
        case .authorized:
            granted = true
        case .notDetermined:
            lastStatusMessage = "Requesting camera permission..."
            granted = await AVCaptureDevice.requestAccess(for: .video)
        case .denied, .restricted:
            granted = false
        @unknown default:
            granted = false
        }

        guard granted else {
            cameraAuthState = .denied
            lastStatusMessage = "Camera permission denied — enable in Settings"
            return HardwareCapabilityProbe.runProbe(probeRAWFormats: false)
        }

        cameraAuthState = .authorized
        let profile = HardwareCapabilityProbe.runProbe(probeRAWFormats: true)
        startSession(with: profile)
        return profile
    }

    public func startSession(with capabilityProfile: DeviceCapabilityProfile? = nil, resetCoordinateFrame: Bool = false) {
        guard !isRunning else { return }
        guard ARWorldTrackingConfiguration.isSupported else {
            cameraAuthState = .unavailable
            isSimulatorDemoMode = true
            prepareNewBundleIfNeeded(capabilityProfile: capabilityProfile)
            setupSimulatorDemoScene()
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            cameraAuthState = .denied
            lastStatusMessage = "Camera permission required"
            return
        }

        prepareNewBundleIfNeeded(capabilityProfile: capabilityProfile)

        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        if !hasStartedARSessionOnce {
            session.run(config, options: [.resetTracking, .removeExistingAnchors])
            hasStartedARSessionOnce = true
        } else if resetCoordinateFrame {
            sessionId = UUID().uuidString
            currentEpochIndex += 1
            writer?.addAnchorEpoch(
                AnchorEpochRecord(
                    epochId: "epoch-\(currentEpochIndex)",
                    targetId: "scene-anchor",
                    sessionId: sessionId,
                    status: .unverified
                )
            )
            session.run(config, options: [.resetTracking, .removeExistingAnchors])
        } else {
            session.run(config)
        }
        imuRecorder.start(hz: 100.0)
        isRunning = true
        lastStatusMessage = "Live S1 scan active — move around object"
    }

    public func stopSession() {
        guard isRunning else { return }
        session.pause()
        imuRecorder.stop()
        isRunning = false
        lastStatusMessage = "ARKit paused"
    }

    public func bumpPlacementEpoch() {
        currentEpochIndex += 1
        let epochId = "epoch-\(currentEpochIndex)"
        writer?.addAnchorEpoch(
            AnchorEpochRecord(
                epochId: epochId,
                targetId: "scene-anchor",
                sessionId: sessionId,
                status: .moved
            ))
        lastStatusMessage = "New Placement Epoch (\(epochId)) — old tags detached"
    }

    public func resetGravityManualCorrection() {
        manualPitchDegrees = 0
        manualRollDegrees = 0
        geometryEngine.resetGravityOffsets()
        syncGravityRecordToWriter()
    }

    // MARK: - S1 Single-Object Scanning, Editing & Personal Asset Library

    public func resetActiveObject() {
        geometryEngine.resetActivePrimitive()
        autoCaptureSM.reset()
        activePrimitive = nil
        liveSampledWorldPoints.removeAll()
        latestROIPointsDouble.removeAll()
        convergenceBanner = nil
        lastStatusMessage = "Object reset — aim ROI at new target"
        if isSimulatorDemoMode {
            simViewStepIndex = 0
            setupSimulatorDemoScene()
        }
    }

    /// Places a starter primitive 1.2m directly ahead if no depth points have initialized one yet.
    public func placeTargetInFrontOfCamera() {
        let camPos = SIMD3<Double>(
            Double(latestCameraTransform.columns.3.x),
            Double(latestCameraTransform.columns.3.y),
            Double(latestCameraTransform.columns.3.z)
        )
        let camForward = -SIMD3<Double>(
            Double(latestCameraTransform.columns.2.x),
            Double(latestCameraTransform.columns.2.y),
            Double(latestCameraTransform.columns.2.z)
        )
        let horizForward = simd_normalize(SIMD3<Double>(camForward.x, 0, camForward.z))
        let pos = camPos + simd_normalize(camForward) * 1.15
        let yaw = atan2(-horizForward.x, -horizForward.z)
        geometryEngine.initializeActivePrimitive(centerWorld: pos, yawRadians: yaw, extentsMeters: SIMD3<Double>(0.50, 0.65, 0.38))
        activePrimitive = geometryEngine.activePrimitiveState()
        lastStatusMessage = "Initialized starter wireframe 1.15m ahead"
    }

    public func setFaceHypothesis(_ face: PrimitiveFace, hypothesis: FaceHypothesisKind, offsetMM: Double = 0) {
        let updated = geometryEngine.setFaceHypothesis(face: face, hypothesis: hypothesis, offsetMeters: offsetMM / 1000.0)
        activePrimitive = updated
        lastStatusMessage = "\(face.displayName) → \(hypothesis.displayName)"
    }

    public func trimFace(_ face: PrimitiveFace, deltaMM: Double) {
        let updated = geometryEngine.trimFace(face, deltaMeters: deltaMM / 1000.0)
        activePrimitive = updated
        lastStatusMessage = String(format: "Trimmed %@ by %+.0fmm", face.displayName, deltaMM)
    }

    public func applyManualDimension(axis: Int, measuredMM: Double, stdMM: Double = 1.0) {
        let prev = activePrimitive
        let updated = geometryEngine.applyManualDimension(
            axis: axis,
            measuredMeters: measuredMM / 1000.0,
            instrumentStdMeters: max(0.2, stdMM) / 1000.0
        )
        activePrimitive = updated
        let label = axis == 0 ? "W" : (axis == 1 ? "H" : "D")
        if let prev {
            let oldStd = (axis == 0 ? prev.widthStdMeters : (axis == 1 ? prev.heightStdMeters : prev.depthStdMeters)) * 1000.0
            let newStd = (axis == 0 ? updated.widthStdMeters : (axis == 1 ? updated.heightStdMeters : updated.depthStdMeters)) * 1000.0
            convergenceBanner = String(format: "Ruler %@=%.0fmm · σ %.1f → %.1fmm", label, measuredMM, oldStd, newStd)
        }
        lastStatusMessage = "Applied manual ruler constraint (\(label))"
    }

    /// Saves the currently scanned single object directly into the user's lightweight personal library.
    public func saveActiveObjectToLibrary(name: String, rigidity: ObjectRigidity, isReference: Bool, swingMM: Double = 0) {
        guard let prim = activePrimitive, prim.initialized else {
            lastStatusMessage = "Scan or initialize an object first"
            return
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanName.isEmpty ? "Object #\(libraryAssets.count + 1)" : cleanName
        let asset = PersonalObjectAsset(
            name: finalName,
            category: isReference ? "reference" : "furniture",
            rigidity: rigidity,
            isReferenceItem: isReference,
            primitive: prim,
            articulatedSwingMeters: max(0, swingMM) / 1000.0,
            sourceBundleId: activeBundleURL?.deletingPathExtension().lastPathComponent
        )
        do {
            libraryAssets = try assetStore.upsert(asset)
            selectedAssetForFitId = asset.id
            lastStatusMessage = "Saved '\(finalName)' to Personal Library"
        } catch {
            lastStatusMessage = "Library save error: \(error.localizedDescription)"
        }
    }

    /// Quick-registers an everyday item on hand (e.g. laptop, box, book) with known dimensions as a personal reference.
    public func addManualReferenceToLibrary(name: String, widthMM: Double, heightMM: Double, depthMM: Double, stdMM: Double = 1.5) {
        let tempEngine = GeometryEngineBridge()
        tempEngine.initializeActivePrimitive(
            centerWorld: SIMD3<Double>(0, 0, -1.2),
            yawRadians: 0,
            extentsMeters: SIMD3<Double>(widthMM / 1000.0, heightMM / 1000.0, depthMM / 1000.0)
        )
        _ = tempEngine.applyManualDimension(axis: 0, measuredMeters: widthMM / 1000.0, instrumentStdMeters: stdMM / 1000.0)
        _ = tempEngine.applyManualDimension(axis: 1, measuredMeters: heightMM / 1000.0, instrumentStdMeters: stdMM / 1000.0)
        let prim = tempEngine.applyManualDimension(axis: 2, measuredMeters: depthMM / 1000.0, instrumentStdMeters: stdMM / 1000.0)

        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let asset = PersonalObjectAsset(
            name: cleanName.isEmpty ? "Reference Item" : cleanName,
            category: "reference",
            rigidity: .static,
            isReferenceItem: true,
            primitive: prim
        )
        do {
            libraryAssets = try assetStore.upsert(asset)
            selectedAssetForFitId = asset.id
            lastStatusMessage = "Added personal reference '\(asset.name)'"
        } catch {
            lastStatusMessage = "Reference save error: \(error.localizedDescription)"
        }
    }

    public func deleteLibraryAsset(id: String) {
        do {
            libraryAssets = try assetStore.delete(id: id)
            if selectedAssetForFitId == id { selectedAssetForFitId = nil }
        } catch {
            lastStatusMessage = "Delete error: \(error.localizedDescription)"
        }
    }

    // MARK: - Ruler & Stationery Calibration, 2D Cut, 4-DoF Relocalize, Side-Profile Check

    public var selectedCalibrationTool: CalibrationTargetRecord? {
        calibrationTools.first { $0.id == selectedToolId } ?? calibrationTools.first
    }

    public func registerCustomCalibrationTool(
        name: String,
        kind: CalibrationToolKind,
        measuredLengthMM: Double,
        thicknessMM: Double,
        toleranceMM: Double,
        parentToolId: String?
    ) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = CalibrationTargetRecord(
            name: clean.isEmpty ? kind.displayName : clean,
            kind: kind,
            nominalLengthMeters: measuredLengthMM / 1000.0,
            measuredLengthMeters: measuredLengthMM / 1000.0,
            thicknessOffsetMeters: max(0.0, thicknessMM) / 1000.0,
            toleranceMeters: max(0.1, toleranceMM) / 1000.0,
            isTransparentOrGlossy: kind == .plasticRuler || kind == .setSquare45 || kind == .setSquare3060,
            parentScaleToolId: parentToolId
        )
        do {
            calibrationTools = try toolkitStore.upsert(record)
            selectedToolId = record.id
            lastStatusMessage = "Registered tool '\(record.name)'"
        } catch {
            lastStatusMessage = "Tool save error: \(error.localizedDescription)"
        }
    }

    public func clearRulerMeasurement() {
        rulerTapScreenPoints.removeAll()
        rulerEndpointsWorld = nil
        latestRulerSolution = nil
    }

    /// Handles a normalized screen tap (0..1, 0..1) in Ruler Calibration mode:
    /// unprojects via LiDAR depth (or active object front plane fallback) and solves thickness-compensated scale.
    public func handleRulerScreenTap(normalizedPoint: CGPoint) {
        guard let tool = selectedCalibrationTool else { return }
        if rulerTapScreenPoints.count >= 2 {
            clearRulerMeasurement()
        }
        rulerTapScreenPoints.append(normalizedPoint)

        if rulerTapScreenPoints.count == 1 {
            lastStatusMessage = "Ruler point A set — tap opposite end of \(tool.name)"
            return
        }

        let pA = unprojectNormalizedScreenPoint(rulerTapScreenPoints[0])
        let pB = unprojectNormalizedScreenPoint(rulerTapScreenPoints[1])
        guard let pA, let pB else {
            lastStatusMessage = "Could not unproject ruler endpoints — move closer"
            return
        }
        rulerEndpointsWorld = (pA, pB)
        let camPos = currentCameraWorldPosition()
        if let sol = RulerCalibrationSolver.solve(
            pointAWorld: pA,
            pointBWorld: pB,
            cameraWorldPos: camPos,
            tool: tool,
            allTools: calibrationTools
        ) {
            latestRulerSolution = sol
            lastStatusMessage = String(
                format: "Ruler %.1fmm vs %.1fmm (scale %.4f, %+.1f%%)",
                sol.thicknessCompensatedMeters * 1000.0,
                sol.trueLengthMeters * 1000.0,
                sol.scaleFactor,
                sol.relativeErrorPercent
            )
        } else {
            lastStatusMessage = "Endpoints too close — tap across full ruler span"
        }
    }

    public func applyLatestRulerCalibration() {
        guard let sol = latestRulerSolution else {
            lastStatusMessage = "Tap 2 ruler endpoints on screen first"
            return
        }
        let prev = activePrimitive
        let updated = geometryEngine.applyScaleCalibration(
            scaleFactor: sol.scaleFactor,
            relativeScaleStd: sol.relativeScaleStd,
            provenanceRootHash: sol.provenanceRootHash
        )
        activePrimitive = updated
        if let prev, prev.initialized {
            convergenceBanner = String(
                format: "Scale ×%.4f (%@) · W σ %.1f → %.1fmm",
                sol.scaleFactor,
                sol.toolName,
                prev.widthStdMeters * 1000.0,
                updated.widthStdMeters * 1000.0
            )
        }
        lastStatusMessage = "Applied \(sol.toolName) scale (root: \(sol.provenanceRootId))"
    }

    /// 2D Screen Cut Line: masks out ROI points on the far side of the drawn cut line (stripping sticky wall/table).
    public func apply2DScreenCutLine(startNormalized: CGPoint, endNormalized: CGPoint) {
        cutLineNormalized = (startNormalized, endNormalized)
        let dx = Double(endNormalized.x - startNormalized.x)
        let dy = Double(endNormalized.y - startNormalized.y)
        guard hypot(dx, dy) > 0.05 else { return }

        // Keep points on the same side of the cut line as screen center (0.5, 0.5).
        let centerCross = dx * (0.5 - Double(startNormalized.y)) - dy * (0.5 - Double(startNormalized.x))
        let keepSign: Double = centerCross >= 0 ? 1.0 : -1.0

        let vp = currentViewProjectionMatrix()
        let filtered = latestROIPointsDouble.filter { wp in
            let clip = vp * SIMD4<Float>(Float(wp.x), Float(wp.y), Float(wp.z), 1.0)
            guard clip.w > 0.001 else { return false }
            let nx = Double((clip.x / clip.w) * 0.5 + 0.5)
            let ny = Double(0.5 - (clip.y / clip.w) * 0.5)
            let side = dx * (ny - Double(startNormalized.y)) - dy * (nx - Double(startNormalized.x))
            return side * keepSign >= 0
        }

        guard filtered.count >= 16 else {
            lastStatusMessage = "2D cut left too few points — draw closer to object edge"
            return
        }
        latestROIPointsDouble = filtered
        liveSampledWorldPoints = filtered.map { SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z)) }
        geometryEngine.resetActivePrimitive()
        activePrimitive = geometryEngine.ingestDepthPoints(filtered, cameraWorldPos: currentCameraWorldPosition(), depthNoiseMeters: 0.015)
        lastStatusMessage = "2D Cut applied — kept \(filtered.count) object points"
    }

    public func clear2DCutLine() {
        cutLineNormalized = nil
        lastStatusMessage = "2D Cut cleared"
    }

    /// 4-DoF Translucent Overlay Manual Relocalization (X/Z/Y/Yaw with gravity locked).
    public func shift4DoF(dxMM: Double = 0, dyMM: Double = 0, dzMM: Double = 0, dYawDeg: Double = 0) {
        let updated = geometryEngine.shiftPrimitive4DoF(
            deltaWorld: SIMD3<Double>(dxMM / 1000.0, dyMM / 1000.0, dzMM / 1000.0),
            deltaYawRadians: dYawDeg * .pi / 180.0
        )
        activePrimitive = updated
        lastStatusMessage = String(format: "4-DoF Align (ΔX%+.0f ΔZ%+.0f ΔY%+.0fmm, ΔYaw%+.0f°)", dxMM, dzMM, dyMM, dYawDeg)
    }

    public func snapRefineAfterRelocalize() {
        guard !latestROIPointsDouble.isEmpty else {
            lastStatusMessage = "No live ROI points to snap-refine"
            return
        }
        activePrimitive = geometryEngine.ingestDepthPoints(
            latestROIPointsDouble,
            cameraWorldPos: currentCameraWorldPosition(),
            depthNoiseMeters: 0.014
        )
        is4DoFAlignMode = false
        lastStatusMessage = "Snap-refined aligned wireframe against live depth"
    }

    /// Side-Profile Flatness / Bump Verification along the selected face plane.
    public func runSideProfileFlatnessCheck(face: PrimitiveFace) {
        sideProfileCheckFace = face
        let res = geometryEngine.evaluateFaceFlatness(face: face, worldPoints: latestROIPointsDouble)
        latestFlatnessResult = res
        if res.sampleCount == 0 {
            lastStatusMessage = "No points near \(face.displayName) — view face obliquely/side-on"
        } else {
            lastStatusMessage = String(
                format: "%@ flatness (%d pts): +%.1fmm bump, -%.1fmm recess, RMS %.1fmm",
                face.displayName,
                res.sampleCount,
                res.maxProtrusionMeters * 1000.0,
                res.maxRecessMeters * 1000.0,
                res.rmsMeters * 1000.0
            )
        }
    }

    private func currentCameraWorldPosition() -> SIMD3<Double> {
        if isSimulatorDemoMode {
            return SIMD3<Double>(Double(sin(simOrbitPhase)) * 1.45, 0.32, Double(cos(simOrbitPhase)) * 1.45 - 1.2)
        }
        return SIMD3<Double>(
            Double(latestCameraTransform.columns.3.x),
            Double(latestCameraTransform.columns.3.y),
            Double(latestCameraTransform.columns.3.z)
        )
    }

    private func currentViewProjectionMatrix() -> simd_float4x4 {
        if isSimulatorDemoMode {
            let aspect = Float(max(0.3, lastViewportSize.width / max(1.0, lastViewportSize.height)))
            let target = SIMD3<Float>(0, 0, -1.2)
            let camPos = target + SIMD3<Float>(sin(simOrbitPhase) * 1.45, 0.32, cos(simOrbitPhase) * 1.45)
            return Self.makePerspective(fovyRadians: Float.pi / 3.2, aspect: aspect, nearZ: 0.05, farZ: 20.0)
                * Self.makeLookAt(eye: camPos, target: target, up: SIMD3<Float>(0, 1, 0))
        }
        return latestProjectionMatrix * latestPortraitViewMatrix
    }

    private func unprojectNormalizedScreenPoint(_ norm: CGPoint) -> SIMD3<Double>? {
        if isSimulatorDemoMode {
            // Intersect onto the synthetic front cabinet plane (z = -0.99m) for Simulator testing.
            let x = (Double(norm.x) - 0.5) * 0.72
            let y = (0.5 - Double(norm.y)) * 0.90
            return SIMD3<Double>(x, y, -0.99)
        }

        // First try LiDAR depth lookup from current ARFrame via inverted displayTransform.
        if let frame = session.currentFrame, let depthMap = frame.sceneDepth?.depthMap {
            let dispInv = frame.displayTransform(for: .portrait, viewportSize: lastViewportSize).inverted()
            let sensorNorm = norm.applying(dispInv)
            if sensorNorm.x >= 0, sensorNorm.x <= 1, sensorNorm.y >= 0, sensorNorm.y <= 1 {
                CVPixelBufferLockBaseAddress(depthMap, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
                let dW = CVPixelBufferGetWidth(depthMap)
                let dH = CVPixelBufferGetHeight(depthMap)
                let dRow = CVPixelBufferGetBytesPerRow(depthMap)
                if let base = CVPixelBufferGetBaseAddress(depthMap) {
                    let px = min(dW - 1, max(0, Int(sensorNorm.x * CGFloat(dW))))
                    let py = min(dH - 1, max(0, Int(sensorNorm.y * CGFloat(dH))))
                    let z = base.advanced(by: py * dRow).assumingMemoryBound(to: Float.self)[px]
                    if z.isFinite && z >= 0.15 && z <= 4.0 {
                        let intrinsicsMat = frame.camera.intrinsics
                        let res = frame.camera.imageResolution
                        let u = Float(sensorNorm.x * res.width)
                        let v = Float(sensorNorm.y * res.height)
                        let xCam = (u - intrinsicsMat.columns.2.x) * z / intrinsicsMat.columns.0.x
                        let yCam = -(v - intrinsicsMat.columns.2.y) * z / intrinsicsMat.columns.1.y
                        let pW = frame.camera.transform * SIMD4<Float>(xCam, yCam, -z, 1.0)
                        return SIMD3<Double>(Double(pW.x), Double(pW.y), Double(pW.z))
                    }
                }
            }
        }

        // Fallback: intersect ray at nominal target depth (1.0m ahead).
        let vpInv = simd_inverse(currentViewProjectionMatrix())
        let ndcX = Float(norm.x * 2.0 - 1.0)
        let ndcY = Float(1.0 - norm.y * 2.0)
        let nearClip = vpInv * SIMD4<Float>(ndcX, ndcY, 0.0, 1.0)
        let farClip = vpInv * SIMD4<Float>(ndcX, ndcY, 1.0, 1.0)
        guard abs(nearClip.w) > 1e-5, abs(farClip.w) > 1e-5 else { return nil }
        let p0 = SIMD3<Double>(Double(nearClip.x / nearClip.w), Double(nearClip.y / nearClip.w), Double(nearClip.z / nearClip.w))
        let p1 = SIMD3<Double>(Double(farClip.x / farClip.w), Double(farClip.y / farClip.w), Double(farClip.z / farClip.w))
        let dir = simd_normalize(p1 - p0)
        let targetDist = activePrimitive.map { simd_distance(p0, $0.centerWorld) } ?? 1.0
        return p0 + dir * max(0.3, min(3.0, targetDist))
    }

    /// Evaluates the 4-state virtual slot fit for either a selected library asset or the live scanned object.
    public func currentFitEvaluation() -> (targetName: String, objectWidthMM: Double, objectStdMM: Double, result: FitAssessmentResult)? {
        let targetPrimitive: PrimitiveBoxState?
        let targetName: String
        if let selId = selectedAssetForFitId, let asset = libraryAssets.first(where: { $0.id == selId }) {
            targetPrimitive = asset.primitive
            targetName = asset.name
        } else {
            targetPrimitive = activePrimitive
            targetName = "Live Scanned Object"
        }
        guard let prim = targetPrimitive, prim.initialized else { return nil }

        let slotStdM = max(0.0005, slotStdMM / 1000.0)
        let objStdM = max(0.0005, prim.widthStdMeters)
        let cov = sharedScaleCorrelation ? (0.65 * slotStdM * objStdM) : 0.0
        let res = geometryEngine.evaluateClearance1D(
            slotWidthMeters: slotWidthMM / 1000.0,
            slotStdMeters: slotStdM,
            objectWidthMeters: prim.widthMeters,
            objectStdMeters: objStdM,
            covarianceMetersSq: cov,
            requiredMarginMeters: requiredMarginMM / 1000.0,
            hasUnboundedUnknownSurface: prim.hasUnboundedUnknownFace,
            passThresholdProbability: 0.99
        )
        return (targetName, prim.widthMeters * 1000.0, objStdM * 1000.0, res)
    }

    /// Simulates moving to a new camera angle and auto-fusing in Simulator Demo Mode.
    public func simulateNextAngleFusion() {
        guard isSimulatorDemoMode else {
            captureKeyframe()
            return
        }
        simViewStepIndex += 1
        let angle = Float(simViewStepIndex) * 0.58
        simOrbitPhase = angle
        let camPos = SIMD3<Double>(Double(sin(angle)) * 1.15, 0.25, Double(cos(angle)) * 1.15 - 1.2)
        let pts = Self.makeSyntheticCabinetPoints(
            center: SIMD3<Double>(0, 0, -1.2), size: SIMD3<Double>(0.60, 0.78, 0.42), noiseSeed: simViewStepIndex)
        liveSampledWorldPoints = pts.map { SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z)) }

        let prev = activePrimitive
        let updated = geometryEngine.ingestDepthPoints(pts, cameraWorldPos: camPos, depthNoiseMeters: 0.014)
        activePrimitive = updated
        capturedCount += 1
        if let prev, prev.initialized {
            convergenceBanner = String(
                format: "Sim KF #%d · W %.0fmm (±%.1f → ±%.1fmm)",
                capturedCount,
                updated.widthMeters * 1000.0,
                prev.widthStdMeters * 1000.0,
                updated.widthStdMeters * 1000.0
            )
        }
        lastStatusMessage = "Simulator fused novel angle #\(updated.distinctViewBins)"
    }

    // MARK: - Capture & Persistence

    /// Captures a high-resolution HEIF frame + Float32 depth + IMU window AND fuses into the live primitive.
    public func captureKeyframe(isAuto: Bool = false) {
        if isSimulatorDemoMode {
            simulateNextAngleFusion()
            return
        }
        guard isRunning else {
            lastStatusMessage = "Start ARKit session before capturing"
            return
        }
        lastStatusMessage = isAuto ? "Auto-capturing & fusing..." : "Capturing high-res frame..."
        let sessionBox = UncheckedARSessionBox(session: self.session)
        let fallbackROI = self.latestROIPointsDouble
        let capturedSessionId = self.sessionId
        let capturedEpochIndex = self.currentEpochIndex

        Task { @MainActor [weak self] in
            let result = await ARSessionAsyncHelper.captureHighResolutionFrame(sessionBox: sessionBox)
            guard let self else { return }
            let camPos = SIMD3<Double>(
                Double(self.latestCameraTransform.columns.3.x),
                Double(self.latestCameraTransform.columns.3.y),
                Double(self.latestCameraTransform.columns.3.z)
            )
            guard self.sessionId == capturedSessionId, self.currentEpochIndex == capturedEpochIndex else {
                self.autoCaptureSM.markCaptureFinished(
                    accepted: false, cameraPos: camPos, viewDir: SIMD3(0, 0, 1), timestamp: CACurrentMediaTime())
                self.lastStatusMessage = "Discarded stale frame across epoch/session change"
                return
            }
            let chosenFrame = result.frame.frame ?? self.session.currentFrame
            if let errMsg = result.errorMessage, !isAuto {
                self.lastStatusMessage = "High-res fallback (\(errMsg))"
            }
            guard let chosenFrame else {
                self.autoCaptureSM.markCaptureFinished(
                    accepted: false, cameraPos: camPos, viewDir: SIMD3(0, 0, 1), timestamp: CACurrentMediaTime())
                self.lastStatusMessage = "No frame available"
                return
            }

            // Fuse depth points into C++20 fast-loop primitive immediately for <1s visual convergence.
            let prev = self.activePrimitive
            let depthPoints = Self.extractROWorldPoints(from: chosenFrame) ?? fallbackROI
            if !depthPoints.isEmpty {
                let fCam = SIMD3<Double>(
                    Double(chosenFrame.camera.transform.columns.3.x),
                    Double(chosenFrame.camera.transform.columns.3.y),
                    Double(chosenFrame.camera.transform.columns.3.z)
                )
                let updated = self.geometryEngine.ingestDepthPoints(depthPoints, cameraWorldPos: fCam, depthNoiseMeters: 0.015)
                self.activePrimitive = updated
                self.liveSampledWorldPoints = depthPoints.map { SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z)) }
                if let prev, prev.initialized {
                    self.convergenceBanner = String(
                        format: "%@KF #%d · W %.0fmm (±%.1f → ±%.1fmm)",
                        isAuto ? "Auto " : "",
                        self.capturedCount + 1,
                        updated.widthMeters * 1000.0,
                        prev.widthStdMeters * 1000.0,
                        updated.widthStdMeters * 1000.0
                    )
                } else {
                    self.convergenceBanner = String(
                        format: "Locked object %.0f×%.0f×%.0fmm (±%.1fmm)",
                        updated.widthMeters * 1000.0,
                        updated.heightMeters * 1000.0,
                        updated.depthMeters * 1000.0,
                        updated.widthStdMeters * 1000.0
                    )
                }
            }

            let targetCenter = self.activePrimitive?.centerWorld ?? SIMD3<Double>(0, 0, -1.2)
            self.autoCaptureSM.markCaptureFinished(
                accepted: true, cameraPos: camPos, viewDir: camPos - targetCenter, timestamp: chosenFrame.timestamp)

            if isAuto {
                let haptic = UIImpactFeedbackGenerator(style: .light)
                haptic.impactOccurred()
            }
            self.persistFrame(chosenFrame, sessionId: capturedSessionId, epochId: "epoch-\(capturedEpochIndex)")
        }
    }

    /// Records a Bayer DNG probe captured on the AVFoundation precision track into the active bundle.
    public func appendBayerRAWProbe(_ dngData: Data) {
        prepareNewBundleIfNeeded(capabilityProfile: nil)
        guard let writer else { return }
        do {
            let blob = try writer.writeBlob(data: dngData, kind: "raw_dng", encoding: "bayer-dng", fileExtension: "dng")
            let obs = ObservationRecord(
                id: "raw-\(UUID().uuidString.prefix(8))",
                sessionId: sessionId,
                epochId: "epoch-\(currentEpochIndex)",
                track: .avFoundationPrecision,
                sensorId: "wide_back_raw",
                monotonicTimestampSeconds: ProcessInfo.processInfo.systemUptime,
                focusLOD: .lod0ActiveFocus,
                retentionClass: .e0CoreEvidence,
                rawBlobId: blob.id,
                notes: "S0 Bayer DNG optical probe"
            )
            writer.appendObservation(obs)
            _ = try writer.commit()
            capturedCount += 1
            lastStatusMessage = "Saved Bayer DNG (\(dngData.count / 1024) KB)"
        } catch {
            lastStatusMessage = "RAW save error: \(error.localizedDescription)"
        }
    }

    @discardableResult
    public func ensureBundleCommitted() -> URL? {
        prepareNewBundleIfNeeded(capabilityProfile: nil)
        guard let writer, let url = activeBundleURL else { return nil }
        do {
            _ = try writer.commit()
            return url
        } catch {
            lastStatusMessage = "Commit error: \(error.localizedDescription)"
            return nil
        }
    }

    public func exportReadableReportJSON() -> URL? {
        guard let bundleURL = ensureBundleCommitted() else { return nil }
        do {
            let jsonText = try ObservationBundleReader(rootURL: bundleURL).dumpManifestJSON()
            let reportURL = bundleURL.deletingLastPathComponent()
                .appendingPathComponent("\(bundleURL.deletingPathExtension().lastPathComponent)-report.json")
            try jsonText.write(to: reportURL, atomically: true, encoding: .utf8)
            lastStatusMessage = "Exported JSON report: \(reportURL.lastPathComponent)"
            return reportURL
        } catch {
            lastStatusMessage = "Export report error: \(error.localizedDescription)"
            return nil
        }
    }

    public func commitAndVerifyCurrentBundle() {
        guard let writer, let url = activeBundleURL else {
            lastStatusMessage = "No active bundle to verify"
            return
        }
        do {
            _ = try writer.commit()
            let report = try ObservationBundleReader(rootURL: url).verifyAll()
            latestVerificationSummary =
                "OK: \(report.observationCount) obs, \(report.blobCount) blobs (\(report.chunkCount) chunks, \(report.totalVerifiedBytes / 1024) KB)"
            lastStatusMessage = "Bundle committed & SHA-256 verified"
        } catch {
            latestVerificationSummary = "VERIFY FAILED: \(error.localizedDescription)"
            lastStatusMessage = "Verification failed"
        }
    }

    // MARK: - Live Metal Render Snapshot

    public func currentRenderSnapshot(viewportSize: CGSize, renderer: MetalOverlayRenderer?) -> (
        CVPixelBuffer?, OverlayRenderConfig, LiveOverlayGeometry
    ) {
        if viewportSize.width > 1 && viewportSize.height > 1 {
            lastViewportSize = viewportSize
        }

        if isSimulatorDemoMode {
            // Smooth gentle orbit so the 3D live geometry wireframe + hatched back face + uncertainty shell are clearly visible in Simulator!
            simOrbitPhase += 0.008
            let aspect = Float(max(0.3, viewportSize.width / max(1.0, viewportSize.height)))
            let target = SIMD3<Float>(0, 0, -1.2)
            let radius: Float = 1.45
            let camPos = target + SIMD3<Float>(sin(simOrbitPhase) * radius, 0.32, cos(simOrbitPhase) * radius)
            let viewMatrix = Self.makeLookAt(eye: camPos, target: target, up: SIMD3<Float>(0, 1, 0))
            let projMatrix = Self.makePerspective(fovyRadians: Float.pi / 3.2, aspect: aspect, nearZ: 0.05, farZ: 20.0)
            let vp = projMatrix * viewMatrix

            let fitEval = showVirtualSlotOverlay ? currentFitEvaluation() : nil
            let levelRot = currentManualGravityRotation()
            let rulerPair = rulerEndpointsWorld.map {
                (
                    SIMD3<Float>(Float($0.0.x), Float($0.0.y), Float($0.0.z)),
                    SIMD3<Float>(Float($0.1.x), Float($0.1.y), Float($0.1.z))
                )
            }
            let liveGeom = PrimitiveOverlayGeometryBuilder.build(
                primitive: activePrimitive,
                sampledWorldPoints: liveSampledWorldPoints,
                virtualSlotWidthMeters: showVirtualSlotOverlay ? (slotWidthMM / 1000.0) : nil,
                virtualSlotDecision: fitEval?.result.decision,
                gravityLevelRotation: levelRot,
                rulerEndpointsWorld: rulerPair,
                sideProfileFace: sideProfileCheckFace,
                translucentRelocalizeTint: is4DoFAlignMode
            )
            let config = OverlayRenderConfig(
                viewProjectionMatrix: vp,
                targetModelMatrix: matrix_identity_float4x4,
                lineColor: SIMD4<Float>(0.15, 0.95, 0.55, 1.0),
                focusROINormalized: SIMD4<Float>(0.2, 0.2, 0.8, 0.8),
                gravityRollRadians: Float(manualRollDegrees * .pi / 180.0),
                toleranceState: 2.0
            )
            return (nil, config, liveGeom)
        }

        let pb = currentPixelBuffer
        if let pb, let renderer, frameCounter % 6 == 0 {
            if let rawScore = renderer.computeROISharpness(pixelBuffer: pb, roiNormalized: latestSensorROIRect) {
                self.roiSharpness = min(100.0, rawScore * 1000.0)
            }
        }

        // Use ARKit's portrait-oriented viewMatrix so live 3D geometry lines stay strictly registered with the portrait feed!
        let vp = latestProjectionMatrix * latestPortraitViewMatrix
        let fitEval = showVirtualSlotOverlay ? currentFitEvaluation() : nil
        let levelRot = currentManualGravityRotation()
        let rulerPair = rulerEndpointsWorld.map {
            (
                SIMD3<Float>(Float($0.0.x), Float($0.0.y), Float($0.0.z)),
                SIMD3<Float>(Float($0.1.x), Float($0.1.y), Float($0.1.z))
            )
        }
        let liveGeom = PrimitiveOverlayGeometryBuilder.build(
            primitive: activePrimitive,
            sampledWorldPoints: liveSampledWorldPoints,
            virtualSlotWidthMeters: showVirtualSlotOverlay ? (slotWidthMM / 1000.0) : nil,
            virtualSlotDecision: fitEval?.result.decision,
            gravityLevelRotation: levelRot,
            rulerEndpointsWorld: rulerPair,
            sideProfileFace: sideProfileCheckFace,
            translucentRelocalizeTint: is4DoFAlignMode
        )

        let config = OverlayRenderConfig(
            viewProjectionMatrix: vp,
            targetModelMatrix: matrix_identity_float4x4,
            lineColor: gravityCorrectionMode ? SIMD4<Float>(0.98, 0.65, 0.12, 1.0) : SIMD4<Float>(0.15, 0.95, 0.55, 1.0),
            focusROINormalized: latestSensorROIRect,
            gravityRollRadians: Float(manualRollDegrees * .pi / 180.0),
            toleranceState: roiSharpness >= 20.0 ? 2.0 : 1.0,
            uvCorners: latestUVCorners
        )
        return (pb, config, liveGeom)
    }

    // MARK: - ARSessionDelegate

    public nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let frameTs = frame.timestamp
        let pbBox = UncheckedPixelBufferBox(buffer: frame.capturedImage)
        let camTransform = frame.camera.transform
        let portraitView = frame.camera.viewMatrix(for: .portrait)
        let defaultSize = CGSize(width: 1179, height: 2556)
        let proj = frame.camera.projectionMatrix(for: .portrait, viewportSize: defaultSize, zNear: 0.05, zFar: 30.0)

        let disp = frame.displayTransform(for: .portrait, viewportSize: defaultSize).inverted()
        let bl = CGPoint(x: 0, y: 1).applying(disp)
        let br = CGPoint(x: 1, y: 1).applying(disp)
        let tl = CGPoint(x: 0, y: 0).applying(disp)
        let tr = CGPoint(x: 1, y: 0).applying(disp)
        let uvs = (
            SIMD2<Float>(Float(bl.x), Float(bl.y)),
            SIMD2<Float>(Float(br.x), Float(br.y)),
            SIMD2<Float>(Float(tl.x), Float(tl.y)),
            SIMD2<Float>(Float(tr.x), Float(tr.y))
        )

        // Transform the displayed portrait Focus-ROI into sensor pixel-buffer coordinates.
        let roiCorners = [
            CGPoint(x: 0.2, y: 0.18).applying(disp),
            CGPoint(x: 0.8, y: 0.18).applying(disp),
            CGPoint(x: 0.2, y: 0.70).applying(disp),
            CGPoint(x: 0.8, y: 0.70).applying(disp),
        ]
        let sensorROI = SIMD4<Float>(
            Float(max(0.0, min(1.0, roiCorners.map(\.x).min() ?? 0.2))),
            Float(max(0.0, min(1.0, roiCorners.map(\.y).min() ?? 0.2))),
            Float(max(0.0, min(1.0, roiCorners.map(\.x).max() ?? 0.8))),
            Float(max(0.0, min(1.0, roiCorners.map(\.y).max() ?? 0.8)))
        )

        // Extract sparse Focus-ROI 3D world points from LiDAR depth on background thread (cheap ~200 pts).
        let extractedPoints: [SIMD3<Double>]? = (Int(frameTs * 60.0) % 6 == 0) ? Self.extractROWorldPoints(from: frame) : nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.currentPixelBuffer = pbBox.buffer
            self.latestCameraTransform = camTransform
            self.latestPortraitViewMatrix = portraitView
            self.latestProjectionMatrix = proj
            self.latestUVCorners = uvs
            self.latestSensorROIRect = sensorROI
            self.frameCounter += 1

            if self.fpsWindowStart <= 0 || frameTs < self.fpsWindowStart {
                self.fpsWindowStart = frameTs
                self.fpsWindowFrames = 0
            } else {
                self.fpsWindowFrames += 1
                let elapsed = frameTs - self.fpsWindowStart
                if elapsed >= 0.5 {
                    self.fps = min(120.0, max(0.0, Double(self.fpsWindowFrames) / elapsed))
                    self.fpsWindowStart = frameTs
                    self.fpsWindowFrames = 0
                }
            }

            if let pts = extractedPoints, !pts.isEmpty {
                self.latestROIPointsDouble = pts
                self.liveSampledWorldPoints = pts.map { SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z)) }

                // Initialize live geometric wireframe overlay as soon as LiDAR sees an object in Focus-ROI!
                if self.activePrimitive == nil || !(self.activePrimitive?.initialized ?? false) {
                    let camPos = SIMD3<Double>(
                        Double(camTransform.columns.3.x), Double(camTransform.columns.3.y), Double(camTransform.columns.3.z))
                    self.activePrimitive = self.geometryEngine.ingestDepthPoints(pts, cameraWorldPos: camPos, depthNoiseMeters: 0.025)
                }
            }

            // Evaluate Auto-Capture state machine every 3rd frame (~20 Hz)
            if self.frameCounter % 3 == 0 {
                let (_, _, gyroMag) = self.imuRecorder.snapshot()
                let camPos = SIMD3<Double>(
                    Double(camTransform.columns.3.x), Double(camTransform.columns.3.y), Double(camTransform.columns.3.z))
                let targetCenter = self.activePrimitive?.centerWorld ?? (camPos + SIMD3<Double>(0, 0, -1.2))
                let eval = self.autoCaptureSM.evaluate(
                    enabled: self.autoCaptureEnabled,
                    timestamp: frameTs,
                    sharpnessScore: self.roiSharpness,
                    gyroMagnitudeRadPerSec: gyroMag,
                    cameraPos: camPos,
                    targetCenter: targetCenter,
                    hasValidDepthInROI: !self.latestROIPointsDouble.isEmpty
                )
                self.autoCapturePhase = eval.phase
                self.autoCaptureProgress = eval.stabilityProgress
                self.autoCaptureGuidance = eval.guidanceText

                if eval.shouldTriggerCapture {
                    self.captureKeyframe(isAuto: true)
                }
            }
        }
    }

    // MARK: - Private helpers

    private func currentManualGravityRotation() -> simd_float4x4 {
        let p = simd_quatf(angle: Float(manualPitchDegrees * .pi / 180.0), axis: SIMD3<Float>(1, 0, 0))
        let r = simd_quatf(angle: Float(manualRollDegrees * .pi / 180.0), axis: SIMD3<Float>(0, 0, 1))
        return simd_float4x4(r * p)
    }

    private func setupSimulatorDemoScene() {
        let pts = Self.makeSyntheticCabinetPoints(center: SIMD3<Double>(0, 0, -1.2), size: SIMD3<Double>(0.60, 0.78, 0.42), noiseSeed: 0)
        liveSampledWorldPoints = pts.map { SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z)) }
        latestROIPointsDouble = pts
        let initialCam = SIMD3<Double>(0.65, 0.25, 0.0)
        activePrimitive = geometryEngine.ingestDepthPoints(pts, cameraWorldPos: initialCam, depthNoiseMeters: 0.018)
        fps = 60.0
        roiSharpness = 34.0
        autoCapturePhase = .stabilising
        autoCaptureProgress = 0.65
        autoCaptureGuidance = "Simulator demo — tap 'Sim Angle' to watch σ shrink"
    }

    private static func makeSyntheticCabinetPoints(center: SIMD3<Double>, size: SIMD3<Double>, noiseSeed: Int) -> [SIMD3<Double>] {
        var pts: [SIMD3<Double>] = []
        let hx = size.x * 0.5, hy = size.y * 0.5, hz = size.z * 0.5
        for ix in 0..<6 {
            for iy in 0..<6 {
                let fx = (Double(ix) / 5.0) * 2.0 - 1.0
                let fy = (Double(iy) / 5.0) * 2.0 - 1.0
                let jitter = Double(((ix * 7 + iy * 13 + noiseSeed * 5) % 9) - 4) * 0.0012
                pts.append(center + SIMD3(fx * hx, fy * hy, hz + jitter))
                pts.append(center + SIMD3(hx + jitter, fy * hy, fx * hz))
                pts.append(center + SIMD3(-hx - jitter, fy * hy, fx * hz))
                pts.append(center + SIMD3(fx * hx, hy + jitter, fy * hz))
                pts.append(center + SIMD3(fx * hx, -hy - jitter, fy * hz))
                pts.append(center + SIMD3(fx * hx, fy * hy, -hz - jitter))
            }
        }
        return pts
    }

    /// Unprojects valid LiDAR depth pixels inside the central Focus-ROI [0.22..0.78] to world space,
    /// filtering around the foreground median depth to separate the target object from distant walls.
    private nonisolated static func extractROWorldPoints(from frame: ARFrame) -> [SIMD3<Double>]? {
        guard let depthMap = frame.sceneDepth?.depthMap else { return nil }
        let confMap = frame.sceneDepth?.confidenceMap

        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        if let confMap { CVPixelBufferLockBaseAddress(confMap, .readOnly) }
        defer { if let confMap { CVPixelBufferUnlockBaseAddress(confMap, .readOnly) } }

        let dW = CVPixelBufferGetWidth(depthMap)
        let dH = CVPixelBufferGetHeight(depthMap)
        let dRow = CVPixelBufferGetBytesPerRow(depthMap)
        guard let dBase = CVPixelBufferGetBaseAddress(depthMap) else { return nil }

        let cBase = confMap.flatMap { CVPixelBufferGetBaseAddress($0) }
        let cRow = confMap.map { CVPixelBufferGetBytesPerRow($0) } ?? 0

        let intrinsicsMat = frame.camera.intrinsics
        let imgRes = frame.camera.imageResolution
        let sx = Float(imgRes.width) / Float(max(1, dW))
        let sy = Float(imgRes.height) / Float(max(1, dH))
        let fx = intrinsicsMat.columns.0.x
        let fy = intrinsicsMat.columns.1.y
        let cx = intrinsicsMat.columns.2.x
        let cy = intrinsicsMat.columns.2.y
        guard fx > 1, fy > 1 else { return nil }

        // Sample a grid inside the central Focus-ROI.
        let xStart = Int(Float(dW) * 0.22), xEnd = Int(Float(dW) * 0.78)
        let yStart = Int(Float(dH) * 0.22), yEnd = Int(Float(dH) * 0.78)
        let stepX = max(1, (xEnd - xStart) / 18)
        let stepY = max(1, (yEnd - yStart) / 14)

        var rawSamples: [(u: Float, v: Float, z: Float)] = []
        rawSamples.reserveCapacity(260)
        var depths: [Float] = []
        depths.reserveCapacity(260)

        for y in stride(from: yStart, to: yEnd, by: stepY) {
            let dPtr = dBase.advanced(by: y * dRow).assumingMemoryBound(to: Float.self)
            let cPtr = cBase?.advanced(by: y * cRow).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: xStart, to: xEnd, by: stepX) {
                let z = dPtr[x]
                guard z.isFinite, z >= 0.20, z <= 4.0 else { continue }
                if let cPtr, cPtr[x] < 1 { continue }  // Skip low-confidence LiDAR pixels
                rawSamples.append((Float(x) * sx, Float(y) * sy, z))
                depths.append(z)
            }
        }
        guard depths.count >= 16 else { return nil }

        depths.sort()
        // Focus on the foreground object cluster (around 35th percentile depth, +/- 0.45m)
        let focusDepth = depths[Int(Double(depths.count - 1) * 0.35)]
        let minZ = max(0.18, focusDepth - 0.35)
        let maxZ = focusDepth + 0.45

        let camToWorld = frame.camera.transform
        var worldPoints: [SIMD3<Double>] = []
        worldPoints.reserveCapacity(rawSamples.count)

        for s in rawSamples where s.z >= minZ && s.z <= maxZ {
            // ARKit camera coordinates: +X right (landscape-right sensor), +Y up, -Z forward.
            let xCam = (s.u - cx) * s.z / fx
            let yCam = -(s.v - cy) * s.z / fy
            let zCam = -s.z
            let pW = camToWorld * SIMD4<Float>(xCam, yCam, zCam, 1.0)
            worldPoints.append(SIMD3<Double>(Double(pW.x), Double(pW.y), Double(pW.z)))
        }
        return worldPoints.count >= 16 ? worldPoints : nil
    }

    private static func makePerspective(fovyRadians: Float, aspect: Float, nearZ: Float, farZ: Float) -> simd_float4x4 {
        let ys = 1.0 / tanf(fovyRadians * 0.5)
        let xs = ys / aspect
        let zs = farZ / (nearZ - farZ)
        return simd_float4x4(
            columns: (
                SIMD4<Float>(xs, 0, 0, 0),
                SIMD4<Float>(0, ys, 0, 0),
                SIMD4<Float>(0, 0, zs, -1),
                SIMD4<Float>(0, 0, nearZ * zs, 0)
            ))
    }

    private static func makeLookAt(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let z = simd_normalize(eye - target)
        let x = simd_normalize(simd_cross(up, z))
        let y = simd_cross(z, x)
        return simd_float4x4(
            columns: (
                SIMD4<Float>(x.x, y.x, z.x, 0),
                SIMD4<Float>(x.y, y.y, z.y, 0),
                SIMD4<Float>(x.z, y.z, z.z, 0),
                SIMD4<Float>(-simd_dot(x, eye), -simd_dot(y, eye), -simd_dot(z, eye), 1)
            ))
    }

    private func prepareNewBundleIfNeeded(capabilityProfile: DeviceCapabilityProfile?) {
        if let writer {
            if let capabilityProfile { writer.setDeviceProfile(capabilityProfile) }
            return
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let bundlesDir = docs.appendingPathComponent("RoomTwinBundles", isDirectory: true)
        let bundleId = "s1-\(Int(Date().timeIntervalSince1970))"
        let url = bundlesDir.appendingPathComponent("RoomTwin-\(bundleId).rtbundle", isDirectory: true)
        do {
            let newWriter = try ObservationBundleWriter(rootURL: url, bundleId: bundleId, deviceProfile: capabilityProfile)
            newWriter.addAnchorEpoch(
                AnchorEpochRecord(
                    epochId: "epoch-1",
                    targetId: "scene-anchor",
                    sessionId: sessionId,
                    status: .stationary
                ))
            self.writer = newWriter
            self.activeBundleURL = url
        } catch {
            lastStatusMessage = "Bundle init error: \(error.localizedDescription)"
        }
    }

    private func applyManualGravityOffsets() {
        guard gravityCorrectionMode else { return }
        geometryEngine.setGravityManualOffsets(
            pitchRadians: manualPitchDegrees * .pi / 180.0,
            rollRadians: manualRollDegrees * .pi / 180.0
        )
        syncGravityRecordToWriter()
    }

    private func syncGravityRecordToWriter() {
        writer?.setGravityCalibration(
            geometryEngine.gravityCalibrationRecord(note: gravityCorrectionMode ? "manual-gravity-override" : "imu-4dof-lock"))
    }

    private func persistFrame(_ frame: ARFrame, sessionId captureSessionId: String, epochId captureEpochId: String) {
        prepareNewBundleIfNeeded(capabilityProfile: nil)
        guard let writer else { return }

        do {
            guard let heifData = encodeHEIF(pixelBuffer: frame.capturedImage, quality: 0.90) else {
                lastStatusMessage = "HEIF encoding failed"
                return
            }
            let imageBlob = try writer.writeBlob(data: heifData, kind: "image_heif", encoding: "heic", fileExtension: "heic")

            var depthBlobId: String?
            if let depthMap = frame.sceneDepth?.depthMap {
                let depthData = encodeDepthPixelBuffer(depthMap)
                let dBlob = try writer.writeBlob(data: depthData, kind: "depth_f32", encoding: "rtbin-f32", fileExtension: "rtbin")
                depthBlobId = dBlob.id
            }

            let (imuSnapshot, _, _) = imuRecorder.snapshot()
            var imuBlobId: String?
            if !imuSnapshot.isEmpty {
                let imuData = AlignedBinaryBlock.encodeIMUSamples(imuSnapshot)
                let iBlob = try writer.writeBlob(data: imuData, kind: "imu_window", encoding: "rtbin-imu-v1", fileExtension: "rtbin")
                imuBlobId = iBlob.id
            }

            let intrinsicsMat = frame.camera.intrinsics
            let res = frame.camera.imageResolution
            let intrinsics = CameraIntrinsicsRecord(
                fx: Double(intrinsicsMat.columns.0.x),
                fy: Double(intrinsicsMat.columns.1.y),
                cx: Double(intrinsicsMat.columns.2.x),
                cy: Double(intrinsicsMat.columns.2.y),
                width: Int(res.width),
                height: Int(res.height)
            )
            let t = frame.camera.transform
            let q = simd_quatf(t)
            let pose = PoseRecord(
                tx: Double(t.columns.3.x),
                ty: Double(t.columns.3.y),
                tz: Double(t.columns.3.z),
                qx: Double(q.imag.x),
                qy: Double(q.imag.y),
                qz: Double(q.imag.z),
                qw: Double(q.real)
            )

            let obs = ObservationRecord(
                id: "kf-\(capturedCount + 1)",
                sessionId: captureSessionId,
                epochId: captureEpochId,
                track: .arkitGuided,
                sensorId: "wide_back",
                monotonicTimestampSeconds: frame.timestamp,
                exposureDurationSeconds: frame.camera.exposureDuration,
                intrinsics: intrinsics,
                initialPoseWorldFromCamera: pose,
                focusLOD: .lod0ActiveFocus,
                retentionClass: .e0CoreEvidence,
                sharpnessScore: roiSharpness,
                imageBlobId: imageBlob.id,
                depthBlobId: depthBlobId,
                imuBlobId: imuBlobId
            )
            writer.appendObservation(obs)
            _ = try writer.commit()
            capturedCount += 1
            lastStatusMessage = "Saved \(obs.id) (HEIF \(heifData.count / 1024)KB)"
        } catch {
            lastStatusMessage = "Persist error: \(error.localizedDescription)"
        }
    }

    private func encodeHEIF(pixelBuffer: CVPixelBuffer, quality: CGFloat) -> Data? {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        return ciContext.heifRepresentation(
            of: ciImage,
            format: .RGBA8,
            colorSpace: colorSpace,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
        )
    }

    private func encodeDepthPixelBuffer(_ depthMap: CVPixelBuffer) -> Data {
        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }

        let width = CVPixelBufferGetWidth(depthMap)
        let height = CVPixelBufferGetHeight(depthMap)
        let rowBytes = CVPixelBufferGetBytesPerRow(depthMap)
        var values = Array(repeating: Float.nan, count: width * height)

        if let base = CVPixelBufferGetBaseAddress(depthMap) {
            for y in 0..<height {
                let rowPtr = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float.self)
                for x in 0..<width {
                    values[y * width + x] = rowPtr[x]
                }
            }
        }
        return AlignedBinaryBlock.encodeFloat32Depth(width: width, height: height, values: values)
    }
}
