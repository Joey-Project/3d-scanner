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

private struct UncheckedMeshAnchorsBox: @unchecked Sendable {
    let anchors: [ARMeshAnchor]
}

public enum CameraAuthorizationState: String, Sendable {
    case unknown
    case authorized
    case denied
    case unavailable
}

public enum ScanWorkflowStage: Int, Sendable {
    case scanAndSelect = 1
    case refine = 2
    case completed = 3

    public var stepTitle: String {
        switch self {
        case .scanAndSelect: return "1/3 · 扫面与圈选"
        case .refine: return "2/3 · 精校与补测"
        case .completed: return "3/3 · 成品验收"
        }
    }
}

public enum ScopingMode: String, CaseIterable, Sendable {
    case brush
    case twoPoint
    case precisionThreePoint

    public var displayName: String {
        switch self {
        case .brush: return "涂抹"
        case .twoPoint: return "2点框"
        case .precisionThreePoint: return "精确3点"
        }
    }
}

public enum AppScanMode: String, CaseIterable, Sendable {
    case singleObject = "单体扫描"
    case fullRoom = "全屋扫描"
    case arPlacement = "AR 试放"
}

public struct RoomOpeningMarker: Sendable, Identifiable {
    public let id: String = UUID().uuidString
    public let label: String
    public let worldPosition: SIMD3<Float>
}

public struct CompletedObjectSnapshot: Sendable, Identifiable {
    public let id: String = UUID().uuidString
    public let shape: FittedShapeState
    public let primitive: PrimitiveBoxState
    public let previewContourSegments: [(SIMD3<Float>, SIMD3<Float>)]
    public let keyframeCount: Int
    public let sourceBundleId: String?
    public let surfaceOpticalKind: SurfaceOpticalKind
    public let bakedTextures: BakedObjectTextures
}

public enum TargetScalePreset: String, CaseIterable, Sendable {
    case small
    case medium
    case large

    public var displayName: String {
        switch self {
        case .small: return "小刷 (10cm)"
        case .medium: return "中刷 (18cm)"
        case .large: return "大刷 (30cm)"
        }
    }

    public var brushRadiusMeters: Float {
        switch self {
        case .small: return 0.10
        case .medium: return 0.18
        case .large: return 0.30
        }
    }

    public var clusterRadiusMeters: Double {
        switch self {
        case .small: return 0.18
        case .medium: return 0.50
        case .large: return 1.15
        }
    }

    public var defaultExtentsMeters: SIMD3<Double> {
        switch self {
        case .small: return SIMD3<Double>(0.18, 0.05, 0.08)
        case .medium: return SIMD3<Double>(0.55, 0.65, 0.40)
        case .large: return SIMD3<Double>(1.20, 0.85, 0.65)
        }
    }

    public var reticleRadiusMeters: Float {
        switch self {
        case .small: return 0.032
        case .medium: return 0.055
        case .large: return 0.085
        }
    }
}

@MainActor
public final class ARKitCaptureController: NSObject, ObservableObject, ARSessionDelegate {
    @Published public private(set) var cameraAuthState: CameraAuthorizationState = .unknown
    @Published public private(set) var isRunning = false
    @Published public private(set) var isTorchEnabled = false
    @Published public private(set) var latestFactorGraphReport: FactorGraphSolveReportResult?
    @Published public private(set) var isSimulatorDemoMode = false
    @Published public private(set) var fps: Double = 0
    @Published public private(set) var roiSharpness: Double = 0
    @Published public private(set) var capturedCount: Int = 0
    @Published public private(set) var currentEpochIndex: Int = 1
    @Published public private(set) var lastStatusMessage: String = "Checking camera permission..."
    @Published public private(set) var convergenceBanner: String?
    @Published public private(set) var activeBundleURL: URL?
    @Published public private(set) var latestVerificationSummary: String?

    // --- Top-Level Mode: Single Object Scan | Full-Room Scan | Interactive AR Placement ---
    @Published public var appScanMode: AppScanMode = .singleObject {
        didSet {
            if appScanMode != .singleObject {
                isBrushPaintingActive = false
                isRulerTapMode = false
                is2DCutMode = false
            }
            if appScanMode == .fullRoom {
                refreshLiveRoomShellEstimate()
                lastStatusMessage = "全屋扫描：原地慢转扫过四周墙面与地面，自动生成房壳"
            } else if appScanMode == .arPlacement {
                ensurePlacementAssetReady()
                lastStatusMessage = "AR 试放：将准星对准地面空位，点「放到此处」落位并检查碰撞"
            }
        }
    }

    // --- Full-Room Live Shell State ---
    @Published public private(set) var liveRoomShellPreview: RoomShellOverlayPreview?
    @Published public private(set) var markedRoomOpenings: [RoomOpeningMarker] = []

    // --- Interactive AR Placement State (works independently of active scan!) ---
    @Published public var placementTargetName: String = "演示鞋柜"
    @Published public var placementWidthMeters: Double = 1.20
    @Published public var placementHeightMeters: Double = 1.05
    @Published public var placementDepthMeters: Double = 0.38
    @Published public var placementWidthStdMeters: Double = 0.012
    @Published public var placementDepthStdMeters: Double = 0.012
    @Published public var placementRigidity: ObjectRigidity = .articulated
    @Published public var placementOpticalKind: SurfaceOpticalKind = .standard
    @Published public var placementSwingMeters: Double = 0.42
    @Published public var placementShowSwing: Bool = true
    @Published public var isPlacementAnchored: Bool = false
    @Published public var placementBaseCenter: SIMD3<Float> = SIMD3<Float>(0, -0.5, -1.4)
    @Published public var placementYawRadians: Float = 0
    @Published public private(set) var placementCollisionStatus: FitDecisionStatus = .pass
    @Published public private(set) var placementCollisionMessage: String = "对准空地查看实尺虚影"

    // --- S1 Guided 3-Step Closed-Loop Workflow, Brush/Corner Scoping & Multi-Shape Fitting ---
    @Published public var workflowStage: ScanWorkflowStage = .scanAndSelect
    @Published public var scopingMode: ScopingMode = .brush {
        didSet {
            if scopingMode != oldValue {
                clearCurrentSelection()
            }
        }
    }
    @Published public var isPrecisionCornerEnabled: Bool = false {
        didSet {
            if isPrecisionCornerEnabled {
                scopingMode = .precisionThreePoint
            } else if scopingMode == .precisionThreePoint {
                scopingMode = .twoPoint
            }
        }
    }
    @Published public var isBrushPaintingActive: Bool = false
    @Published public var isBrushEraserMode: Bool = false
    @Published public private(set) var paintedSurfaceCount: Int = 0
    @Published public private(set) var canUndoPaintStroke: Bool = false
    @Published public private(set) var markedCornersWorld: [SIMD3<Float>] = []
    @Published public var completedSnapshot: CompletedObjectSnapshot?

    @Published public var targetScalePreset: TargetScalePreset = .medium
    @Published public var requestedShapeKind: FittedShapeKind = .auto {
        didSet {
            if hasValidSelection {
                refitSelectedSurfaceFromLiveMesh()
            } else if isSimulatorDemoMode {
                setupSimulatorDemoScene()
            }
        }
    }
    @Published public var activeOpticalKind: SurfaceOpticalKind = .standard {
        didSet {
            if activeOpticalKind.rejectsInteriorDepth && requestedShapeKind == .auto {
                // Mirrors and glass windows are planar; trigger immediate refit with phantom depth rejection.
                if hasValidSelection {
                    refitSelectedSurfaceFromLiveMesh()
                }
            } else if hasValidSelection {
                refitSelectedSurfaceFromLiveMesh()
            }
            if activeOpticalKind.rejectsInteriorDepth {
                lastStatusMessage = "\(activeOpticalKind.displayName)模式：已过滤镜后/窗外穿透深度并排除重定位锚点"
            }
        }
    }
    @Published public private(set) var activeShape: FittedShapeState?
    @Published public private(set) var scannedMeshTriangles: Int = 0
    @Published public var showSurfaceContours: Bool = true
    @Published public var hiddenLineMode: HiddenLineDisplayMode = .hidden
    @Published public var showLiDARDebugPoints: Bool = false
    @Published public var showUncertaintyShell: Bool = true
    @Published public private(set) var surfaceReticle: SurfaceReticleState?
    @Published public private(set) var reticleDistanceMeters: Double?
    @Published public private(set) var reticleSurfaceLabel: String = "寻找真实表面..."

    public var hasValidSelection: Bool {
        if let shape = activeShape, shape.initialized { return true }
        if scopingMode == .brush { return paintedSurfaceCount >= 3 }
        let needed = (scopingMode == .precisionThreePoint) ? 3 : 2
        return markedCornersWorld.count >= needed
    }

    // --- S1 Live Geometry, Auto-Capture & Personal Asset Library ---
    @Published public var autoCaptureEnabled: Bool = true
    @Published public private(set) var autoCapturePhase: AutoCapturePhase = .searching
    @Published public private(set) var autoCaptureProgress: Double = 0.0
    @Published public private(set) var autoCaptureGuidance: String = "Aim reticle at object surface, then tap Lock Target"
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

    // --- S2 Room Scene Graph, LOD 1 AR Context, 3-Tier Relocalization & Change Isolation ---
    @Published public var roomDocument: RoomPlanDocument = RoomPlanDocument()
    @Published public var showRoomContextOverlay: Bool = true
    @Published public private(set) var arFromRoomTransform: Transform4DoF = Transform4DoF()
    @Published public private(set) var latestRelocalizationResult: SubmapRegistrationResult?
    @Published public private(set) var pendingChangeEvent: ChangeDetectionEvent?
    private var pendingChangeObservation: (position: SIMD3<Double>, yaw: Double)?
    @Published public var isTier2CornerPickMode: Bool = false
    @Published public private(set) var tier2PickedARCorners: [SIMD3<Double>] = []
    private var roomFloorYWorld: Double = 0.0

    public let session = ARSession()
    public let geometryEngine = GeometryEngineBridge()
    private let meshManager = LiveSurfaceMeshManager()
    private let autoCaptureSM = AutoCaptureStateMachine()
    private let imuRecorder = IMURecorder(maxSamples: 400)
    private let ciContext = CIContext()
    private let assetStore: PersonalAssetStore
    private let toolkitStore: CalibrationToolkitStore
    private let roomStore: RoomSceneStore
    private var writer: ObservationBundleWriter?
    private var sessionId = UUID().uuidString
    private var hasStartedARSessionOnce = false

    private var fpsWindowStart: Double = 0
    private var fpsWindowFrames: Int = 0
    private var frameCounter: Int = 0
    private var currentPixelBuffer: CVPixelBuffer?
    private var latestCameraTransform: simd_float4x4 = matrix_identity_float4x4
    private var latestCameraIntrinsics: simd_float3x3 = matrix_identity_float3x3
    private var latestPortraitViewMatrix: simd_float4x4 = matrix_identity_float4x4
    private var textureKeyframes: [CameraTextureKeyframe] = []
    private var latestProjectionMatrix: simd_float4x4 = matrix_identity_float4x4
    private var latestUVCorners: (SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>) = (
        SIMD2<Float>(0, 1), SIMD2<Float>(1, 1), SIMD2<Float>(0, 0), SIMD2<Float>(1, 0)
    )
    private var latestSensorROIRect: SIMD4<Float> = SIMD4<Float>(0.2, 0.2, 0.8, 0.8)
    private var lastViewportSize: CGSize = CGSize(width: 1179, height: 2556)
    private var liveSampledWorldPoints: [SIMD3<Float>] = []
    private var latestROIPointsDouble: [SIMD3<Double>] = []
    private var selectedSeedWorldPos: SIMD3<Float>?
    private var selectedSeedWorldNormal: SIMD3<Float>?
    private var supportPlaneYWorld: Double?
    private var simOrbitPhase: Float = 0.35
    private var simViewStepIndex: Int = 0

    public override init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let assetsDir = docs.appendingPathComponent("RoomTwinAssets", isDirectory: true)
        self.assetStore = PersonalAssetStore(fileURL: assetsDir.appendingPathComponent("personal_assets.cbor"))
        self.toolkitStore = CalibrationToolkitStore(fileURL: assetsDir.appendingPathComponent("calibration_toolkit.cbor"))
        self.roomStore = RoomSceneStore(fileURL: docs.appendingPathComponent("RoomTwin/room_scene.cbor"))
        super.init()
        session.delegate = self
        self.libraryAssets = (try? assetStore.loadAll()) ?? []
        self.calibrationTools = (try? toolkitStore.loadAll()) ?? CalibrationTargetRecord.defaultEverydayPresets()
        self.roomDocument = (try? roomStore.load()) ?? RoomPlanDocument()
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
        config.planeDetection = [.horizontal, .vertical]
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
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
        lastStatusMessage =
            workflowStage == .scanAndSelect
            ? "移动手机扫出表面线条，按住按钮涂抹目标物体"
            : "精校当前物体 — 可补涂、尺子校准或完成保存"
    }

    public func stopSession() {
        guard isRunning else { return }
        setScanningTorch(enabled: false)
        session.pause()
        imuRecorder.stop()
        isRunning = false
        lastStatusMessage = "ARKit paused"
    }

    /// Toggles the back LED torch during live ARKit scanning to eliminate user cast shadows and boost dark-corner SNR.
    public func toggleScanningTorch() {
        setScanningTorch(enabled: !isTorchEnabled)
    }

    public func setScanningTorch(enabled: Bool, level: Float = 0.65) {
        if isSimulatorDemoMode {
            isTorchEnabled = enabled
            lastStatusMessage = enabled ? "补光灯已开启 (模拟器)" : "补光灯已关闭"
            return
        }
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
            camera.hasTorch
        else {
            isTorchEnabled = false
            return
        }
        do {
            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }
            if enabled {
                try camera.setTorchModeOn(level: max(0.1, min(1.0, level)))
                isTorchEnabled = true
                lastStatusMessage = "补光灯已开启（减少阴影干扰）"
            } else {
                camera.torchMode = .off
                isTorchEnabled = false
            }
        } catch {
            isTorchEnabled = false
            lastStatusMessage = "补光灯切换失败: \(error.localizedDescription)"
        }
    }

    /// Runs shadow-resistant Vision quad detection on the live ARFrame to auto-locate an A4 sheet, ISO card, or AprilTag.
    public func autoDetectVisualReference() {
        guard let tool = selectedCalibrationTool else { return }
        if isSimulatorDemoMode {
            let pA = SIMD3<Double>(-tool.measuredLengthMeters * 0.48, 0.0, -0.99)
            let pB = SIMD3<Double>(tool.measuredLengthMeters * 0.48, 0.0, -0.99)
            rulerEndpointsWorld = (pA, pB)
            if let sol = RulerCalibrationSolver.solve(
                pointAWorld: pA,
                pointBWorld: pB,
                cameraWorldPos: currentCameraWorldPosition(),
                tool: tool,
                allTools: calibrationTools
            ) {
                latestRulerSolution = sol
                lastStatusMessage = String(format: "自动识别 %@ · 系数 ×%.4f", tool.name, sol.scaleFactor)
            }
            return
        }
        guard let frame = session.currentFrame else {
            lastStatusMessage = "请先启动扫描再自动识别参考物"
            return
        }
        if let quad = VisualReferenceDetector.detectBestQuad(in: frame, tool: tool, viewportSize: lastViewportSize) {
            rulerTapScreenPoints = [quad.cornersNormalizedUI[0], quad.cornersNormalizedUI[1]]
            rulerEndpointsWorld = (quad.longEdgeWorldA, quad.longEdgeWorldB)
            if let sol = RulerCalibrationSolver.solve(
                pointAWorld: quad.longEdgeWorldA,
                pointBWorld: quad.longEdgeWorldB,
                cameraWorldPos: currentCameraWorldPosition(),
                tool: tool,
                allTools: calibrationTools
            ) {
                latestRulerSolution = sol
                lastStatusMessage = String(
                    format: "已自动识别 %@ (置信 %.0f%%) · 系数 ×%.4f",
                    tool.name, quad.confidence * 100, sol.scaleFactor
                )
            }
        } else {
            lastStatusMessage = "未检测到清晰矩形参考物 — 可开补光灯或改用手动点 A/B 两端"
        }
    }

    /// Runs C++20 FP64 Levenberg-Marquardt Factor Graph refinement with Huber robust loss and analytical covariance.
    public func runFP64FactorGraphRefinement() {
        guard let prim = activePrimitive, prim.initialized else {
            lastStatusMessage = "请先圈选目标物体再执行 FP64 精算"
            return
        }
        var scaleInputs: [FactorGraphScaleInput] = []
        if let sol = latestRulerSolution {
            scaleInputs.append(
                FactorGraphScaleInput(
                    measuredScale: sol.scaleFactor,
                    relativeStdDev: sol.relativeScaleStd,
                    provenanceRootHash: sol.provenanceRootHash
                )
            )
        }
        let report = geometryEngine.refineFactorGraphFP64(
            faceObservations: [],
            lengthObservations: [],
            scaleObservations: scaleInputs
        )
        latestFactorGraphReport = report
        activePrimitive = geometryEngine.activePrimitiveState()
        if var shape = activeShape, shape.initialized {
            shape.widthMeters = report.widthMeters
            shape.heightMeters = report.heightMeters
            if shape.depthObserved {
                shape.depthMeters = report.depthMeters
                shape.depthStdMeters = report.depthStdMeters
            }
            shape.widthStdMeters = report.widthStdMeters
            shape.heightStdMeters = report.heightStdMeters
            shape.boxState = geometryEngine.activePrimitiveState()
            activeShape = shape
        }
        convergenceBanner = String(
            format: "FP64 收敛(%d次) · 尺度×%.4f · W±%.1fmm",
            report.iterations, report.estimatedScale, report.widthStdMeters * 1000.0
        )
        lastStatusMessage = "FP64 Factor Graph 精算与协方差更新完成"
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

    // MARK: - S1 Single-Object Closed-Loop Actions (Brush Paint, 2/3-Corner Mark, Refine & Complete)

    public func clearCurrentSelection() {
        meshManager.clearPaintSelection()
        markedCornersWorld.removeAll()
        geometryEngine.resetActivePrimitive()
        autoCaptureSM.reset()
        activePrimitive = nil
        activeShape = nil
        selectedSeedWorldPos = nil
        selectedSeedWorldNormal = nil
        paintedSurfaceCount = 0
        canUndoPaintStroke = false
        liveSampledWorldPoints.removeAll()
        latestROIPointsDouble.removeAll()
        convergenceBanner = nil
        lastStatusMessage =
            scopingMode == .brush
            ? "已清空选区 — 按住按钮涂抹门、鞋柜或圆柱表面"
            : "已清空角点 — 对准物体边角点选"
    }

    /// Resets the current object scan completely and returns to Step 1 for the next object.
    public func resetActiveObject() {
        completedSnapshot = nil
        workflowStage = .scanAndSelect
        supportPlaneYWorld = nil
        capturedCount = 0
        isBrushPaintingActive = false
        isBrushEraserMode = false
        isRulerTapMode = false
        is2DCutMode = false
        is4DoFAlignMode = false
        sideProfileCheckFace = nil
        latestFlatnessResult = nil
        activeOpticalKind = .standard
        textureKeyframes.removeAll()
        clearRulerMeasurement()
        clear2DCutLine()
        clearCurrentSelection()
        autoCapturePhase = .searching
        autoCaptureProgress = 0
        autoCaptureGuidance = "扫出表面后，按住「涂抹表面」选中整件物体"
        lastStatusMessage = "已重置 — 准备扫描下一个物体"
        if isSimulatorDemoMode {
            simViewStepIndex = 0
            setupSimulatorDemoScene()
        }
    }

    public func beginBrushStroke() {
        guard !isBrushPaintingActive else { return }
        if !isBrushEraserMode {
            meshManager.beginNewPaintStroke()
        }
        isBrushPaintingActive = true
        applyBrushSampleAtCurrentReticle()
        let haptic = UIImpactFeedbackGenerator(style: .light)
        haptic.impactOccurred()
    }

    public func endBrushStroke() {
        guard isBrushPaintingActive else { return }
        isBrushPaintingActive = false
        canUndoPaintStroke = meshManager.canUndoPaintStroke
        refitSelectedSurfaceFromLiveMesh()
    }

    public func undoLastBrushStroke() {
        meshManager.undoLastPaintStroke()
        paintedSurfaceCount = meshManager.paintedVoxelCount
        canUndoPaintStroke = meshManager.canUndoPaintStroke
        if paintedSurfaceCount == 0 {
            activeShape = nil
            activePrimitive = nil
        } else {
            refitSelectedSurfaceFromLiveMesh()
        }
        lastStatusMessage = "已撤销上一笔涂抹"
    }

    private func applyBrushSampleAtCurrentReticle() {
        if isSimulatorDemoMode {
            meshManager.paintAllDemoChunks()
            paintedSurfaceCount = meshManager.paintedVoxelCount
            canUndoPaintStroke = meshManager.canUndoPaintStroke
            refitSelectedSurfaceFromLiveMesh(cameraOverride: SIMD3<Double>(0.55, 0.28, 0.15))
            return
        }
        guard let ret = surfaceReticle else { return }
        if selectedSeedWorldPos == nil {
            selectedSeedWorldPos = ret.worldPosition
            selectedSeedWorldNormal = ret.worldNormal
        }
        let added = meshManager.paintSurfaceAt(
            worldPos: ret.worldPosition,
            surfaceNormal: ret.worldNormal,
            radiusMeters: targetScalePreset.brushRadiusMeters,
            isErase: isBrushEraserMode,
            respectSurfaceNormal: requestedShapeKind == .planar
        )
        paintedSurfaceCount = meshManager.paintedVoxelCount
        canUndoPaintStroke = meshManager.canUndoPaintStroke
        if added > 0 && frameCounter % 4 == 0 {
            refitSelectedSurfaceFromLiveMesh()
        }
    }

    /// Marks one corner point under the center reticle (2-point quick box or 3-point precision prism).
    public func markCornerAtReticle() {
        let maxCorners = (scopingMode == .precisionThreePoint) ? 3 : 2
        if markedCornersWorld.count >= maxCorners {
            markedCornersWorld.removeAll()
        }

        let pos: SIMD3<Float>
        let normal: SIMD3<Float>
        if isSimulatorDemoMode {
            let demoCorners: [SIMD3<Float>] = [
                SIMD3<Float>(-0.32, -0.40, -1.25),
                SIMD3<Float>(0.32, 0.40, -1.25),
                SIMD3<Float>(0.32, 0.40, -0.90),
            ]
            pos = demoCorners[min(markedCornersWorld.count, demoCorners.count - 1)]
            normal = SIMD3<Float>(0, 0, 1)
        } else if let ret = surfaceReticle {
            pos = ret.worldPosition
            normal = ret.worldNormal
        } else {
            lastStatusMessage = "请稍移动手机让黄色圆环贴上真实表面"
            return
        }

        if markedCornersWorld.isEmpty {
            selectedSeedWorldPos = pos
            selectedSeedWorldNormal = normal
        }
        markedCornersWorld.append(pos)
        let haptic = UIImpactFeedbackGenerator(style: .medium)
        haptic.impactOccurred()

        if markedCornersWorld.count >= maxCorners {
            refitSelectedSurfaceFromLiveMesh()
            lastStatusMessage = "已完成 \(maxCorners) 点框定 — 可进入下一步精校"
        } else {
            lastStatusMessage = "已定第 \(markedCornersWorld.count)/\(maxCorners) 点，继续对准下一角点"
        }
    }

    public func proceedToRefineStep() {
        refitSelectedSurfaceFromLiveMesh()
        guard activeShape?.initialized == true else {
            lastStatusMessage = "请先涂抹或框选出足够的目标表面"
            return
        }
        isBrushPaintingActive = false
        workflowStage = .refine
        lastStatusMessage = "Step 2：确认形状、补拍缺失面或放尺子校准"
    }

    public func backToScanSelectStep() {
        isRulerTapMode = false
        is2DCutMode = false
        is4DoFAlignMode = false
        workflowStage = .scanAndSelect
        lastStatusMessage = "返回 Step 1：可继续补涂或重选角点"
    }

    /// Finalizes the single object into an inspectable 3D digital twin preview card (Step 3 Closed Loop!).
    public func completeCurrentObject() {
        isBrushPaintingActive = false
        isRulerTapMode = false
        is2DCutMode = false
        is4DoFAlignMode = false

        if activeShape == nil || !(activeShape?.initialized ?? false) {
            refitSelectedSurfaceFromLiveMesh()
        }
        guard let shape = activeShape, shape.initialized, let prim = activePrimitive else {
            lastStatusMessage = "当前尚无已拟合的物体可完成"
            return
        }
        _ = ensureBundleCommitted()
        let centerF = SIMD3<Float>(Float(shape.centerX), Float(shape.centerY), Float(shape.centerZ))
        let contours = meshManager.extractSelectedObjectPreviewContours(
            corners: markedCornersWorld,
            useBrushSelection: scopingMode == .brush,
            centerWorld: centerF
        )
        // Capture current live camera frame into the texture keyframe buffer right before baking
        captureTextureKeyframeNow(force: true)
        let baked = SurfaceTextureBaker.bakeTextures(
            shape: shape,
            primitive: prim,
            opticalKind: activeOpticalKind,
            keyframes: textureKeyframes
        )
        completedSnapshot = CompletedObjectSnapshot(
            shape: shape,
            primitive: prim,
            previewContourSegments: contours,
            keyframeCount: capturedCount,
            sourceBundleId: activeBundleURL?.deletingPathExtension().lastPathComponent,
            surfaceOpticalKind: activeOpticalKind,
            bakedTextures: baked
        )
        workflowStage = .completed
        let haptic = UINotificationFeedbackGenerator()
        haptic.notificationOccurred(.success)
        lastStatusMessage = "单体建模已完成 — 可 3D 检视、保存入库或试放"
    }

    public func lockTargetAtReticle() {
        if scopingMode == .brush {
            beginBrushStroke()
            endBrushStroke()
        } else {
            markCornerAtReticle()
        }
    }

    /// Re-runs multi-shape fitting strictly on the user's brush-painted or corner-bounded real surface!
    public func refitSelectedSurfaceFromLiveMesh(cameraOverride: SIMD3<Double>? = nil) {
        let camPos = cameraOverride ?? currentCameraWorldPosition()
        var points: [SIMD3<Double>] = []

        if scopingMode == .brush {
            points = meshManager.collectBrushPaintedPoints()
        } else {
            let needed = (scopingMode == .precisionThreePoint) ? 3 : 2
            guard markedCornersWorld.count >= needed else { return }
            let camF = SIMD3<Float>(Float(camPos.x), Float(camPos.y), Float(camPos.z))
            points = meshManager.collectPointsInCorners(
                corners: markedCornersWorld,
                cameraWorldPos: camF,
                requestedKind: requestedShapeKind
            )
        }

        guard points.count >= 8 else {
            if scopingMode == .brush && paintedSurfaceCount > 0 {
                lastStatusMessage = "继续移动手机扫出更多表面并涂抹..."
            }
            return
        }

        let seedF = selectedSeedWorldPos ?? SIMD3<Float>(Float(points[0].x), Float(points[0].y), Float(points[0].z))
        let normalF = selectedSeedWorldNormal ?? SIMD3<Float>(0, 0, 1)
        let seedD = SIMD3<Double>(Double(seedF.x), Double(seedF.y), Double(seedF.z))
        let normalD = SIMD3<Double>(Double(normalF.x), Double(normalF.y), Double(normalF.z))

        // Reject phantom behind-mirror / through-window LiDAR depth points when marked as Mirror or Glass Window!
        let cleanPoints = OpticalSurfacePointFilter.filterPoints(
            points,
            seedWorldPos: seedD,
            seedNormalWorld: normalD,
            opticalKind: activeOpticalKind,
            cameraWorldPos: camPos
        )
        let effectiveRequestedKind: FittedShapeKind =
            (activeOpticalKind.rejectsInteriorDepth && requestedShapeKind == .auto) ? .planar : requestedShapeKind

        latestROIPointsDouble = cleanPoints
        liveSampledWorldPoints = cleanPoints.map { SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z)) }

        let fitted = geometryEngine.fitMultiShape(
            worldPoints: cleanPoints,
            seedWorldPos: seedD,
            seedNormalWorld: normalD,
            requestedKind: effectiveRequestedKind,
            cameraWorldPos: camPos,
            depthNoiseMeters: activeOpticalKind.rejectsInteriorDepth ? 0.022 : 0.015
        )
        activeShape = fitted
        activePrimitive = fitted.boxState
        let rejectedCount = points.count - cleanPoints.count
        if activeOpticalKind.rejectsInteriorDepth && rejectedCount > 0 {
            lastStatusMessage = "\(activeOpticalKind.displayName)已滤除\(rejectedCount)个穿透假点 · \(fitted.summaryReadoutMM)"
        } else {
            lastStatusMessage = "\(fitted.summaryReadoutMM) (\(cleanPoints.count) pts)"
        }
    }

    public func cycleHiddenLineMode() {
        switch hiddenLineMode {
        case .hidden: hiddenLineMode = .dashed
        case .dashed: hiddenLineMode = .xray
        case .xray: hiddenLineMode = .hidden
        }
        lastStatusMessage = "Lines: \(hiddenLineMode.displayName)"
    }

    /// Places a starter primitive 1.2m directly ahead if no depth points have initialized one yet.
    public func placeTargetInFrontOfCamera() {
        lockTargetAtReticle()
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
    public func saveActiveObjectToLibrary(
        name: String,
        rigidity: ObjectRigidity,
        isReference: Bool,
        swingMM: Double = 0,
        opticalKind: SurfaceOpticalKind? = nil
    ) {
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
            surfaceOpticalKind: opticalKind ?? activeOpticalKind,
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

            // Refresh the multi-shape fit from the latest live growing LiDAR surface mesh (Plane / Cylinder / Box / Freeform).
            let fCam = SIMD3<Double>(
                Double(chosenFrame.camera.transform.columns.3.x),
                Double(chosenFrame.camera.transform.columns.3.y),
                Double(chosenFrame.camera.transform.columns.3.z)
            )
            self.refitSelectedSurfaceFromLiveMesh(cameraOverride: fCam)
            if let shape = self.activeShape, shape.initialized {
                self.convergenceBanner = "\(isAuto ? "Auto " : "")KF #\(self.capturedCount + 1) · \(shape.summaryReadoutMM)"
            }
            _ = fallbackROI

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

    // MARK: - S2 Active Experiment Planner, Measured Room Placement, 3-Tier Relocalization & Export

    public func currentPlannerRecommendation() -> PlannerRecommendation {
        let fitEval = showVirtualSlotOverlay ? currentFitEvaluation()?.result.decision : nil
        let recs = ActiveExperimentPlanner.recommend(
            primitive: hasValidSelection ? activePrimitive : nil,
            fittedShape: hasValidSelection ? activeShape : nil,
            fitDecision: fitEval,
            targetToleranceMeters: 0.010,
            userHasRulerOrCard: !calibrationTools.isEmpty,
            surfaceOpticalKind: activeOpticalKind
        )
        return recs.first
            ?? PlannerRecommendation(
                kind: .captureAdditionalViewpoint, title: "按住画笔涂抹物体表面", detail: "", utilityScore: 0)
    }

    public func saveRoomDocument() {
        try? roomStore.save(roomDocument)
    }

    /// Places a finished object into the persistent Measured Room at its real AR 4-DoF pose,
    /// and runs ChangeDetectionEngine to catch moved/hinged items without pulling rigid walls.
    public func addSnapshotToMeasuredRoom(
        snapshot: CompletedObjectSnapshot,
        name: String,
        rigidity: ObjectRigidity,
        opticalKind: SurfaceOpticalKind? = nil
    ) {
        let roomFromAR = arFromRoomTransform.inverted()
        let centerAR = snapshot.primitive.centerWorld
        let centerRoom = roomFromAR.apply(to: centerAR)
        let floorY = max(0.0, (centerAR.y - snapshot.primitive.heightMeters * 0.5) - roomFloorYWorld)
        let yawRoom = snapshot.primitive.yawRadians + roomFromAR.yawRadians
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "物体" : name

        // Check if this overlaps an existing measured object in the room -> trigger ChangeDetectionEngine!
        let activeRoomId = roomDocument.activeRoomId
        if let existing = roomDocument.measuredInstances.first(where: { item in
            item.roomId == activeRoomId
                && (item.name == cleanName
                    || hypot(item.xMeters - centerRoom.x, item.zMeters - centerRoom.z) < 0.45)
        }) {
            if let change = ChangeDetectionEngine.detectChange(
                previous: existing,
                newPositionWorld: SIMD3<Double>(centerRoom.x, floorY, centerRoom.z),
                newYawRadians: yawRoom
            ) {
                pendingChangeEvent = change
                pendingChangeObservation = (SIMD3<Double>(centerRoom.x, floorY, centerRoom.z), yawRoom)
                lastStatusMessage = "检测到「\(existing.name)」发生位姿变化，请确认是否隔离出刚性锚点池"
                return
            }
        }

        let newInst = RoomObjectInstance(
            assetId: snapshot.id,
            name: cleanName,
            roomId: activeRoomId,
            rigidity: rigidity,
            surfaceOpticalKind: opticalKind ?? snapshot.surfaceOpticalKind,
            xMeters: centerRoom.x,
            yMeters: floorY,
            zMeters: centerRoom.z,
            yawRadians: yawRoom,
            widthMeters: snapshot.primitive.widthMeters,
            heightMeters: snapshot.primitive.heightMeters,
            depthMeters: snapshot.shape.depthObserved ? snapshot.primitive.depthMeters : 0.04,
            widthStdMeters: snapshot.primitive.widthStdMeters,
            heightStdMeters: snapshot.primitive.heightStdMeters,
            depthStdMeters: snapshot.primitive.depthStdMeters,
            hasUnboundedUnknownFace: snapshot.primitive.hasUnboundedUnknownFace,
            swingClearanceMeters: rigidity == .articulated ? 0.45 : 0.0,
            swingOpenEnabled: rigidity == .articulated,
            focusLOD: .lod1RoomContext,
            lastObservedEpochId: "epoch-\(currentEpochIndex)"
        )
        roomDocument.measuredInstances.append(newInst)
        roomDocument.measuredInstances = RoomLODManager.assignLODs(
            instances: roomDocument.measuredInstances,
            activeFocusInstanceId: nil,
            activeRoomId: activeRoomId
        )
        saveRoomDocument()
        lastStatusMessage = "已按真实 AR 坐标将「\(cleanName)」加入房间实测（同屏 LOD 1 可见）"
    }

    public func resolvePendingChange(_ choice: ChangeResolutionChoice) {
        guard let event = pendingChangeEvent, let obs = pendingChangeObservation,
            let idx = roomDocument.measuredInstances.firstIndex(where: { $0.id == event.instanceId })
        else {
            pendingChangeEvent = nil
            pendingChangeObservation = nil
            return
        }
        roomDocument.measuredInstances[idx] = ChangeDetectionEngine.applyResolution(
            choice,
            to: roomDocument.measuredInstances[idx],
            observedPosition: obs.position,
            observedYawRadians: obs.yaw,
            epochId: "epoch-\(currentEpochIndex)"
        )
        saveRoomDocument()
        pendingChangeEvent = nil
        pendingChangeObservation = nil
        lastStatusMessage = "已处理变化：\(event.instanceName) → \(choice.displayName)"
    }

    /// Estimates real room shell dimensions directly from live scanned LiDAR wall/floor triangles.
    @discardableResult
    public func autoMeasureRoomShellFromLiDAR() -> String {
        guard let est = meshManager.estimateRoomShellFromMesh() else {
            let msg = "尚未扫到足够墙面网格，请原地慢转一圈扫墙体后再点"
            lastStatusMessage = msg
            return msg
        }
        roomFloorYWorld = est.floorY
        if let idx = roomDocument.rooms.firstIndex(where: { $0.id == roomDocument.activeRoomId }) {
            roomDocument.rooms[idx].widthMeters = est.width
            roomDocument.rooms[idx].depthMeters = est.depth
            roomDocument.rooms[idx].heightMeters = est.height
            // Center room frame on estimated room center so 2D floorplan aligns naturally!
            arFromRoomTransform = Transform4DoF(tx: est.centerXZ.x, ty: est.floorY, tz: est.centerXZ.y, yawRadians: 0)
            saveRoomDocument()
        }
        let msg = String(format: "已自动量出房壳：宽 %.2fm × 深 %.2fm × 高 %.2fm", est.width, est.depth, est.height)
        lastStatusMessage = msg
        return msg
    }

    /// Copies all Measured Room objects into the active virtual Design Layout without mutating Measured World.
    public func syncMeasuredRoomToActiveDesignLayout() {
        guard let lIdx = roomDocument.designLayouts.firstIndex(where: { $0.id == roomDocument.activeLayoutId }) else { return }
        roomDocument.designLayouts[lIdx].instances = roomDocument.measuredInstances.filter { $0.roomId == roomDocument.activeRoomId }
        saveRoomDocument()
        lastStatusMessage = "已将 \(roomDocument.designLayouts[lIdx].instances.count) 件实测物体复制到虚拟排布方案"
    }

    /// Tier 1 Automatic Static-Only Relocalization (excludes articulated doors & soft curtains).
    public func attemptRoomRelocalizationTier1() {
        let rigidSaved = RoomLODManager.rigidLocalizationAnchors(
            from: roomDocument.measuredInstances, inRoomId: roomDocument.activeRoomId)
        let worldAnchors = rigidSaved.map {
            RigidAnchorObservation(anchorId: $0.id, position: SIMD3<Double>($0.xMeters, $0.yMeters, $0.zMeters))
        }
        // Current AR session observations (if active primitive matches a rigid anchor, include it; otherwise gracefully fall back to Tier 3)
        var currentObs: [RigidAnchorObservation] = []
        if let prim = activePrimitive, prim.initialized, let firstRigid = rigidSaved.first {
            currentObs.append(RigidAnchorObservation(anchorId: firstRigid.id, position: prim.centerWorld))
        }
        let res = SubmapRegistrationEngine.attemptTier1AutoAlignment(
            submapId: "submap-\(sessionId.prefix(6))",
            submapAnchors: currentObs,
            worldAnchors: worldAnchors
        )
        latestRelocalizationResult = res
        if res.outcome == .tier1AutoStaticAligned {
            arFromRoomTransform = res.transformWorldFromSubmap.inverted()
        }
        lastStatusMessage = res.reason
    }

    public func beginTier2CornerRelocalization() {
        isTier2CornerPickMode = true
        tier2PickedARCorners.removeAll()
        lastStatusMessage = "Tier 2 对齐：用中心准星依次点选房间内 2 个刚性固定物体/墙角"
    }

    public func pickTier2CornerAtReticle() {
        guard let hit = surfaceReticle else {
            lastStatusMessage = "请先将准星对准真实刚性墙角/物体表面"
            return
        }
        let pt = SIMD3<Double>(Double(hit.worldPosition.x), Double(hit.worldPosition.y), Double(hit.worldPosition.z))
        tier2PickedARCorners.append(pt)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        if tier2PickedARCorners.count >= 2 {
            let rigid = RoomLODManager.rigidLocalizationAnchors(
                from: roomDocument.measuredInstances, inRoomId: roomDocument.activeRoomId)
            let roomTargets: [SIMD3<Double>]
            if rigid.count >= 2 {
                roomTargets = [
                    SIMD3(rigid[0].xMeters, rigid[0].yMeters, rigid[0].zMeters),
                    SIMD3(rigid[1].xMeters, rigid[1].yMeters, rigid[1].zMeters),
                ]
            } else {
                let room = roomDocument.rooms.first { $0.id == roomDocument.activeRoomId } ?? RoomShellRecord()
                roomTargets = [
                    SIMD3(-room.widthMeters * 0.5, 0, -room.depthMeters * 0.5),
                    SIMD3(room.widthMeters * 0.5, 0, -room.depthMeters * 0.5),
                ]
            }
            let res = SubmapRegistrationEngine.applyTier2ManualPointAlignment(
                submapId: "submap-\(sessionId.prefix(6))",
                pickedSubmapPoints: Array(tier2PickedARCorners.prefix(2)),
                pickedWorldPoints: roomTargets
            )
            latestRelocalizationResult = res
            if res.outcome == .tier2HumanAssistedAligned {
                arFromRoomTransform = res.transformWorldFromSubmap.inverted()
            }
            isTier2CornerPickMode = false
            tier2PickedARCorners.removeAll()
            lastStatusMessage = res.reason
        } else {
            lastStatusMessage = "已选第 1/2 个刚性特征点，请对准第 2 个墙角或固定物体"
        }
    }

    public func exportSnapshotToOBJFile(
        snapshot: CompletedObjectSnapshot,
        name: String,
        rigidity: ObjectRigidity,
        opticalKind: SurfaceOpticalKind? = nil
    ) -> URL? {
        let tempAsset = PersonalObjectAsset(
            id: snapshot.id,
            name: name.isEmpty ? "ScannedObject" : name,
            rigidity: rigidity,
            surfaceOpticalKind: opticalKind ?? snapshot.surfaceOpticalKind,
            primitive: snapshot.primitive
        )
        let objText = RoomGeometryExporter.exportAssetOBJ(
            asset: tempAsset,
            shapeKind: snapshot.shape.detectedKind,
            cylinderRadiusMeters: snapshot.shape.cylinderRadiusMeters,
            depthObserved: snapshot.shape.depthObserved
        )
        let safeName = name.replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("RoomTwin_\(safeName.isEmpty ? "Object" : safeName).obj")
        do {
            try objText.write(to: fileURL, atomically: true, encoding: .utf8)
            return fileURL
        } catch {
            lastStatusMessage = "导出 OBJ 失败: \(error.localizedDescription)"
            return nil
        }
    }

    public func exportRoomOBJFile(useMeasured: Bool) -> URL? {
        let room = roomDocument.rooms.first { $0.id == roomDocument.activeRoomId } ?? RoomShellRecord()
        let items =
            useMeasured
            ? roomDocument.measuredInstances.filter { $0.roomId == room.id }
            : (roomDocument.designLayouts.first { $0.id == roomDocument.activeLayoutId }?.instances ?? [])
        let label = useMeasured ? "Measured" : "Design"
        let objText = RoomGeometryExporter.exportRoomOBJ(room: room, instances: items, label: label)
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("RoomTwin_\(label)Room.obj")
        try? objText.write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL
    }

    public func exportRoomJSONReportFile(useMeasured: Bool) -> URL? {
        let room = roomDocument.rooms.first { $0.id == roomDocument.activeRoomId } ?? RoomShellRecord()
        let items =
            useMeasured
            ? roomDocument.measuredInstances.filter { $0.roomId == room.id }
            : (roomDocument.designLayouts.first { $0.id == roomDocument.activeLayoutId }?.instances ?? [])
        let label = useMeasured ? "实测房间报告" : "虚拟排布报告"
        guard let data = try? RoomGeometryExporter.exportJSONReport(title: label, instances: items) else { return nil }
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("RoomTwin_Report.json")
        try? data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    // MARK: - Full-Room Scan, Interactive AR Placement & Camera Texture Keyframe Cache

    public func captureTextureKeyframeNow(force: Bool = false) {
        guard let pb = currentPixelBuffer else { return }
        let camPos = SIMD3<Float>(
            latestCameraTransform.columns.3.x, latestCameraTransform.columns.3.y, latestCameraTransform.columns.3.z)
        if !force, let last = textureKeyframes.last {
            let moved = simd_distance(camPos, last.cameraWorldPosition)
            let fwdA = SIMD3<Float>(
                -latestCameraTransform.columns.2.x, -latestCameraTransform.columns.2.y, -latestCameraTransform.columns.2.z)
            let fwdB = SIMD3<Float>(-last.cameraTransform.columns.2.x, -last.cameraTransform.columns.2.y, -last.cameraTransform.columns.2.z)
            let angleCos = simd_dot(simd_normalize(fwdA), simd_normalize(fwdB))
            if moved < 0.14 && angleCos > 0.96 { return }
        }
        guard
            let kf = SurfaceTextureBaker.makeKeyframe(
                pixelBuffer: pb,
                cameraTransform: latestCameraTransform,
                intrinsics: latestCameraIntrinsics,
                timestamp: CACurrentMediaTime()
            )
        else { return }
        textureKeyframes.append(kf)
        if textureKeyframes.count > 10 {
            textureKeyframes.removeFirst()
        }
    }

    public func refreshLiveRoomShellEstimate() {
        if let est = meshManager.estimateRoomShellFromMesh() {
            liveRoomShellPreview = RoomShellOverlayPreview(
                centerXZ: SIMD2<Float>(Float(est.centerXZ.x), Float(est.centerXZ.y)),
                floorY: Float(est.floorY),
                widthMeters: Float(est.width),
                depthMeters: Float(est.depth),
                heightMeters: Float(est.height),
                openingPositionsWorld: markedRoomOpenings.map(\.worldPosition)
            )
        } else if isSimulatorDemoMode {
            liveRoomShellPreview = RoomShellOverlayPreview(
                centerXZ: SIMD2<Float>(0, -1.2),
                floorY: -0.5,
                widthMeters: 3.6,
                depthMeters: 4.4,
                heightMeters: 2.6,
                openingPositionsWorld: markedRoomOpenings.map(\.worldPosition)
            )
        }
    }

    public func markRoomOpeningAtReticle(label: String) {
        guard let hit = surfaceReticle else {
            lastStatusMessage = "请先将准星对准门洞或窗户边缘"
            return
        }
        markedRoomOpenings.append(RoomOpeningMarker(label: label, worldPosition: hit.worldPosition))
        refreshLiveRoomShellEstimate()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        lastStatusMessage = "已标记「\(label)」（共 \(markedRoomOpenings.count) 个开口）"
    }

    public func clearRoomOpenings() {
        markedRoomOpenings.removeAll()
        refreshLiveRoomShellEstimate()
    }

    @discardableResult
    public func commitFullRoomShell() -> String {
        refreshLiveRoomShellEstimate()
        let msg = autoMeasureRoomShellFromLiDAR()
        showRoomContextOverlay = true
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        return msg
    }

    // MARK: - Interactive AR Placement (Works Independently of Active Scan!)

    public func ensurePlacementAssetReady() {
        if let selId = selectedAssetForFitId, let asset = libraryAssets.first(where: { $0.id == selId }) {
            loadPlacementTarget(from: asset)
        } else if let first = libraryAssets.first {
            selectedAssetForFitId = first.id
            loadPlacementTarget(from: first)
        } else if let prim = activePrimitive, prim.initialized {
            placementTargetName = "当前扫描物体"
            placementWidthMeters = prim.widthMeters
            placementHeightMeters = prim.heightMeters
            placementDepthMeters = max(0.06, prim.depthMeters)
            placementWidthStdMeters = prim.widthStdMeters
            placementDepthStdMeters = prim.depthStdMeters
            placementRigidity = .static
            placementOpticalKind = activeOpticalKind
            placementSwingMeters = 0.0
            placementShowSwing = false
        }
        evaluateARPlacementCollision()
    }

    public func startARPlacement(asset: PersonalObjectAsset) {
        selectedAssetForFitId = asset.id
        loadPlacementTarget(from: asset)
        isPlacementAnchored = false
        if let hit = surfaceReticle {
            placementBaseCenter = hit.worldPosition
        }
        appScanMode = .arPlacement
        evaluateARPlacementCollision()
    }

    public func selectPlacementPreset(name: String, width: Double, height: Double, depth: Double, swing: Double = 0) {
        selectedAssetForFitId = nil
        placementTargetName = name
        placementWidthMeters = width
        placementHeightMeters = height
        placementDepthMeters = depth
        placementWidthStdMeters = 0.012
        placementDepthStdMeters = 0.012
        placementRigidity = swing > 0.05 ? .articulated : .static
        placementOpticalKind = .standard
        placementSwingMeters = swing
        placementShowSwing = swing > 0.05
        isPlacementAnchored = false
        evaluateARPlacementCollision()
        lastStatusMessage = "AR 试放已切换为：\(name)"
    }

    private func loadPlacementTarget(from asset: PersonalObjectAsset) {
        placementTargetName = asset.name
        placementWidthMeters = asset.primitive.widthMeters
        placementHeightMeters = asset.primitive.heightMeters
        placementDepthMeters = max(0.05, asset.primitive.depthMeters)
        placementWidthStdMeters = asset.primitive.widthStdMeters
        placementDepthStdMeters = asset.primitive.depthStdMeters
        placementRigidity = asset.rigidity
        placementOpticalKind = asset.surfaceOpticalKind
        placementSwingMeters = asset.rigidity == .articulated ? max(0.40, asset.articulatedSwingMeters) : asset.articulatedSwingMeters
        placementShowSwing = asset.rigidity == .articulated
    }

    public func togglePlacementAnchor() {
        if !isPlacementAnchored, let hit = surfaceReticle {
            placementBaseCenter = hit.worldPosition
        }
        isPlacementAnchored.toggle()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        evaluateARPlacementCollision()
        lastStatusMessage = isPlacementAnchored ? "已落位固定「\(placementTargetName)」，可绕行查看或微调旋转" : "已解除固定，虚影恢复跟随准星移动"
    }

    public func rotatePlacement(deltaDegrees: Float) {
        placementYawRadians += deltaDegrees * .pi / 180.0
        evaluateARPlacementCollision()
    }

    public func nudgePlacement(dxMeters: Float = 0, dzMeters: Float = 0) {
        let c = cos(placementYawRadians)
        let s = sin(placementYawRadians)
        let right = SIMD3<Float>(c, 0, -s)
        let fwd = SIMD3<Float>(s, 0, c)
        placementBaseCenter += right * dxMeters + fwd * dzMeters
        evaluateARPlacementCollision()
    }

    public func evaluateARPlacementCollision() {
        let check = meshManager.checkOBBCollisionWithLiveMesh(
            baseCenter: placementBaseCenter,
            widthMeters: Float(placementWidthMeters),
            heightMeters: Float(placementHeightMeters),
            depthMeters: Float(placementDepthMeters),
            yawRadians: placementYawRadians
        )

        var combinedStatus = check.status
        var message: String
        switch check.status {
        case .fail:
            message = "✕ 会撞到实测墙体/现有家具（\(check.collidingPointCount) 处干涉）"
        case .marginalNeedsRemeasure:
            message = "⚠ 紧贴障碍物（余量 < 4cm，建议微调位置）"
        case .pass, .blockedByUnknown:
            message = "✓ 空间充足，此处放得下"
        }

        if showVirtualSlotOverlay {
            let slotClearanceMM = slotWidthMM - placementWidthMeters * 1000.0 - requiredMarginMM
            if slotClearanceMM < 0 {
                combinedStatus = .fail
                message = String(format: "✕ 超出凹槽宽 %.0fmm", abs(slotClearanceMM))
            } else if slotClearanceMM < placementWidthStdMeters * 2000.0 && combinedStatus == .pass {
                combinedStatus = .marginalNeedsRemeasure
                message = String(format: "⚠ 凹槽临界（余量 %.0fmm 在 ±2σ 内）", slotClearanceMM)
            }
        }
        placementCollisionStatus = combinedStatus
        placementCollisionMessage = message
    }

    public func savePlacedFurnitureToDesignLayout() {
        let roomFromAR = arFromRoomTransform.inverted()
        let roomPt = roomFromAR.apply(
            to: SIMD3<Double>(Double(placementBaseCenter.x), Double(placementBaseCenter.y), Double(placementBaseCenter.z)))
        let yawRoom = Double(placementYawRadians) + roomFromAR.yawRadians

        let inst = RoomObjectInstance(
            assetId: selectedAssetForFitId ?? UUID().uuidString,
            name: placementTargetName,
            roomId: roomDocument.activeRoomId,
            rigidity: placementRigidity,
            surfaceOpticalKind: placementOpticalKind,
            xMeters: roomPt.x,
            yMeters: 0,
            zMeters: roomPt.z,
            yawRadians: yawRoom,
            widthMeters: placementWidthMeters,
            heightMeters: placementHeightMeters,
            depthMeters: placementDepthMeters,
            widthStdMeters: placementWidthStdMeters,
            heightStdMeters: placementWidthStdMeters,
            depthStdMeters: placementDepthStdMeters,
            swingClearanceMeters: placementSwingMeters,
            swingOpenEnabled: placementShowSwing
        )
        if let idx = roomDocument.designLayouts.firstIndex(where: { $0.id == roomDocument.activeLayoutId }) {
            roomDocument.designLayouts[idx].instances.append(inst)
            saveRoomDocument()
            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
            lastStatusMessage = "已将「\(placementTargetName)」存入虚拟房间排布方案 ✓"
        }
    }

    private func buildCurrentARPlacementGhost() -> ARPlacementGhostState? {
        guard appScanMode == .arPlacement else { return nil }
        return ARPlacementGhostState(
            baseCenterWorld: placementBaseCenter,
            widthMeters: Float(placementWidthMeters),
            heightMeters: Float(placementHeightMeters),
            depthMeters: Float(placementDepthMeters),
            widthStdMeters: Float(placementWidthStdMeters),
            depthStdMeters: Float(placementDepthStdMeters),
            yawRadians: placementYawRadians,
            isAnchored: isPlacementAnchored,
            collisionStatus: placementCollisionStatus,
            swingClearanceMeters: Float(placementSwingMeters),
            showSwingArc: placementShowSwing,
            slotWidthMeters: showVirtualSlotOverlay ? Float(slotWidthMM / 1000.0) : nil
        )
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
            let batch = meshManager.buildRenderBatch(
                cameraWorldPos: camPos,
                selectedCorners: markedCornersWorld,
                useBrushSelection: scopingMode == .brush,
                showSurfaceContours: showSurfaceContours
            )
            let liveGeom = PrimitiveOverlayGeometryBuilder.build(
                primitive: (appScanMode == .singleObject && hasValidSelection) ? activePrimitive : nil,
                fittedShape: (appScanMode == .singleObject && hasValidSelection) ? activeShape : nil,
                cameraWorldPosition: camPos,
                hiddenLineMode: hiddenLineMode,
                surfaceReticle: (appScanMode != .singleObject || workflowStage == .scanAndSelect) ? surfaceReticle : nil,
                liveSurfaceEdgeVertices: batch.surfaceEdgeLines,
                occluderTriangleVertices: hiddenLineMode == .xray ? [] : batch.occluderTriangles,
                sampledWorldPoints: liveSampledWorldPoints,
                showSampledPoints: showLiDARDebugPoints,
                showUncertaintyShell: showUncertaintyShell,
                virtualSlotWidthMeters: (appScanMode == .singleObject && showVirtualSlotOverlay) ? (slotWidthMM / 1000.0) : nil,
                virtualSlotDecision: fitEval?.result.decision,
                gravityLevelRotation: levelRot,
                rulerEndpointsWorld: rulerPair,
                sideProfileFace: sideProfileCheckFace,
                translucentRelocalizeTint: is4DoFAlignMode,
                surfaceOpticalKind: activeOpticalKind,
                roomContextInstances: showRoomContextOverlay ? roomDocument.measuredInstances : [],
                arSessionFromRoomTransform: arFromRoomTransform,
                roomShellPreview: appScanMode == .fullRoom ? liveRoomShellPreview : nil,
                arPlacementGhost: buildCurrentARPlacementGhost()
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
        let camPosF = SIMD3<Float>(
            latestCameraTransform.columns.3.x,
            latestCameraTransform.columns.3.y,
            latestCameraTransform.columns.3.z
        )
        let fitEval = showVirtualSlotOverlay ? currentFitEvaluation() : nil
        let levelRot = currentManualGravityRotation()
        let rulerPair = rulerEndpointsWorld.map {
            (
                SIMD3<Float>(Float($0.0.x), Float($0.0.y), Float($0.0.z)),
                SIMD3<Float>(Float($0.1.x), Float($0.1.y), Float($0.1.z))
            )
        }
        let batch = meshManager.buildRenderBatch(
            cameraWorldPos: camPosF,
            selectedCorners: markedCornersWorld,
            useBrushSelection: scopingMode == .brush,
            showSurfaceContours: showSurfaceContours
        )
        let liveGeom = PrimitiveOverlayGeometryBuilder.build(
            primitive: (appScanMode == .singleObject && hasValidSelection) ? activePrimitive : nil,
            fittedShape: (appScanMode == .singleObject && hasValidSelection) ? activeShape : nil,
            cameraWorldPosition: camPosF,
            hiddenLineMode: hiddenLineMode,
            surfaceReticle: (appScanMode != .singleObject || workflowStage == .scanAndSelect || isBrushPaintingActive)
                ? surfaceReticle : nil,
            liveSurfaceEdgeVertices: batch.surfaceEdgeLines,
            occluderTriangleVertices: hiddenLineMode == .xray ? [] : batch.occluderTriangles,
            sampledWorldPoints: liveSampledWorldPoints,
            showSampledPoints: showLiDARDebugPoints,
            showUncertaintyShell: showUncertaintyShell,
            virtualSlotWidthMeters: (appScanMode == .singleObject && showVirtualSlotOverlay) ? (slotWidthMM / 1000.0) : nil,
            virtualSlotDecision: fitEval?.result.decision,
            gravityLevelRotation: levelRot,
            rulerEndpointsWorld: rulerPair,
            sideProfileFace: sideProfileCheckFace,
            translucentRelocalizeTint: is4DoFAlignMode,
            surfaceOpticalKind: activeOpticalKind,
            roomContextInstances: showRoomContextOverlay ? roomDocument.measuredInstances : [],
            arSessionFromRoomTransform: arFromRoomTransform,
            roomShellPreview: appScanMode == .fullRoom ? liveRoomShellPreview : nil,
            arPlacementGhost: buildCurrentARPlacementGhost()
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

    public nonisolated func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        let meshAnchors = anchors.compactMap { $0 as? ARMeshAnchor }
        guard !meshAnchors.isEmpty else { return }
        let box = UncheckedMeshAnchorsBox(anchors: meshAnchors)
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.meshManager.upsert(meshAnchors: box.anchors)
            self.scannedMeshTriangles = self.meshManager.scannedTriangleCount
            if self.hasValidSelection {
                self.refitSelectedSurfaceFromLiveMesh()
            }
        }
    }

    public nonisolated func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        let meshAnchors = anchors.compactMap { $0 as? ARMeshAnchor }
        guard !meshAnchors.isEmpty else { return }
        let box = UncheckedMeshAnchorsBox(anchors: meshAnchors)
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.meshManager.upsert(meshAnchors: box.anchors)
            self.scannedMeshTriangles = self.meshManager.scannedTriangleCount
            if self.hasValidSelection {
                self.refitSelectedSurfaceFromLiveMesh()
            }
        }
    }

    public nonisolated func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        let ids = anchors.compactMap { ($0 as? ARMeshAnchor)?.identifier }
        guard !ids.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.meshManager.remove(anchorIDs: ids)
            self.scannedMeshTriangles = self.meshManager.scannedTriangleCount
        }
    }

    public nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let frameTs = frame.timestamp
        let pbBox = UncheckedPixelBufferBox(buffer: frame.capturedImage)
        let camTransform = frame.camera.transform
        let camIntrinsics = frame.camera.intrinsics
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

        // Compute Apple Measure-style center raycast reticle on ARKit planes / LiDAR depth.
        let centerRaycastHit: (pos: SIMD3<Float>, normal: SIMD3<Float>, isPlane: Bool, label: String, dist: Double)?
        if Int(frameTs * 60.0) % 2 == 0 {
            centerRaycastHit = Self.computeCenterReticleHit(session: session, frame: frame)
        } else {
            centerRaycastHit = nil
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.currentPixelBuffer = pbBox.buffer
            self.latestCameraTransform = camTransform
            self.latestCameraIntrinsics = camIntrinsics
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

            if let hit = centerRaycastHit {
                self.surfaceReticle = SurfaceReticleState(
                    worldPosition: hit.pos,
                    worldNormal: hit.normal,
                    isSnappedToPlane: hit.isPlane,
                    radiusMeters: self.targetScalePreset.reticleRadiusMeters
                )
                self.reticleDistanceMeters = hit.dist
                self.reticleSurfaceLabel = hit.label
            }

            // Continuous spray-painting at ~30 Hz while holding the Brush Paint button!
            if self.appScanMode == .singleObject && self.isBrushPaintingActive && self.frameCounter % 2 == 0 {
                self.applyBrushSampleAtCurrentReticle()
            }

            // Cache diverse multi-view RGB keyframes during scanning for real perspective-corrected textures!
            if self.appScanMode == .singleObject && (self.isBrushPaintingActive || self.hasValidSelection) && self.frameCounter % 20 == 0 {
                self.captureTextureKeyframeNow(force: false)
            }

            // Live Full-Room Shell estimation refresh (~4 Hz)
            if self.appScanMode == .fullRoom && self.frameCounter % 15 == 0 {
                self.refreshLiveRoomShellEstimate()
            }

            // Live AR Placement reticle tracking & real-time LiDAR obstacle collision check (~10 Hz)
            if self.appScanMode == .arPlacement {
                if !self.isPlacementAnchored, let hit = self.surfaceReticle {
                    self.placementBaseCenter = hit.worldPosition
                }
                if self.frameCounter % 6 == 0 {
                    self.evaluateARPlacementCollision()
                }
            }

            // Auto-capture keyframes during Step 2 (Refine) once object is scoped.
            if self.workflowStage == .refine, let prim = self.activePrimitive, prim.initialized {
                if self.frameCounter % 3 == 0 {
                    let (_, _, gyroMag) = self.imuRecorder.snapshot()
                    let camPos = SIMD3<Double>(
                        Double(camTransform.columns.3.x), Double(camTransform.columns.3.y), Double(camTransform.columns.3.z))
                    let eval = self.autoCaptureSM.evaluate(
                        enabled: self.autoCaptureEnabled,
                        timestamp: frameTs,
                        sharpnessScore: self.roiSharpness,
                        gyroMagnitudeRadPerSec: gyroMag,
                        cameraPos: camPos,
                        targetCenter: prim.centerWorld,
                        hasValidDepthInROI: !self.latestROIPointsDouble.isEmpty
                    )
                    self.autoCapturePhase = eval.phase
                    self.autoCaptureProgress = eval.stabilityProgress
                    self.autoCaptureGuidance = eval.guidanceText

                    if eval.shouldTriggerCapture {
                        self.captureKeyframe(isAuto: true)
                    }
                }
            } else {
                self.autoCapturePhase = .searching
                self.autoCaptureProgress = 0
                if self.isBrushPaintingActive {
                    self.autoCaptureGuidance =
                        self.isBrushEraserMode ? "正在擦除选区..." : "正在涂抹目标表面（已选 \(self.paintedSurfaceCount) 块）..."
                } else if let dist = self.reticleDistanceMeters {
                    self.autoCaptureGuidance = String(format: "准星 %.2fm (%@)", dist, self.reticleSurfaceLabel)
                } else {
                    self.autoCaptureGuidance = "缓慢移动手机扫出真实表面线条"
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
        let demoKind: FittedShapeKind = (requestedShapeKind == .auto) ? .cylinder : requestedShapeKind
        meshManager.loadSimulatorDemoMesh(kind: demoKind)
        meshManager.paintAllDemoChunks()
        paintedSurfaceCount = meshManager.paintedVoxelCount
        canUndoPaintStroke = meshManager.canUndoPaintStroke
        scannedMeshTriangles = meshManager.scannedTriangleCount

        let seedPos: SIMD3<Float>
        let seedN: SIMD3<Float>
        switch demoKind {
        case .planar:
            seedPos = SIMD3<Float>(0, 0.05, -1.35)
            seedN = SIMD3<Float>(0, 0, 1)
            reticleSurfaceLabel = "门板 / 竖直平面"
        case .cylinder:
            seedPos = SIMD3<Float>(0, -0.05, -1.25)
            seedN = SIMD3<Float>(0, 0, 1)
            reticleSurfaceLabel = "圆柱 / 圆凳"
        case .box, .freeform, .auto:
            seedPos = SIMD3<Float>(0, 0, -1.25)
            seedN = SIMD3<Float>(0, 0, 1)
            reticleSurfaceLabel = "鞋柜 / 盒体"
        }

        selectedSeedWorldPos = seedPos
        selectedSeedWorldNormal = seedN
        surfaceReticle = SurfaceReticleState(
            worldPosition: seedPos,
            worldNormal: seedN,
            isSnappedToPlane: true,
            radiusMeters: 0.045
        )
        reticleDistanceMeters = 1.25
        workflowStage = .scanAndSelect
        refitSelectedSurfaceFromLiveMesh(cameraOverride: SIMD3<Double>(0.55, 0.28, 0.15))
        fps = 60.0
        roiSharpness = 34.0
        autoCapturePhase = .stabilising
        autoCaptureProgress = 0.65
        autoCaptureGuidance = "模拟器演示：可直接点「下一步」或「完成」体验闭环"
    }

    private nonisolated static func computeCenterReticleHit(
        session: ARSession,
        frame: ARFrame
    ) -> (pos: SIMD3<Float>, normal: SIMD3<Float>, isPlane: Bool, label: String, dist: Double)? {
        let camT = frame.camera.transform
        let camOrigin = SIMD3<Float>(camT.columns.3.x, camT.columns.3.y, camT.columns.3.z)
        let camForward = simd_normalize(-SIMD3<Float>(camT.columns.2.x, camT.columns.2.y, camT.columns.2.z))

        // 1. Prefer ARKit detected plane geometry (Apple Measure style snap)
        let planeQuery = ARRaycastQuery(origin: camOrigin, direction: camForward, allowing: .existingPlaneGeometry, alignment: .any)
        if let hit = session.raycast(planeQuery).first {
            let t = hit.worldTransform
            let pos = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            let normal = simd_normalize(SIMD3<Float>(t.columns.1.x, t.columns.1.y, t.columns.1.z))
            let dist = Double(simd_distance(camOrigin, pos))
            let label = abs(normal.y) > 0.75 ? "Horizontal Plane" : "Vertical Plane"
            return (pos, normal, true, label, dist)
        }

        // 2. Fallback to ARKit estimated plane
        let estQuery = ARRaycastQuery(origin: camOrigin, direction: camForward, allowing: .estimatedPlane, alignment: .any)
        if let hit = session.raycast(estQuery).first {
            let t = hit.worldTransform
            let pos = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            let normal = simd_normalize(SIMD3<Float>(t.columns.1.x, t.columns.1.y, t.columns.1.z))
            let dist = Double(simd_distance(camOrigin, pos))
            let label = abs(normal.y) > 0.75 ? "Estimated Horizontal" : "Estimated Surface"
            return (pos, normal, false, label, dist)
        }

        // 3. Fallback to center LiDAR depth pixel
        if let depthMap = frame.sceneDepth?.depthMap {
            CVPixelBufferLockBaseAddress(depthMap, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
            let dW = CVPixelBufferGetWidth(depthMap)
            let dH = CVPixelBufferGetHeight(depthMap)
            let dRow = CVPixelBufferGetBytesPerRow(depthMap)
            if let base = CVPixelBufferGetBaseAddress(depthMap) {
                let z = base.advanced(by: (dH / 2) * dRow).assumingMemoryBound(to: Float.self)[dW / 2]
                if z.isFinite && z >= 0.18 && z <= 4.0 {
                    let pos = camOrigin + camForward * z
                    return (pos, -camForward, false, "LiDAR Surface", Double(z))
                }
            }
        }
        return nil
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

    /// Unprojects high/medium-confidence LiDAR depth pixels strictly within `radiusMeters` of `anchorWorld`
    /// (and optionally above a supporting tabletop/floor `minYWorld`) so adjacent desks/walls never bleed in.
    private nonisolated static func extractWorldPointsNearAnchor(
        from frame: ARFrame,
        anchorWorld: SIMD3<Double>,
        radiusMeters: Double,
        minYWorld: Double? = nil
    ) -> [SIMD3<Double>]? {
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

        let xStart = Int(Float(dW) * 0.14), xEnd = Int(Float(dW) * 0.86)
        let yStart = Int(Float(dH) * 0.14), yEnd = Int(Float(dH) * 0.86)
        let stepX = max(1, (xEnd - xStart) / 28)
        let stepY = max(1, (yEnd - yStart) / 22)

        let camToWorld = frame.camera.transform
        let rSq = radiusMeters * radiusMeters
        var worldPoints: [SIMD3<Double>] = []
        worldPoints.reserveCapacity(320)

        for y in stride(from: yStart, to: yEnd, by: stepY) {
            let dPtr = dBase.advanced(by: y * dRow).assumingMemoryBound(to: Float.self)
            let cPtr = cBase?.advanced(by: y * cRow).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: xStart, to: xEnd, by: stepX) {
                let z = dPtr[x]
                guard z.isFinite, z >= 0.18, z <= 4.0 else { continue }
                if let cPtr, cPtr[x] < 1 { continue }
                let u = Float(x) * sx
                let v = Float(y) * sy
                let xCam = (u - cx) * z / fx
                let yCam = -(v - cy) * z / fy
                let pW4 = camToWorld * SIMD4<Float>(xCam, yCam, -z, 1.0)
                let pW = SIMD3<Double>(Double(pW4.x), Double(pW4.y), Double(pW4.z))
                if let minY = minYWorld, pW.y < minY { continue }
                if simd_distance_squared(pW, anchorWorld) <= rSq {
                    worldPoints.append(pW)
                }
            }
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
